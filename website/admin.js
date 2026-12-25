let adminState = null;

function toast(message) {
  const el = document.getElementById('toast');
  if (!el) return;
  el.textContent = message;
  el.hidden = false;
  clearTimeout(toast._t);
  toast._t = setTimeout(() => {
    el.hidden = true;
  }, 3000);
}

function formatBytes(bytes) {
  if (!bytes || bytes <= 0) return '—';
  const units = ['B', 'KB', 'MB', 'GB'];
  let val = bytes;
  let i = 0;
  while (val >= 1024 && i < units.length - 1) {
    val /= 1024;
    i += 1;
  }
  return `${val.toFixed(i === 0 ? 0 : 1)} ${units[i]}`;
}

function b64urlToBytes(b64url) {
  const pad = '='.repeat((4 - (b64url.length % 4)) % 4);
  const base64 = (b64url + pad).replaceAll('-', '+').replaceAll('_', '/');
  const raw = atob(base64);
  return Uint8Array.from(raw, (c) => c.charCodeAt(0));
}

function bytesToB64url(buffer) {
  const bytes = new Uint8Array(buffer);
  let binary = '';
  for (let i = 0; i < bytes.byteLength; i += 1) {
    binary += String.fromCharCode(bytes[i]);
  }
  return btoa(binary).replaceAll('+', '-').replaceAll('/', '_').replaceAll('=', '');
}

async function api(path, options = {}) {
  const res = await fetch(path, {
    credentials: 'same-origin',
    headers: {
      ...(options.body && typeof options.body === 'string'
        ? { 'Content-Type': 'application/json' }
        : {}),
      ...(options.headers || {}),
    },
    ...options,
  });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) {
    throw new Error(data.error || `Request failed (${res.status})`);
  }
  return data;
}

function showView(view) {
  document.getElementById('loading-view').hidden = view !== 'loading';
  document.getElementById('auth-view').hidden = view !== 'auth';
  document.getElementById('dashboard-view').hidden = view !== 'dashboard';
}

function configureLogin(status) {
  document.getElementById('auth-title').textContent = 'Tuner Admin';
  document.getElementById('auth-subtitle').textContent =
    'Sign in with your environment credentials or a registered passkey.';
  document.getElementById('auth-submit').textContent = 'Sign In';
  document.getElementById('auth-error').hidden = true;

  const missing = document.getElementById('env-missing-notice');
  if (missing) missing.hidden = Boolean(status.envConfigured);

  const canPasskey = Boolean(status.passkeyCount > 0 && window.PublicKeyCredential);
  document.getElementById('passkey-login-divider').hidden = !canPasskey;
  document.getElementById('passkey-login-btn').hidden = !canPasskey;

  showView('auth');
}

function renderPasskeys(passkeys = []) {
  const list = document.getElementById('passkey-list');
  if (!list) return;

  if (!passkeys.length) {
    list.innerHTML = '<p class="muted small">No passkeys registered yet. Add one above for passwordless sign-in.</p>';
    return;
  }

  list.innerHTML = '';
  passkeys.forEach((pk) => {
    const item = document.createElement('div');
    item.className = 'pk-item';

    const info = document.createElement('div');
    const title = document.createElement('strong');
    title.textContent = pk.label || 'Passkey';
    const meta = document.createElement('small');
    const created = pk.createdAt ? new Date(pk.createdAt).toLocaleString() : '—';
    const used = pk.lastUsedAt ? new Date(pk.lastUsedAt).toLocaleString() : 'Never';
    meta.textContent = `ID: ${pk.credentialId.slice(0, 14)}… · Added: ${created} · Last used: ${used}`;
    info.appendChild(title);
    info.appendChild(meta);

    const btn = document.createElement('button');
    btn.className = 'btn btn-danger btn-sm';
    btn.textContent = 'Remove';
    btn.addEventListener('click', async () => {
      if (!confirm(`Remove passkey "${pk.label}"?`)) return;
      try {
        const res = await api(`/api/admin/passkeys/${pk.id}`, { method: 'DELETE' });
        populateDashboard(res.state);
        toast('Passkey removed');
      } catch (err) {
        toast(err.message);
      }
    });

    item.appendChild(info);
    item.appendChild(btn);
    list.appendChild(item);
  });
}

