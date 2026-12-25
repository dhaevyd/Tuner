let releaseState = null;

function showToast(message) {
  const el = document.getElementById('toast');
  if (!el) return;
  el.textContent = message;
  el.hidden = false;
  clearTimeout(showToast._timer);
  showToast._timer = setTimeout(() => {
    el.hidden = true;
  }, 2400);
}

async function copyText(text, successMsg = 'Copied to clipboard') {
  try {
    await navigator.clipboard.writeText(text);
    showToast(successMsg);
  } catch {
    const ta = document.createElement('textarea');
    ta.value = text;
    ta.style.position = 'fixed';
    ta.style.opacity = '0';
    document.body.appendChild(ta);
    ta.select();
    document.execCommand('copy');
    ta.remove();
    showToast(successMsg);
  }
}

function detectPlatform() {
  const ua = (navigator.userAgent || '').toLowerCase();
  if (ua.includes('android')) {
    return 'androidTv';
  }
  if (ua.includes('mac os x') || ua.includes('macintosh')) {
    return 'macos';
  }
  return null;
}

function formatBytes(bytes) {
  if (!bytes || bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB'];
  let val = bytes;
  let i = 0;
  while (val >= 1024 && i < units.length - 1) {
    val /= 1024;
    i += 1;
  }
  return `${val.toFixed(i === 0 ? 0 : 1)} ${units[i]}`;
}

async function loadReleases() {
  try {
    const res = await fetch('/api/releases', { cache: 'no-store' });
    if (res.ok) {
      releaseState = await res.json();
      applyReleaseState(releaseState);
      return;
    }
  } catch {
    // Fallback to static manifest when hosted without server.py
  }

  try {
    const res = await fetch('/manifest.json', { cache: 'no-store' });
    if (res.ok) {
      const data = await res.json();
      Object.values(data.platforms || {}).forEach((p) => {
        p.available = false;
      });
      releaseState = data;
      applyReleaseState(releaseState);
    }
  } catch (err) {
    console.warn('Could not load release metadata:', err);
  }
}

function applyReleaseState(data) {
  if (!data) return;

  const navVer = document.getElementById('nav-version');
  if (navVer && data.version) navVer.textContent = `v${data.version}`;

  const eyebrow = document.getElementById('hero-eyebrow');
  if (eyebrow) {
    eyebrow.textContent = data.heroEyebrow || (data.version ? `v${data.version} · macOS & Android TV` : '');
  }

  const heroSub = document.getElementById('hero-subtitle');
  if (heroSub && data.heroSubtitle) {
    heroSub.textContent = data.heroSubtitle;
  }

  const brandName = document.querySelector('.brand-name');
  if (brandName && data.appName) brandName.textContent = data.appName;

  const footerName = document.getElementById('footer-app-name');
  if (footerName && data.appName) footerName.textContent = data.appName;

  const footerDisc = document.getElementById('footer-disclaimer');
  if (footerDisc && data.footerDisclaimer) footerDisc.textContent = data.footerDisclaimer;

  const repoLink = document.getElementById('footer-repo-link');
  if (repoLink && data.repoUrl) repoLink.href = data.repoUrl;

  // App Store button (published via /admin CMS)
  const store = data.appStore || {};
  const showStore = Boolean(store.enabled && store.url);
  const heroStoreBtn = document.getElementById('hero-appstore-btn');
  const heroStoreLabel = document.getElementById('hero-appstore-label');
  const dlStoreBanner = document.getElementById('downloads-appstore-banner');
  const dlStoreBtn = document.getElementById('downloads-appstore-btn');
  const dlStoreLabel = document.getElementById('downloads-appstore-label');
  const dlStoreNote = document.getElementById('downloads-appstore-note');

  if (heroStoreBtn) {
    heroStoreBtn.hidden = !showStore;
    if (showStore) {
      heroStoreBtn.href = store.url;
      if (heroStoreLabel) heroStoreLabel.textContent = store.label || 'Get it on the App Store';
    }
  }
  if (dlStoreBanner && dlStoreBtn) {
    dlStoreBanner.hidden = !showStore;
    if (showStore) {
      dlStoreBtn.href = store.url;
      if (dlStoreLabel) dlStoreLabel.textContent = store.label || 'Get it on the App Store';
      if (dlStoreNote && store.note) dlStoreNote.textContent = store.note;
    }
  }

  ['macos', 'androidTv'].forEach((key) => {
    const p = data.platforms?.[key];
    if (!p) return;

    const statusEl = document.getElementById(`${key}-status`);
    if (statusEl) {
      statusEl.classList.remove('is-ready', 'is-pending');
      if (p.available) {
        statusEl.textContent = 'Ready to download';
        statusEl.classList.add('is-ready');
      } else {
        statusEl.textContent = 'Awaiting upload';
        statusEl.classList.add('is-pending');
      }
    }

    const subtitleEl = document.getElementById(`${key}-subtitle`);
    if (subtitleEl && p.subtitle) subtitleEl.textContent = p.subtitle;

    const versionEl = document.getElementById(`${key}-version`);
    if (versionEl && p.version) versionEl.textContent = p.version;

    const fileEl = document.getElementById(`${key}-file`);
    if (fileEl && p.fileName) fileEl.textContent = p.fileName;

    const sizeEl = document.getElementById(`${key}-size`);
    if (sizeEl) {
      sizeEl.textContent = p.available && p.sizeBytes
        ? formatBytes(p.sizeBytes)
        : (p.expectedSize || 'TBD');
    }

    const archEl = document.getElementById(`${key}-arch`);
    if (archEl && p.arch) archEl.textContent = p.arch;

    const shaEl = document.getElementById(`${key}-sha`);
    if (shaEl) {
      shaEl.textContent = p.sha256 ? p.sha256 : 'Not uploaded yet';
    }

    const notesEl = document.getElementById(`${key}-notes`);
    if (notesEl && Array.isArray(p.notes)) {
      notesEl.innerHTML = p.notes.map((n) => `<li>${escapeHtml(n)}</li>`).join('');
    }
  });

  const ciLink = document.getElementById('macos-ci-link');
  if (ciLink && data.platforms?.macos?.externalFallbackUrl) {
    ciLink.href = data.platforms.macos.externalFallbackUrl;
  }

  const detected = detectPlatform();
  if (detected) {
    const card = document.getElementById(`card-${detected}`);
    if (card) card.classList.add('is-detected');
  }
}

function escapeHtml(str) {
  return String(str)
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&#39;');
}

function openPendingModal(platformKey) {
  const modal = document.getElementById('release-modal');
  const p = releaseState?.platforms?.[platformKey];
  const fileName = p?.fileName || (platformKey === 'macos' ? 'Tuner.dmg' : 'Tuner-AndroidTV.apk');

  document.getElementById('modal-title').textContent = `${fileName} is not uploaded yet`;
  document.getElementById('modal-path').textContent = `website/downloads/${fileName}`;

  const fallback = document.getElementById('modal-fallback-link');
  if (p?.externalFallbackUrl) {
    fallback.href = p.externalFallbackUrl;
    fallback.hidden = false;
  } else {
    fallback.hidden = true;
  }

  modal.hidden = false;
}

function closeModal() {
  document.getElementById('release-modal').hidden = true;
}

function handleDownload(platformKey) {
  const p = releaseState?.platforms?.[platformKey];
  if (p?.available && p.downloadPath) {
    const link = document.createElement('a');
    link.href = p.downloadPath;
    link.download = p.fileName || '';
    document.body.appendChild(link);
    link.click();
    link.remove();
    showToast(`Starting ${p.fileName} download…`);
    return;
  }
  openPendingModal(platformKey);
}

function fitMacWindowShowcase() {
  const viewport = document.getElementById('mac-window-viewport');
  const win = document.getElementById('mac-window');
  if (!viewport || !win) return;

  if (window.innerWidth <= 900) {
    const baseWidth = 1060;
    const avail = viewport.clientWidth || window.innerWidth - 48;
    const scale = Math.min(1, avail / baseWidth);
    win.style.width = `${baseWidth}px`;
    win.style.transform = `scale(${scale})`;
    // Set explicit height matching the scaled desktop window
    viewport.style.height = `${Math.ceil(win.offsetHeight * scale)}px`;
  } else {
    win.style.width = '';
    win.style.transform = '';
    viewport.style.height = '';
  }
}

// Wire interactions
document.addEventListener('DOMContentLoaded', () => {
  loadReleases();
  fitMacWindowShowcase();
  window.addEventListener('resize', fitMacWindowShowcase);
  window.addEventListener('orientationchange', fitMacWindowShowcase);
  if (document.fonts?.ready) {
    document.fonts.ready.then(fitMacWindowShowcase);
  }

  // Download buttons
  document.querySelectorAll('.download-trigger').forEach((btn) => {
    btn.addEventListener('click', () => handleDownload(btn.dataset.platform));
  });

  // Showcase tabs
  document.querySelectorAll('.showcase-tab').forEach((tab) => {
    tab.addEventListener('click', () => {
      const target = tab.dataset.preview;
      document.querySelectorAll('.showcase-tab').forEach((t) => {
        const active = t === tab;
        t.classList.toggle('is-active', active);
        t.setAttribute('aria-selected', String(active));
      });
      document.querySelectorAll('.preview-panel').forEach((panel) => {
        panel.classList.toggle('is-active', panel.dataset.panel === target);
      });
      document.querySelectorAll('.sb-item[data-sb]').forEach((item) => {
        item.classList.toggle('is-active', item.dataset.sb === target);
      });
      requestAnimationFrame(fitMacWindowShowcase);
    });
  });

  // Install tabs
  document.querySelectorAll('.install-tab').forEach((tab) => {
    tab.addEventListener('click', () => {
      const target = tab.dataset.install;
      document.querySelectorAll('.install-tab').forEach((t) => {
        const active = t === tab;
        t.classList.toggle('is-active', active);
        t.setAttribute('aria-selected', String(active));
      });
      document.querySelectorAll('.install-body').forEach((body) => {
        body.classList.toggle('is-active', body.dataset.installPanel === target);
      });
    });
  });

  // Copy buttons
  document.querySelectorAll('[data-copy-target]').forEach((btn) => {
    btn.addEventListener('click', () => {
      const target = document.getElementById(btn.dataset.copyTarget);
      if (!target) return;
      const val = target.textContent.trim();
      if (!val || val === 'Not uploaded yet') {
        showToast('Checksum will appear once the file is uploaded');
        return;
      }
      copyText(val);
    });
  });

  // Copy direct APK URL
  const copyApkBtn = document.getElementById('copy-apk-url');
  if (copyApkBtn) {
    copyApkBtn.addEventListener('click', () => {
      const url = `${window.location.origin}/downloads/Tuner-AndroidTV.apk`;
      copyText(url, 'APK URL copied');
    });
  }

  // Modal controls
  document.getElementById('modal-close')?.addEventListener('click', closeModal);
  document.getElementById('modal-dismiss')?.addEventListener('click', closeModal);
  document.getElementById('release-modal')?.addEventListener('click', (e) => {
    if (e.target.id === 'release-modal') closeModal();
  });
  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape') closeModal();
  });

  // Mobile menu
  const menuBtn = document.getElementById('mobile-menu-btn');
  const mobileNav = document.getElementById('mobile-nav');
  if (menuBtn && mobileNav) {
    menuBtn.addEventListener('click', () => {
      const isOpen = !mobileNav.hidden;
      mobileNav.hidden = isOpen;
      menuBtn.setAttribute('aria-expanded', String(!isOpen));
    });
    mobileNav.querySelectorAll('a').forEach((a) => {
      a.addEventListener('click', () => {
        mobileNav.hidden = true;
        menuBtn.setAttribute('aria-expanded', 'false');
      });
    });
  }
});
