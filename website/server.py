#!/usr/bin/env python3
"""Tuner download website + SQLite CMS + env-auth /admin with WebAuthn passkeys."""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import mimetypes
import os
import re
import secrets
import shutil
import sqlite3
import struct
import subprocess
import tempfile
import threading
import time
from datetime import datetime, timedelta, timezone
from http import HTTPStatus
from http.cookies import SimpleCookie
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlparse

try:
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec

    HAS_CRYPTOGRAPHY = True
except ImportError:
    HAS_CRYPTOGRAPHY = False

ROOT = Path(__file__).resolve().parent
DATA_DIR = Path(os.environ.get("DATA_DIR", str(ROOT / "data"))).resolve()
DOWNLOADS_DIR = Path(os.environ.get("DOWNLOADS_DIR", str(ROOT / "downloads"))).resolve()
MANIFEST_PATH = ROOT / "manifest.json"
DB_PATH = DATA_DIR / "tuner.db"

HOST = os.environ.get("HOST", "0.0.0.0")
PORT = int(os.environ.get("PORT", "4545"))
MAX_UPLOAD_BYTES = int(os.environ.get("MAX_UPLOAD_BYTES", str(1024 * 1024 * 1024)))
SESSION_COOKIE = "tuner_admin_session"
SESSION_TTL_DAYS = 7
CHALLENGE_TTL_SECONDS = 300

# Admin credentials are strictly loaded from the environment (no UI account creation)
ADMIN_USER = os.environ.get("ADMIN_USER", "admin").strip() or "admin"
ADMIN_PASSWORD = os.environ.get("ADMIN_PASSWORD", "")

VALID_PLATFORMS = {"macos", "androidTv"}
ALLOWED_EXTENSIONS = {
    "macos": {".dmg", ".zip"},
    "androidTv": {".apk"},
}

mimetypes.add_type("application/x-apple-diskimage", ".dmg")
mimetypes.add_type("application/vnd.android.package-archive", ".apk")
mimetypes.add_type("application/json", ".json")

_db_lock = threading.Lock()
_challenges: dict[str, dict] = {}


def utc_now_iso() -> str:
    return datetime.now(timezone.utc).isoformat()