function populateDashboard(state, username) {
  adminState = state;
  if (username) {
    document.getElementById('admin-user-chip').textContent = username;
  }

  const envDisplay = document.getElementById('env-user-display');
  if (envDisplay) envDisplay.textContent = state.adminUserEnv || 'admin';

  // Releases
  ['macos', 'androidTv'].forEach((platform) => {
    const r = state.platforms?.[platform];
    if (!r) return;

    const badge = document.getElementById(`badge-${platform}`);
    if (badge) {
      badge.classList.toggle('is-published', Boolean(r.published && r.hasFile));
      if (r.published && r.hasFile) badge.textContent = 'Published';
      else if (r.hasFile) badge.textContent = 'Draft (file ready)';
      else badge.textContent = 'No file';
    }

    document.getElementById(`meta-file-${platform}`).textContent = r.hasFile
      ? r.fileName
      : 'None uploaded';
    document.getElementById(`meta-size-${platform}`).textContent = r.hasFile
      ? formatBytes(r.sizeBytes)
      : '—';
    document.getElementById(`meta-sha-${platform}`).textContent = r.sha256 || '—';

    const dlLink = document.getElementById(`dl-preview-${platform}`);
    dlLink.hidden = !r.hasFile;
    if (r.hasFile) dlLink.href = r.downloadPath;

    const delBtn = document.getElementById(`del-${platform}`);
    delBtn.hidden = !r.hasFile;

    const form = document.querySelector(`[data-release-form="${platform}"]`);
    if (form) {
      form.version.value = r.version || '';
      form.build.value = r.build || '';
      form.arch.value = r.arch || '';
      form.minOs.value = r.minOs || '';
      form.subtitle.value = r.subtitle || '';
      form.externalFallbackUrl.value = r.externalFallbackUrl || '';
      form.notes.value = (r.notes || []).join('\n');
      form.published.checked = Boolean(r.published);
    }
  });

  // App Store
  const as = state.appStore || {};
  document.getElementById('as-enabled').checked = Boolean(as.enabled);
  document.getElementById('as-label').value = as.label || 'Get it on the App Store';
  document.getElementById('as-url').value = as.url || '';
  document.getElementById('as-note').value = as.note || '';
  updateAppStorePreview();

  // Site Content
  document.getElementById('c-name').value = state.appName || 'Tuner';
  document.getElementById('c-version').value = state.version || '1.0.0';
  document.getElementById('c-eyebrow').value = state.heroEyebrow || '';
  document.getElementById('c-subtitle').value = state.heroSubtitle || '';
  document.getElementById('c-disclaimer').value = state.footerDisclaimer || '';
  document.getElementById('c-repo').value = state.repoUrl || '';
  document.getElementById('c-actions').value = state.actionsUrl || '';

  // Passkeys
  renderPasskeys(state.passkeys || []);
  const supportNote = document.getElementById('passkey-support-note');
  if (supportNote) {
    supportNote.hidden = Boolean(window.PublicKeyCredential && window.isSecureContext);
  }
}

function updateAppStorePreview() {
  const label = document.getElementById('as-label').value.trim() || 'Get it on the App Store';
  document.getElementById('as-preview-label').textContent = label;
}

function uploadFile(platform, file) {
  if (!file) return;
  const wrap = document.getElementById(`progress-wrap-${platform}`);
  const bar = document.getElementById(`progress-bar-${platform}`);
  const label = document.getElementById(`progress-label-${platform}`);

  wrap.hidden = false;
  bar.style.width = '0%';
  label.textContent = '0%';

  const xhr = new XMLHttpRequest();
  xhr.open('POST', `/api/admin/upload/${platform}?filename=${encodeURIComponent(file.name)}`);
  xhr.withCredentials = true;
  xhr.setRequestHeader('X-Filename', file.name);
  xhr.setRequestHeader('Content-Type', 'application/octet-stream');

  xhr.upload.onprogress = (e) => {
    if (!e.lengthComputable) return;
    const pct = Math.round((e.loaded / e.total) * 100);
    bar.style.width = `${pct}%`;
    label.textContent = `${pct}%`;
  };

  xhr.onload = () => {
    try {
      const data = JSON.parse(xhr.responseText || '{}');
      if (xhr.status >= 200 && xhr.status < 300) {
        populateDashboard(data.state);
        toast(`Uploaded ${file.name}`);
      } else {
        toast(data.error || 'Upload failed');
      }
    } catch {
      toast('Upload failed');
    } finally {
      setTimeout(() => {
        wrap.hidden = true;
      }, 900);
    }
  };

  xhr.onerror = () => {
    toast('Network error during upload');
    wrap.hidden = true;
  };

  xhr.send(file);
}

async function registerPasskey(label) {
  if (!window.PublicKeyCredential) {
    throw new Error('Passkeys are not supported in this browser.');
  }
  const { options } = await api('/api/admin/passkeys/register/begin', { method: 'POST' });

  const publicKey = {
    challenge: b64urlToBytes(options.challenge),
    rp: options.rp,
    user: {
      id: b64urlToBytes(options.user.id),
      name: options.user.name,
      displayName: options.user.displayName,
    },
    pubKeyCredParams: options.pubKeyCredParams,
    authenticatorSelection: options.authenticatorSelection,
    excludeCredentials: (options.excludeCredentials || []).map((c) => ({
      type: c.type,
      id: b64urlToBytes(c.id),
    })),
    timeout: options.timeout,
    attestation: options.attestation || 'none',
  };

  const credential = await navigator.credentials.create({ publicKey });
  if (!credential) {
    throw new Error('Passkey registration was cancelled.');
  }

  const spki = credential.response.getPublicKey?.();
  if (!spki) {
    throw new Error('Your browser did not expose getPublicKey() for this passkey.');
  }

  const res = await api('/api/admin/passkeys/register/finish', {
    method: 'POST',
    body: JSON.stringify({
      id: credential.id,
      clientDataJSON: bytesToB64url(credential.response.clientDataJSON),
      publicKeySpki: bytesToB64url(spki),
      algorithm: credential.response.getPublicKeyAlgorithm?.() ?? -7,
      label,
    }),
  });
  populateDashboard(res.state);
}

async function signInWithPasskey() {
  if (!window.PublicKeyCredential) {
    throw new Error('Passkeys are not supported in this browser.');
  }
  const { options } = await api('/api/admin/passkeys/login/begin', { method: 'POST' });

  const publicKey = {
    challenge: b64urlToBytes(options.challenge),
    rpId: options.rpId,
    allowCredentials: (options.allowCredentials || []).map((c) => ({
      type: c.type,
      id: b64urlToBytes(c.id),
    })),
    userVerification: options.userVerification || 'preferred',
    timeout: options.timeout,
  };

  const assertion = await navigator.credentials.get({ publicKey });
  if (!assertion) {
    throw new Error('Passkey sign-in was cancelled.');
  }

  const loginRes = await api('/api/admin/passkeys/login/finish', {
    method: 'POST',
    body: JSON.stringify({
      id: assertion.id,
      clientDataJSON: bytesToB64url(assertion.response.clientDataJSON),
      authenticatorData: bytesToB64url(assertion.response.authenticatorData),
      signature: bytesToB64url(assertion.response.signature),
    }),
  });
  const state = await api('/api/admin/state');
  populateDashboard(state, loginRes.username);
  showView('dashboard');
  toast('Signed in with Passkey');
}

async function boot() {
  try {
    const status = await api('/api/admin/status');
    if (status.authenticated) {
      const state = await api('/api/admin/state');
      populateDashboard(state, status.username);
      showView('dashboard');
    } else {
      configureLogin(status);
    }
  } catch (err) {
    toast(err.message);
    configureLogin({ envConfigured: false, passkeyCount: 0 });
  }
}