def b64url_encode(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def b64url_decode(value: str) -> bytes:
    padding = "=" * (-len(value) % 4)
    return base64.urlsafe_b64decode(value + padding)


def connect_db() -> sqlite3.Connection:
    conn = sqlite3.connect(str(DB_PATH), check_same_thread=False)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA foreign_keys=ON")
    return conn


def hash_token(token: str) -> str:
    return hashlib.sha256(token.encode("utf-8")).hexdigest()


def sanitize_filename(name: str, fallback: str) -> str:
    base = Path(name).name.strip()
    cleaned = re.sub(r"[^A-Za-z0-9._-]+", "-", base).strip(".-")
    return cleaned or fallback


def is_safe_http_url(url: str) -> bool:
    if not url:
        return True
    parsed = urlparse(url)
    return parsed.scheme in {"http", "https"} and bool(parsed.netloc)


def file_sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def verify_env_credentials(username: str, password: str) -> bool:
    if not ADMIN_PASSWORD:
        return False
    user_ok = hmac.compare_digest(username, ADMIN_USER)
    pass_ok = hmac.compare_digest(password, ADMIN_PASSWORD)
    return user_ok and pass_ok


def derive_rp_id(host_header: str) -> str:
    if not host_header:
        return "localhost"
    host = host_header.split(",")[0].strip()
    if host.startswith("["):
        return host.split("]")[0].lstrip("[")
    return host.split(":")[0]


def issue_challenge(kind: str, rp_id: str, username: str | None = None) -> str:
    now = time.time()
    challenge = b64url_encode(secrets.token_bytes(32))
    with _db_lock:
        expired = [k for k, v in _challenges.items() if v["expires"] < now]
        for k in expired:
            _challenges.pop(k, None)
        _challenges[challenge] = {
            "kind": kind,
            "rp_id": rp_id,
            "username": username,
            "expires": now + CHALLENGE_TTL_SECONDS,
        }
    return challenge


def consume_challenge(challenge: str, expected_kind: str) -> dict | None:
    now = time.time()
    with _db_lock:
        entry = _challenges.pop(challenge, None)
    if not entry or entry["kind"] != expected_kind or entry["expires"] < now:
        return None
    return entry


def verify_es256_signature(spki_der: bytes, message: bytes, signature_der: bytes) -> bool:
    if HAS_CRYPTOGRAPHY:
        try:
            pub = serialization.load_der_public_key(spki_der)
            if not isinstance(pub, ec.EllipticCurvePublicKey):
                return False
            pub.verify(signature_der, message, ec.ECDSA(hashes.SHA256()))
            return True
        except Exception:
            return False

    # Fallback to openssl CLI if cryptography package is absent
    with tempfile.TemporaryDirectory() as tmp:
        tmp_dir = Path(tmp)
        pub_path = tmp_dir / "pub.der"
        msg_path = tmp_dir / "msg.bin"
        sig_path = tmp_dir / "sig.der"
        pub_path.write_bytes(spki_der)
        msg_path.write_bytes(message)
        sig_path.write_bytes(signature_der)
        proc = subprocess.run(
            [
                "openssl",
                "dgst",
                "-sha256",
                "-verify",
                str(pub_path),
                "-keyform",
                "DER",
                "-signature",
                str(sig_path),
                str(msg_path),
            ],
            capture_output=True,
        )
        return proc.returncode == 0


def init_db() -> None:
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    DOWNLOADS_DIR.mkdir(parents=True, exist_ok=True)

    manifest = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))

    with _db_lock:
        conn = connect_db()
        try:
            conn.executescript(
                """
                CREATE TABLE IF NOT EXISTS settings (
                    key TEXT PRIMARY KEY,
                    value TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS releases (
                    platform TEXT PRIMARY KEY,
                    label TEXT NOT NULL,
                    subtitle TEXT NOT NULL,
                    version TEXT NOT NULL,
                    build TEXT NOT NULL DEFAULT '',
                    arch TEXT NOT NULL DEFAULT '',
                    min_os TEXT NOT NULL DEFAULT '',
                    file_name TEXT NOT NULL,
                    stored_file TEXT,
                    expected_size TEXT NOT NULL DEFAULT 'TBD',
                    size_bytes INTEGER NOT NULL DEFAULT 0,
                    sha256 TEXT,
                    notes_json TEXT NOT NULL DEFAULT '[]',
                    release_notes TEXT NOT NULL DEFAULT '',
                    external_fallback_url TEXT,
                    published INTEGER NOT NULL DEFAULT 0,
                    uploaded_at TEXT,
                    updated_at TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS sessions (
                    token_hash TEXT PRIMARY KEY,
                    username TEXT NOT NULL,
                    created_at TEXT NOT NULL,
                    expires_at TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS passkeys (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    credential_id TEXT UNIQUE NOT NULL,
                    username TEXT NOT NULL,
                    label TEXT NOT NULL,
                    public_key_spki TEXT NOT NULL,
                    algorithm INTEGER NOT NULL,
                    sign_count INTEGER NOT NULL DEFAULT 0,
                    created_at TEXT NOT NULL,
                    last_used_at TEXT
                );
                """
            )

            default_settings = {
                "app_name": manifest.get("appName", "Tuner"),
                "tagline": manifest.get("tagline", "Native Xtream IPTV for macOS & Android TV"),
                "version": manifest.get("version", "1.0.0"),
                "hero_eyebrow": f"v{manifest.get('version', '1.0.0')} · macOS & Android TV",
                "hero_subtitle": (
                    "A clean, fast IPTV player designed around Xtream Codes. Embedded VLCKit 4.0 "
                    "and native AVPlayer on macOS, paired with a D-pad-ready leanback experience on Android TV."
                ),
                "footer_disclaimer": "Tuner does not host, provide, or sell any IPTV streams or playlists.",
                "repo_url": manifest.get("repoUrl", "https://github.com/dhaevyd/Tuner"),
                "actions_url": manifest.get("actionsUrl", ""),
                "app_store_enabled": "0",
                "app_store_label": "Get it on the App Store",
                "app_store_url": "",
                "app_store_note": "Available now on the App Store",
            }
            for k, v in default_settings.items():
                conn.execute(
                    "INSERT OR IGNORE INTO settings (key, value) VALUES (?, ?)",
                    (k, str(v)),
                )

            now = utc_now_iso()
            for platform, info in manifest.get("platforms", {}).items():
                if platform not in VALID_PLATFORMS:
                    continue
                file_name = info.get("fileName", f"{platform}.bin")
                existing_file = (DOWNLOADS_DIR / file_name).resolve()
                has_file = (
                    DOWNLOADS_DIR.resolve() in existing_file.parents
                    and existing_file.is_file()
                )
                size_bytes = existing_file.stat().st_size if has_file else 0
                sha = file_sha256(existing_file) if has_file else None
                conn.execute(
                    """
                    INSERT OR IGNORE INTO releases (
                        platform, label, subtitle, version, build, arch, min_os,
                        file_name, stored_file, expected_size, size_bytes, sha256,
                        notes_json, release_notes, external_fallback_url, published,
                        uploaded_at, updated_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        platform,
                        info.get("label", platform),
                        info.get("subtitle", ""),
                        info.get("version", "1.0.0"),
                        info.get("build", ""),
                        info.get("arch", ""),
                        info.get("minOs", ""),
                        file_name,
                        file_name if has_file else None,
                        info.get("expectedSize", "TBD"),
                        size_bytes,
                        sha,
                        json.dumps(info.get("notes", [])),
                        "",
                        info.get("externalFallbackUrl"),
                        1 if has_file else 0,
                        now if has_file else None,
                        now,
                    ),
                )

            conn.commit()
        finally:
            conn.close()


def get_settings_dict(conn: sqlite3.Connection) -> dict[str, str]:
    rows = conn.execute("SELECT key, value FROM settings").fetchall()
    return {row["key"]: row["value"] for row in rows}


def row_to_release(row: sqlite3.Row, for_admin: bool = False) -> dict:
    stored = row["stored_file"]
    file_exists = False
    size_bytes = row["size_bytes"] or 0
    sha = row["sha256"]

    if stored:
        target = (DOWNLOADS_DIR / stored).resolve()
        if DOWNLOADS_DIR.resolve() in target.parents and target.is_file():
            file_exists = True
            size_bytes = target.stat().st_size

    published = bool(row["published"])
    available = file_exists and (published or for_admin)
    try:
        notes = json.loads(row["notes_json"] or "[]")
    except json.JSONDecodeError:
        notes = []

    return {
        "platform": row["platform"],
        "label": row["label"],
        "subtitle": row["subtitle"],
        "version": row["version"],
        "build": row["build"],
        "arch": row["arch"],
        "minOs": row["min_os"],
        "fileName": stored or row["file_name"],
        "downloadPath": f"/downloads/{stored or row['file_name']}",
        "expectedSize": row["expected_size"],
        "sizeBytes": size_bytes if file_exists else 0,
        "sha256": sha if (file_exists and (published or for_admin)) else None,
        "notes": notes,
        "releaseNotes": row["release_notes"],
        "externalFallbackUrl": row["external_fallback_url"],
        "published": published,
        "hasFile": file_exists,
        "available": available,
        "uploadedAt": row["uploaded_at"],
        "updatedAt": row["updated_at"],
    }


def list_passkeys_public() -> list[dict]:
    with _db_lock:
        conn = connect_db()
        try:
            rows = conn.execute(
                "SELECT id, credential_id, username, label, algorithm, sign_count, created_at, last_used_at FROM passkeys ORDER BY id DESC"
            ).fetchall()
        finally:
            conn.close()
    return [
        {
            "id": r["id"],
            "credentialId": r["credential_id"],
            "username": r["username"],
            "label": r["label"],
            "algorithm": r["algorithm"],
            "signCount": r["sign_count"],
            "createdAt": r["created_at"],
            "lastUsedAt": r["last_used_at"],
        }
        for r in rows
    ]


def passkey_count() -> int:
    with _db_lock:
        conn = connect_db()
        try:
            return int(conn.execute("SELECT COUNT(*) FROM passkeys").fetchone()[0])
        finally:
            conn.close()


def build_payload(for_admin: bool = False) -> dict:
    with _db_lock:
        conn = connect_db()
        try:
            settings = get_settings_dict(conn)
            rows = conn.execute("SELECT * FROM releases").fetchall()
            platforms = {r["platform"]: row_to_release(r, for_admin=for_admin) for r in rows}
        finally:
            conn.close()

    app_store_enabled = settings.get("app_store_enabled", "0") == "1"
    app_store_url = settings.get("app_store_url", "").strip()
    if not for_admin and not app_store_url:
        app_store_enabled = False

    payload = {
        "appName": settings.get("app_name", "Tuner"),
        "tagline": settings.get("tagline", ""),
        "version": settings.get("version", "1.0.0"),
        "heroEyebrow": settings.get("hero_eyebrow", ""),
        "heroSubtitle": settings.get("hero_subtitle", ""),
        "footerDisclaimer": settings.get("footer_disclaimer", ""),
        "repoUrl": settings.get("repo_url", ""),
        "actionsUrl": settings.get("actions_url", ""),
        "appStore": {
            "enabled": app_store_enabled,
            "label": settings.get("app_store_label", "Get it on the App Store"),
            "url": app_store_url,
            "note": settings.get("app_store_note", ""),
        },
        "platforms": platforms,
    }
    if for_admin:
        payload["passkeys"] = list_passkeys_public()
        payload["adminUserEnv"] = ADMIN_USER
    return payload


def create_session(username: str) -> str:
    token = secrets.token_urlsafe(32)
    now = datetime.now(timezone.utc)
    expires = now + timedelta(days=SESSION_TTL_DAYS)
    with _db_lock:
        conn = connect_db()
        try:
            conn.execute(
                "INSERT INTO sessions (token_hash, username, created_at, expires_at) VALUES (?, ?, ?, ?)",
                (hash_token(token), username, now.isoformat(), expires.isoformat()),
            )
            conn.execute("DELETE FROM sessions WHERE expires_at < ?", (now.isoformat(),))
            conn.commit()
        finally:
            conn.close()
    return token


def get_session_user(cookie_header: str | None) -> str | None:
    if not cookie_header:
        return None
    cookie = SimpleCookie()
    try:
        cookie.load(cookie_header)
    except Exception:
        return None
    morsel = cookie.get(SESSION_COOKIE)
    if not morsel or not morsel.value:
        return None

    th = hash_token(morsel.value)
    now_iso = utc_now_iso()
    with _db_lock:
        conn = connect_db()
        try:
            row = conn.execute(
                "SELECT username, expires_at FROM sessions WHERE token_hash = ?",
                (th,),
            ).fetchone()
            if not row or row["expires_at"] < now_iso:
                return None
            return row["username"]
        finally:
            conn.close()


class TunerHandler(SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(ROOT), **kwargs)

    def end_headers(self) -> None:
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "strict-origin-when-cross-origin")
        self.send_header("X-Frame-Options", "SAMEORIGIN")
        super().end_headers()

    def _current_admin(self) -> str | None:
        return get_session_user(self.headers.get("Cookie"))

    def _require_admin(self) -> str | None:
        user = self._current_admin()
        if not user:
            self._send_json({"error": "Authentication required"}, HTTPStatus.UNAUTHORIZED)
            return None
        return user

    def _rp_id(self) -> str:
        forwarded = self.headers.get("X-Forwarded-Host")
        host = forwarded or self.headers.get("Host", "localhost")
        return derive_rp_id(host)

    def _origin_matches_rp(self, origin: str, rp_id: str) -> bool:
        if not origin:
            return False
        parsed = urlparse(origin)
        host = (parsed.hostname or "").lower()
        return host == rp_id.lower()

    def _read_json(self) -> dict:
        length = int(self.headers.get("Content-Length", "0") or 0)
        if length <= 0 or length > 2 * 1024 * 1024:
            return {}
        return json.loads(self.rfile.read(length).decode("utf-8"))

    def _send_json(
        self,
        payload: dict,
        status: HTTPStatus = HTTPStatus.OK,
        extra_headers: list[tuple[str, str]] | None = None,
    ) -> None:
        body = json.dumps(payload, indent=2).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        if extra_headers:
            for k, v in extra_headers:
                self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def _set_session_cookie(self, token: str) -> tuple[str, str]:
        max_age = SESSION_TTL_DAYS * 86400
        return (
            "Set-Cookie",
            f"{SESSION_COOKIE}={token}; Path=/; HttpOnly; SameSite=Lax; Max-Age={max_age}",
        )

    def _clear_session_cookie(self) -> tuple[str, str]:
        return (
            "Set-Cookie",
            f"{SESSION_COOKIE}=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0",
        )

    def _serve_file(self, path: Path, content_type: str | None = None, attachment: bool = False) -> None:
        if not path.is_file():
            self._send_json({"error": "Not found"}, HTTPStatus.NOT_FOUND)
            return
        ctype = content_type or mimetypes.guess_type(str(path))[0] or "application/octet-stream"
        stat = path.stat()
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(stat.st_size))
        if attachment:
            self.send_header("Content-Disposition", f'attachment; filename="{path.name}"')
            self.send_header("Cache-Control", "no-store")
        self.end_headers()
        with path.open("rb") as fh:
            for chunk in iter(lambda: fh.read(1024 * 1024), b""):
                self.wfile.write(chunk)

    def do_GET(self) -> None:
        parsed = urlparse(self.path)
        route = unquote(parsed.path)

        if route.startswith("/data/") or route in {"/server.py", "/Dockerfile", "/docker-compose.yml"}:
            self._send_json({"error": "Forbidden"}, HTTPStatus.FORBIDDEN)
            return

        if route == "/healthz":
            self._send_json({"ok": True})
            return

        if route in {"/admin", "/admin/"}:
            self._serve_file(ROOT / "admin.html", "text/html; charset=utf-8")
            return

        if route == "/api/releases":
            self._send_json(build_payload(for_admin=False))
            return

        if route == "/api/admin/status":
            user = self._current_admin()
            self._send_json(
                {
                    "envConfigured": bool(ADMIN_PASSWORD),
                    "passkeyCount": passkey_count(),
                    "authenticated": bool(user),
                    "username": user,
                }
            )
            return

        if route == "/api/admin/state":
            if not self._require_admin():
                return
            self._send_json(build_payload(for_admin=True))
            return

        if route == "/api/admin/passkeys":
            if not self._require_admin():
                return
            self._send_json({"passkeys": list_passkeys_public()})
            return

        if route.startswith("/downloads/"):
            rel = route[len("/downloads/") :]
            target = (DOWNLOADS_DIR / rel).resolve()
            if (
                not rel
                or DOWNLOADS_DIR.resolve() not in target.parents
                or not target.is_file()
            ):
                self._send_json(
                    {"error": "File not uploaded yet", "path": f"downloads/{rel}"},
                    HTTPStatus.NOT_FOUND,
                )
                return

            if not self._current_admin():
                with _db_lock:
                    conn = connect_db()
                    try:
                        row = conn.execute(
                            "SELECT published FROM releases WHERE stored_file = ?",
                            (target.name,),
                        ).fetchone()
                    finally:
                        conn.close()
                if not row or not row["published"]:
                    self._send_json(
                        {"error": "This release is not published yet"},
                        HTTPStatus.NOT_FOUND,
                    )
                    return

            self._serve_file(target, attachment=True)
            return

        super().do_GET()

    def do_POST(self) -> None:
        parsed = urlparse(self.path)
        route = unquote(parsed.path)

        try:
            if route == "/api/admin/login":
                if not ADMIN_PASSWORD:
                    self._send_json(
                        {"error": "ADMIN_PASSWORD is not set in the server environment."},
                        HTTPStatus.SERVICE_UNAVAILABLE,
                    )
                    return
                body = self._read_json()
                username = str(body.get("username", "")).strip()
                password = str(body.get("password", ""))
                if not verify_env_credentials(username, password):
                    self._send_json({"error": "Invalid username or password"}, HTTPStatus.UNAUTHORIZED)
                    return
                token = create_session(ADMIN_USER)
                self._send_json(
                    {"ok": True, "username": ADMIN_USER},
                    extra_headers=[self._set_session_cookie(token)],
                )
                return

            if route == "/api/admin/logout":
                cookie = SimpleCookie()
                try:
                    cookie.load(self.headers.get("Cookie", ""))
                except Exception:
                    pass
                morsel = cookie.get(SESSION_COOKIE)
                if morsel and morsel.value:
                    with _db_lock:
                        conn = connect_db()
                        try:
                            conn.execute("DELETE FROM sessions WHERE token_hash = ?", (hash_token(morsel.value),))
                            conn.commit()
                        finally:
                            conn.close()
                self._send_json({"ok": True}, extra_headers=[self._clear_session_cookie()])
                return

            # WebAuthn Passkey Registration (authenticated admin only)
            if route == "/api/admin/passkeys/register/begin":
                user = self._require_admin()
                if not user:
                    return
                rp_id = self._rp_id()
                challenge = issue_challenge("register", rp_id, user)
                existing = list_passkeys_public()
                options = {
                    "challenge": challenge,
                    "rp": {"name": "Tuner Admin", "id": rp_id},
                    "user": {
                        "id": b64url_encode(user.encode("utf-8")),
                        "name": user,
                        "displayName": user,
                    },
                    "pubKeyCredParams": [{"type": "public-key", "alg": -7}],
                    "authenticatorSelection": {
                        "residentKey": "preferred",
                        "userVerification": "preferred",
                    },
                    "excludeCredentials": [
                        {"type": "public-key", "id": p["credentialId"]}
                        for p in existing
                    ],
                    "timeout": 60000,
                    "attestation": "none",
                }
                self._send_json({"options": options})
                return

            if route == "/api/admin/passkeys/register/finish":
                user = self._require_admin()
                if not user:
                    return
                body = self._read_json()
                credential_id = str(body.get("id", "")).strip()
                client_data_b64 = str(body.get("clientDataJSON", "")).strip()
                public_key_spki = str(body.get("publicKeySpki", "")).strip()
                algorithm = int(body.get("algorithm", -7))
                label = str(body.get("label", "")).strip() or "Passkey"

                if not credential_id or not client_data_b64 or not public_key_spki:
                    self._send_json({"error": "Incomplete passkey registration data"}, HTTPStatus.BAD_REQUEST)
                    return
                if algorithm != -7:
                    self._send_json({"error": "Only ES256 (-7) passkeys are supported"}, HTTPStatus.BAD_REQUEST)
                    return

                client_data = json.loads(b64url_decode(client_data_b64).decode("utf-8"))
                ch = consume_challenge(str(client_data.get("challenge", "")), "register")
                if not ch:
                    self._send_json({"error": "Invalid or expired registration challenge"}, HTTPStatus.BAD_REQUEST)
                    return
                if client_data.get("type") != "webauthn.create":
                    self._send_json({"error": "Invalid WebAuthn ceremony type"}, HTTPStatus.BAD_REQUEST)
                    return
                if not self._origin_matches_rp(str(client_data.get("origin", "")), ch["rp_id"]):
                    self._send_json({"error": "Origin mismatch for passkey registration"}, HTTPStatus.BAD_REQUEST)
                    return

                # Validate SPKI bytes parse cleanly
                spki_der = b64url_decode(public_key_spki)
                if HAS_CRYPTOGRAPHY:
                    serialization.load_der_public_key(spki_der)

                with _db_lock:
                    conn = connect_db()
                    try:
                        conn.execute(
                            """
                            INSERT INTO passkeys (
                                credential_id, username, label, public_key_spki, algorithm, sign_count, created_at
                            ) VALUES (?, ?, ?, ?, ?, 0, ?)
                            """,
                            (credential_id, user, label[:60], public_key_spki, algorithm, utc_now_iso()),
                        )
                        conn.commit()
                    except sqlite3.IntegrityError:
                        self._send_json({"error": "This passkey is already registered"}, HTTPStatus.CONFLICT)
                        return
                    finally:
                        conn.close()

                self._send_json({"ok": True, "state": build_payload(for_admin=True)})
                return

            # WebAuthn Passkey Login (public endpoint)
            if route == "/api/admin/passkeys/login/begin":
                keys = list_passkeys_public()
                if not keys:
                    self._send_json({"error": "No passkeys registered yet"}, HTTPStatus.NOT_FOUND)
                    return
                rp_id = self._rp_id()
                challenge = issue_challenge("login", rp_id)
                options = {
                    "challenge": challenge,
                    "rpId": rp_id,
                    "allowCredentials": [
                        {"type": "public-key", "id": k["credentialId"]}
                        for k in keys
                    ],
                    "userVerification": "preferred",
                    "timeout": 60000,
                }
                self._send_json({"options": options})
                return

            if route == "/api/admin/passkeys/login/finish":
                body = self._read_json()
                credential_id = str(body.get("id", "")).strip()
                client_data_b64 = str(body.get("clientDataJSON", "")).strip()
                auth_data_b64 = str(body.get("authenticatorData", "")).strip()
                signature_b64 = str(body.get("signature", "")).strip()

                if not (credential_id and client_data_b64 and auth_data_b64 and signature_b64):
                    self._send_json({"error": "Incomplete passkey assertion"}, HTTPStatus.BAD_REQUEST)
                    return

                client_data_bytes = b64url_decode(client_data_b64)
                client_data = json.loads(client_data_bytes.decode("utf-8"))
                ch = consume_challenge(str(client_data.get("challenge", "")), "login")
                if not ch:
                    self._send_json({"error": "Invalid or expired passkey challenge"}, HTTPStatus.BAD_REQUEST)
                    return
                if client_data.get("type") != "webauthn.get":
                    self._send_json({"error": "Invalid WebAuthn ceremony type"}, HTTPStatus.BAD_REQUEST)
                    return
                if not self._origin_matches_rp(str(client_data.get("origin", "")), ch["rp_id"]):
                    self._send_json({"error": "Origin mismatch"}, HTTPStatus.BAD_REQUEST)
                    return

                auth_data = b64url_decode(auth_data_b64)
                if len(auth_data) < 37:
                    self._send_json({"error": "Invalid authenticatorData"}, HTTPStatus.BAD_REQUEST)
                    return

                rp_id_hash = auth_data[:32]
                expected_rp_hash = hashlib.sha256(ch["rp_id"].encode("utf-8")).digest()
                if not hmac.compare_digest(rp_id_hash, expected_rp_hash):
                    self._send_json({"error": "RP ID hash mismatch"}, HTTPStatus.UNAUTHORIZED)
                    return

                flags = auth_data[32]
                if not (flags & 0x01):  # User Present (UP)
                    self._send_json({"error": "Passkey user presence check failed"}, HTTPStatus.UNAUTHORIZED)
                    return

                sign_count = struct.unpack(">I", auth_data[33:37])[0]

                with _db_lock:
                    conn = connect_db()
                    try:
                        row = conn.execute(
                            "SELECT * FROM passkeys WHERE credential_id = ?",
                            (credential_id,),
                        ).fetchone()
                    finally:
                        conn.close()

                if not row:
                    self._send_json({"error": "Passkey not recognized"}, HTTPStatus.UNAUTHORIZED)
                    return

                spki_der = b64url_decode(row["public_key_spki"])
                signed_data = auth_data + hashlib.sha256(client_data_bytes).digest()
                signature_der = b64url_decode(signature_b64)

                if not verify_es256_signature(spki_der, signed_data, signature_der):
                    self._send_json({"error": "Passkey signature verification failed"}, HTTPStatus.UNAUTHORIZED)
                    return

                prev_count = int(row["sign_count"] or 0)
                if sign_count > 0 and prev_count > 0 and sign_count <= prev_count:
                    self._send_json({"error": "Passkey replay counter check failed"}, HTTPStatus.UNAUTHORIZED)
                    return

                with _db_lock:
                    conn = connect_db()
                    try:
                        conn.execute(
                            "UPDATE passkeys SET sign_count = ?, last_used_at = ? WHERE id = ?",
                            (sign_count, utc_now_iso(), row["id"]),
                        )
                        conn.commit()
                    finally:
                        conn.close()

                token = create_session(row["username"])
                self._send_json(
                    {"ok": True, "username": row["username"]},
                    extra_headers=[self._set_session_cookie(token)],
                )
                return

            if route.startswith("/api/admin/upload/"):
                if not self._require_admin():
                    return
                platform = route[len("/api/admin/upload/") :]
                if platform not in VALID_PLATFORMS:
                    self._send_json({"error": "Unknown platform"}, HTTPStatus.BAD_REQUEST)
                    return

                query = parse_qs(parsed.query)
                raw_name = self.headers.get("X-Filename") or (query.get("filename") or [""])[0]
                default_name = "Tuner.dmg" if platform == "macos" else "Tuner-AndroidTV.apk"
                safe_name = sanitize_filename(unquote(raw_name), default_name)
                ext = Path(safe_name).suffix.lower()
                if ext not in ALLOWED_EXTENSIONS[platform]:
                    allowed = ", ".join(sorted(ALLOWED_EXTENSIONS[platform]))
                    self._send_json(
                        {"error": f"Invalid file type '{ext}'. Allowed for {platform}: {allowed}"},
                        HTTPStatus.BAD_REQUEST,
                    )
                    return

                content_length = int(self.headers.get("Content-Length", "0") or 0)
                if content_length <= 0:
                    self._send_json({"error": "Empty upload body"}, HTTPStatus.BAD_REQUEST)
                    return
                if content_length > MAX_UPLOAD_BYTES:
                    self._send_json({"error": "File exceeds maximum upload size"}, HTTPStatus.REQUEST_ENTITY_TOO_LARGE)
                    return

                DOWNLOADS_DIR.mkdir(parents=True, exist_ok=True)
                digest = hashlib.sha256()
                remaining = content_length
                tmp_fd, tmp_path_str = tempfile.mkstemp(dir=str(DOWNLOADS_DIR), prefix=".upload-")
                tmp_path = Path(tmp_path_str)
                try:
                    with os.fdopen(tmp_fd, "wb") as out:
                        while remaining > 0:
                            chunk = self.rfile.read(min(1024 * 1024, remaining))
                            if not chunk:
                                break
                            out.write(chunk)
                            digest.update(chunk)
                            remaining -= len(chunk)
                    if remaining != 0:
                        tmp_path.unlink(missing_ok=True)
                        self._send_json({"error": "Incomplete upload received"}, HTTPStatus.BAD_REQUEST)
                        return

                    final_path = (DOWNLOADS_DIR / safe_name).resolve()
                    if DOWNLOADS_DIR.resolve() not in final_path.parents:
                        tmp_path.unlink(missing_ok=True)
                        self._send_json({"error": "Invalid target filename"}, HTTPStatus.BAD_REQUEST)
                        return

                    os.chmod(tmp_path, 0o644)
                    shutil.move(str(tmp_path), str(final_path))
                except Exception:
                    tmp_path.unlink(missing_ok=True)
                    raise

                sha = digest.hexdigest()
                now = utc_now_iso()
                with _db_lock:
                    conn = connect_db()
                    try:
                        old_row = conn.execute(
                            "SELECT stored_file FROM releases WHERE platform = ?",
                            (platform,),
                        ).fetchone()
                        if old_row and old_row["stored_file"] and old_row["stored_file"] != safe_name:
                            old_file = (DOWNLOADS_DIR / old_row["stored_file"]).resolve()
                            if DOWNLOADS_DIR.resolve() in old_file.parents and old_file.is_file():
                                old_file.unlink(missing_ok=True)

                        conn.execute(
                            """
                            UPDATE releases
                            SET stored_file = ?, file_name = ?, size_bytes = ?, sha256 = ?,
                                uploaded_at = ?, updated_at = ?
                            WHERE platform = ?
                            """,
                            (safe_name, safe_name, content_length, sha, now, now, platform),
                        )
                        conn.commit()
                    finally:
                        conn.close()

                self._send_json({"ok": True, "state": build_payload(for_admin=True)})
                return

            self._send_json({"error": "Not found"}, HTTPStatus.NOT_FOUND)
        except json.JSONDecodeError:
            self._send_json({"error": "Invalid JSON body"}, HTTPStatus.BAD_REQUEST)
        except Exception as exc:
            self._send_json({"error": str(exc)}, HTTPStatus.INTERNAL_SERVER_ERROR)

    def do_PUT(self) -> None:
        parsed = urlparse(self.path)
        route = unquote(parsed.path)

        try:
            if route == "/api/admin/settings":
                if not self._require_admin():
                    return
                body = self._read_json()
                app_store = body.get("appStore") or {}
                store_url = str(app_store.get("url", "")).strip()
                repo_url = str(body.get("repoUrl", "")).strip()
                actions_url = str(body.get("actionsUrl", "")).strip()

                if not is_safe_http_url(store_url):
                    self._send_json({"error": "App Store URL must start with http:// or https://"}, HTTPStatus.BAD_REQUEST)
                    return
                if not is_safe_http_url(repo_url) or not is_safe_http_url(actions_url):
                    self._send_json({"error": "Links must start with http:// or https://"}, HTTPStatus.BAD_REQUEST)
                    return

                updates = {
                    "app_name": str(body.get("appName", "Tuner")).strip() or "Tuner",
                    "tagline": str(body.get("tagline", "")).strip(),
                    "version": str(body.get("version", "1.0.0")).strip() or "1.0.0",
                    "hero_eyebrow": str(body.get("heroEyebrow", "")).strip(),
                    "hero_subtitle": str(body.get("heroSubtitle", "")).strip(),
                    "footer_disclaimer": str(body.get("footerDisclaimer", "")).strip(),
                    "repo_url": repo_url,
                    "actions_url": actions_url,
                    "app_store_enabled": "1" if app_store.get("enabled") else "0",
                    "app_store_label": str(app_store.get("label", "Get it on the App Store")).strip() or "Get it on the App Store",
                    "app_store_url": store_url,
                    "app_store_note": str(app_store.get("note", "")).strip(),
                }
                with _db_lock:
                    conn = connect_db()
                    try:
                        for k, v in updates.items():
                            conn.execute(
                                "INSERT INTO settings (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                                (k, v),
                            )
                        conn.commit()
                    finally:
                        conn.close()

                self._send_json({"ok": True, "state": build_payload(for_admin=True)})
                return

            if route.startswith("/api/admin/releases/"):
                if not self._require_admin():
                    return
                platform = route[len("/api/admin/releases/") :]
                if platform not in VALID_PLATFORMS:
                    self._send_json({"error": "Unknown platform"}, HTTPStatus.BAD_REQUEST)
                    return
                body = self._read_json()
                fallback_url = str(body.get("externalFallbackUrl") or "").strip()
                if not is_safe_http_url(fallback_url):
                    self._send_json({"error": "Fallback URL must start with http:// or https://"}, HTTPStatus.BAD_REQUEST)
                    return

                notes = body.get("notes")
                if not isinstance(notes, list):
                    notes = [line.strip() for line in str(notes or "").splitlines() if line.strip()]
                notes_json = json.dumps([str(n).strip() for n in notes if str(n).strip()])

                with _db_lock:
                    conn = connect_db()
                    try:
                        conn.execute(
                            """
                            UPDATE releases
                            SET label = ?, subtitle = ?, version = ?, build = ?, arch = ?,
                                min_os = ?, expected_size = ?, notes_json = ?, release_notes = ?,
                                external_fallback_url = ?, published = ?, updated_at = ?
                            WHERE platform = ?
                            """,
                            (
                                str(body.get("label", platform)).strip() or platform,
                                str(body.get("subtitle", "")).strip(),
                                str(body.get("version", "1.0.0")).strip() or "1.0.0",
                                str(body.get("build", "")).strip(),
                                str(body.get("arch", "")).strip(),
                                str(body.get("minOs", "")).strip(),
                                str(body.get("expectedSize", "TBD")).strip() or "TBD",
                                notes_json,
                                str(body.get("releaseNotes", "")).strip(),
                                fallback_url or None,
                                1 if body.get("published") else 0,
                                utc_now_iso(),
                                platform,
                            ),
                        )
                        conn.commit()
                    finally:
                        conn.close()

                self._send_json({"ok": True, "state": build_payload(for_admin=True)})
                return

            self._send_json({"error": "Not found"}, HTTPStatus.NOT_FOUND)
        except json.JSONDecodeError:
            self._send_json({"error": "Invalid JSON body"}, HTTPStatus.BAD_REQUEST)
        except Exception as exc:
            self._send_json({"error": str(exc)}, HTTPStatus.INTERNAL_SERVER_ERROR)

    def do_DELETE(self) -> None:
        parsed = urlparse(self.path)
        route = unquote(parsed.path)

        if route.startswith("/api/admin/passkeys/"):
            if not self._require_admin():
                return
            raw_id = route[len("/api/admin/passkeys/") :]
            if not raw_id.isdigit():
                self._send_json({"error": "Invalid passkey id"}, HTTPStatus.BAD_REQUEST)
                return
            with _db_lock:
                conn = connect_db()
                try:
                    conn.execute("DELETE FROM passkeys WHERE id = ?", (int(raw_id),))
                    conn.commit()
                finally:
                    conn.close()
            self._send_json({"ok": True, "state": build_payload(for_admin=True)})
            return

        if route.startswith("/api/admin/upload/"):
            if not self._require_admin():
                return
            platform = route[len("/api/admin/upload/") :]
            if platform not in VALID_PLATFORMS:
                self._send_json({"error": "Unknown platform"}, HTTPStatus.BAD_REQUEST)
                return

            with _db_lock:
                conn = connect_db()
                try:
                    row = conn.execute(
                        "SELECT stored_file FROM releases WHERE platform = ?",
                        (platform,),
                    ).fetchone()
                    if row and row["stored_file"]:
                        target = (DOWNLOADS_DIR / row["stored_file"]).resolve()
                        if DOWNLOADS_DIR.resolve() in target.parents and target.is_file():
                            target.unlink(missing_ok=True)
                    conn.execute(
                        """
                        UPDATE releases
                        SET stored_file = NULL, size_bytes = 0, sha256 = NULL,
                            published = 0, uploaded_at = NULL, updated_at = ?
                        WHERE platform = ?
                        """,
                        (utc_now_iso(), platform),
                    )
                    conn.commit()
                finally:
                    conn.close()

            self._send_json({"ok": True, "state": build_payload(for_admin=True)})
            return

        self._send_json({"error": "Not found"}, HTTPStatus.NOT_FOUND)


def main() -> None:
    init_db()
    server = ThreadingHTTPServer((HOST, PORT), TunerHandler)
    print(f"Tuner download site & CMS listening on http://{HOST}:{PORT}", flush=True)
    print(f"SQLite database: {DB_PATH}", flush=True)
    print(f"Admin env user: {ADMIN_USER} (password configured: {bool(ADMIN_PASSWORD)})", flush=True)
    print(f"WebAuthn crypto: {'cryptography' if HAS_CRYPTOGRAPHY else 'openssl'}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