document.addEventListener('DOMContentLoaded', () => {
  boot();

  // Password login
  document.getElementById('auth-form').addEventListener('submit', async (e) => {
    e.preventDefault();
    const errEl = document.getElementById('auth-error');
    errEl.hidden = true;
    const username = document.getElementById('auth-username').value.trim();
    const password = document.getElementById('auth-password').value;

    try {
      const res = await api('/api/admin/login', {
        method: 'POST',
        body: JSON.stringify({ username, password }),
      });
      const state = await api('/api/admin/state');
      populateDashboard(state, res.username);
      showView('dashboard');
      toast('Signed in');
    } catch (err) {
      errEl.textContent = err.message;
      errEl.hidden = false;
    }
  });

  // Passkey login
  document.getElementById('passkey-login-btn').addEventListener('click', async () => {
    const errEl = document.getElementById('auth-error');
    errEl.hidden = true;
    try {
      await signInWithPasskey();
    } catch (err) {
      errEl.textContent = err.message;
      errEl.hidden = false;
    }
  });

  // Logout
  document.getElementById('logout-btn').addEventListener('click', async () => {
    await api('/api/admin/logout', { method: 'POST' }).catch(() => {});
    document.getElementById('auth-password').value = '';
    const status = await api('/api/admin/status').catch(() => ({ envConfigured: true, passkeyCount: 0 }));
    configureLogin(status);
  });

  // Tabs
  document.querySelectorAll('.tab-btn').forEach((btn) => {
    btn.addEventListener('click', () => {
      const target = btn.dataset.tab;
      document.querySelectorAll('.tab-btn').forEach((b) =>
        b.classList.toggle('is-active', b === btn)
      );
      document.querySelectorAll('.tab-panel').forEach((p) =>
        p.classList.toggle('is-active', p.dataset.panel === target)
      );
    });
  });

  // Dropzones
  document.querySelectorAll('.dropzone').forEach((zone) => {
    const platform = zone.dataset.platform;
    const input = document.getElementById(`file-${platform}`);
    zone.addEventListener('click', () => input.click());
    input.addEventListener('change', () => {
      if (input.files?.[0]) uploadFile(platform, input.files[0]);
      input.value = '';
    });
    zone.addEventListener('dragover', (e) => {
      e.preventDefault();
      zone.classList.add('is-dragover');
    });
    zone.addEventListener('dragleave', () => zone.classList.remove('is-dragover'));
    zone.addEventListener('drop', (e) => {
      e.preventDefault();
      zone.classList.remove('is-dragover');
      const file = e.dataTransfer?.files?.[0];
      if (file) uploadFile(platform, file);
    });
  });

  // Delete uploaded files
  ['macos', 'androidTv'].forEach((platform) => {
    document.getElementById(`del-${platform}`).addEventListener('click', async () => {
      if (!confirm(`Delete the uploaded file for ${platform}?`)) return;
      try {
        const res = await api(`/api/admin/upload/${platform}`, { method: 'DELETE' });
        populateDashboard(res.state);
        toast('File deleted');
      } catch (err) {
        toast(err.message);
      }
    });
  });

  // Save release forms
  document.querySelectorAll('[data-release-form]').forEach((form) => {
    form.addEventListener('submit', async (e) => {
      e.preventDefault();
      const platform = form.dataset.releaseForm;
      const existing = adminState?.platforms?.[platform] || {};
      const payload = {
        label: existing.label || platform,
        version: form.version.value.trim(),
        build: form.build.value.trim(),
        arch: form.arch.value.trim(),
        minOs: form.minOs.value.trim(),
        subtitle: form.subtitle.value.trim(),
        expectedSize: existing.expectedSize || 'TBD',
        externalFallbackUrl: form.externalFallbackUrl.value.trim(),
        notes: form.notes.value
          .split('\n')
          .map((l) => l.trim())
          .filter(Boolean),
        published: form.published.checked,
      };
      try {
        const res = await api(`/api/admin/releases/${platform}`, {
          method: 'PUT',
          body: JSON.stringify(payload),
        });
        populateDashboard(res.state);
        toast(`Saved ${platform === 'macos' ? 'macOS' : 'Android TV'} release`);
      } catch (err) {
        toast(err.message);
      }
    });
  });

  // App Store preview + save
  document.getElementById('as-label').addEventListener('input', updateAppStorePreview);
  document.getElementById('appstore-form').addEventListener('submit', async (e) => {
    e.preventDefault();
    const payload = {
      ...adminState,
      appStore: {
        enabled: document.getElementById('as-enabled').checked,
        label: document.getElementById('as-label').value.trim(),
        url: document.getElementById('as-url').value.trim(),
        note: document.getElementById('as-note').value.trim(),
      },
    };
    try {
      const res = await api('/api/admin/settings', {
        method: 'PUT',
        body: JSON.stringify(payload),
      });
      populateDashboard(res.state);
      toast('App Store settings saved');
    } catch (err) {
      toast(err.message);
    }
  });

  // Site Content save
  document.getElementById('content-form').addEventListener('submit', async (e) => {
    e.preventDefault();
    const payload = {
      ...adminState,
      appName: document.getElementById('c-name').value.trim(),
      version: document.getElementById('c-version').value.trim(),
      heroEyebrow: document.getElementById('c-eyebrow').value.trim(),
      heroSubtitle: document.getElementById('c-subtitle').value.trim(),
      footerDisclaimer: document.getElementById('c-disclaimer').value.trim(),
      repoUrl: document.getElementById('c-repo').value.trim(),
      actionsUrl: document.getElementById('c-actions').value.trim(),
    };
    try {
      const res = await api('/api/admin/settings', {
        method: 'PUT',
        body: JSON.stringify(payload),
      });
      populateDashboard(res.state);
      toast('Site content saved');
    } catch (err) {
      toast(err.message);
    }
  });

  // Register Passkey
  document.getElementById('passkey-register-form').addEventListener('submit', async (e) => {
    e.preventDefault();
    const labelInput = document.getElementById('pk-label');
    try {
      await registerPasskey(labelInput.value.trim());
      labelInput.value = '';
      toast('Passkey registered');
    } catch (err) {
      toast(err.message);
    }
  });
});
