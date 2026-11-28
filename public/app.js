/* ==========================================================================
   LUMEN — Full YouTube Ad-Free Client (Google OAuth, Shorts, Chapters, PiP)
   ========================================================================== */

const STORAGE_KEY = 'lumen_app_state_v2';

function makeSessionId() {
  const arr = new Uint8Array(16);
  crypto.getRandomValues(arr);
  return Array.from(arr, (b) => b.toString(16).padStart(2, '0')).join('');
}

const DEFAULT_STATE = {
  sessionId: makeSessionId(),
  googleCredentials: null,
  googleAccount: null,
  bannerDismissed: false,
  settings: {
    darkMode: true,
    autoplay: true,
    audioDefault: false,
    quality: 'auto',
    sbSponsor: true,
    sbIntro: true,
    sbSelfPromo: true
  },
  subscriptions: [],
  watchLater: [],
  favorites: [],
  history: [],
  playlists: [],
  queue: []
};

let state = loadState();
let currentTab = 'home';
let currentCategory = 'forYou';
let currentSearchType = 'video';
let currentLibTab = 'history';
let activePlaylistId = null;

// Google synced library cache
let googleLibrary = null;

// Player runtime state
let currentVideo = null;
let currentComments = null;
let hlsInstance = null;
let ytEmbedPlayer = null;
let ytEmbedTicker = null;
let isEmbedFallback = false;
let isAudioMode = false;
let playbackRate = 1;
let isLooping = false;
let sleepTimerId = null;
let sleepTimerEndAt = null;
let sleepAtVideoEnd = false;
let skippedSegmentIds = new Set();
let lastProgressSave = 0;

// Shorts runtime state
let shortsList = [];
let shortsPage = 0;
let shortsTopic = '';
let shortsObserver = null;
let shortsHlsMap = new Map();
let shortsMuted = false;

// Auth polling timer
let authPollInterval = null;

const $ = (id) => document.getElementById(id);

function loadState() {
  try {
    const raw = localStorage.getItem(STORAGE_KEY);
    if (!raw) return structuredClone(DEFAULT_STATE);
    const p = JSON.parse(raw);
    return {
      ...structuredClone(DEFAULT_STATE),
      ...p,
      sessionId: p.sessionId || makeSessionId(),
      settings: { ...DEFAULT_STATE.settings, ...(p.settings || {}) }
    };
  } catch {
    return structuredClone(DEFAULT_STATE);
  }
}

function saveState() {
  try {
    localStorage.setItem(STORAGE_KEY, JSON.stringify(state));
  } catch {
    // ignore
  }
}

function escapeHtml(str) {
  return String(str || '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function extractYouTubeId(input) {
  const s = String(input || '').trim();
  if (/^[a-zA-Z0-9_-]{11}$/.test(s)) return s;
  const patterns = [
    /[?&]v=([a-zA-Z0-9_-]{11})/,
    /youtu\.be\/([a-zA-Z0-9_-]{11})/,
    /youtube\.com\/shorts\/([a-zA-Z0-9_-]{11})/,
    /youtube\.com\/embed\/([a-zA-Z0-9_-]{11})/,
    /youtube\.com\/live\/([a-zA-Z0-9_-]{11})/
  ];
  for (const re of patterns) {
    const m = s.match(re);
    if (m) return m[1];
  }
  return null;
}

function showToast(message, actionLabel, actionFn, durationMs = 3200) {
  const container = $('toastContainer');
  const el = document.createElement('div');
  el.className = 'toast';
  el.innerHTML = `<span>${escapeHtml(message)}</span>`;
  if (actionLabel && typeof actionFn === 'function') {
    const btn = document.createElement('button');
    btn.className = 'toast-action';
    btn.textContent = actionLabel;
    btn.onclick = () => { actionFn(); el.remove(); };
    el.appendChild(btn);
  }
  container.appendChild(el);
  setTimeout(() => el.remove(), durationMs);
}

async function apiJson(url, opts = {}) {
  const headers = {
    'X-Lumen-Session': state.sessionId,
    ...(opts.headers || {})
  };
  const res = await fetch(url, { ...opts, headers });
  if (!res.ok) {
    const err = await res.json().catch(() => ({}));
    throw new Error(err.error || `Error HTTP ${res.status}`);
  }
  return res.json();
}

function prefetchIds(ids) {
  if (!ids?.length) return;
  fetch('/api/prefetch', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', 'X-Lumen-Session': state.sessionId },
    body: JSON.stringify({ ids: ids.slice(0, 3) })
  }).catch(() => {});
}

function getActiveMediaEl() {
  return isAudioMode ? $('audioPlayer') : $('videoPlayer');
}

// ==========================================================================
// GOOGLE ACCOUNT AUTHENTICATION (Official Device Flow + Cloud Auto-Restore)
// ==========================================================================
function syncAccountUI() {
  const acc = state.googleAccount;
  const signedIn = Boolean(acc && state.googleCredentials);

  const headerBtn = $('headerAccountBtn');
  headerBtn.classList.toggle('signed-in', signedIn);
  if (signedIn && acc.avatar) {
    $('headerAvatarImg').src = acc.avatar;
    $('headerAvatarImg').classList.remove('hidden');
    $('headerAvatarIcon').classList.add('hidden');
  } else {
    $('headerAvatarImg').classList.add('hidden');
    $('headerAvatarIcon').classList.remove('hidden');
  }

  $('googleConnectBanner').classList.toggle('hidden', signedIn || state.bannerDismissed);

  if (signedIn) {
    $('accountName').textContent = acc.name || 'Cuenta Google conectada';
    $('accountHandle').textContent = acc.handle || 'Feed personalizado y suscripciones sincronizadas';
    if (acc.avatar) {
      $('accountAvatarLg').innerHTML = `<img src="${escapeHtml(acc.avatar)}" alt="" />`;
    }
    $('connectGoogleBtn').classList.add('hidden');
    $('syncGoogleBtn').classList.remove('hidden');
    $('logoutGoogleBtn').classList.remove('hidden');
  } else {
    $('accountName').textContent = 'Sin cuenta de Google';
    $('accountHandle').textContent = 'Conecta tu cuenta para ver tu YouTube real sin anuncios';
    $('accountAvatarLg').innerHTML = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M20 21v-2a4 4 0 0 0-4-4H8a4 4 0 0 0-4 4v2"/><circle cx="12" cy="7" r="4"/></svg>';
    $('connectGoogleBtn').classList.remove('hidden');
    $('syncGoogleBtn').classList.add('hidden');
    $('logoutGoogleBtn').classList.add('hidden');
  }
}

async function ensureSessionRestored() {
  if (!state.googleCredentials) {
    syncAccountUI();
    return;
  }
  try {
    const status = await apiJson('/api/auth/status');
    if (status.signedIn) {
      state.googleAccount = status.account || state.googleAccount;
      saveState();
      syncAccountUI();
      return;
    }
    // Cloud container restarted -> transparently restore user's OAuth credentials!
    const restored = await apiJson('/api/auth/restore', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ sessionId: state.sessionId, credentials: state.googleCredentials })
    });
    if (restored.signedIn) {
      state.googleAccount = restored.account;
      saveState();
    }
  } catch {
    // Keep UI graceful if offline
  }
  syncAccountUI();
}

async function openGoogleLoginModal() {
  clearInterval(authPollInterval);
  openModal('Conectar tu cuenta de Google', (body) => {
    body.innerHTML = `
      <p style="font-size:14px;color:var(--text-secondary);margin-top:0;line-height:1.5;">
        Solicitando código oficial de dispositivo a Google...<br/>
        Tu contraseña <strong>nunca</strong> pasa por Lumen: autorizas directamente en <strong>google.com/device</strong>.
      </p>
      <div style="display:flex;justify-content:center;padding:24px 0;"><div class="spinner"></div></div>
    `;
  });

  try {
    const flow = await apiJson('/api/auth/start', { method: 'POST' });
    state.sessionId = flow.sessionId || state.sessionId;
    saveState();

    const checkAuthNow = async () => {
      try {
        const res = await apiJson(`/api/auth/poll/${encodeURIComponent(flow.flowId)}`);
        if (res.status === 'authenticated') {
          clearInterval(authPollInterval);
          state.googleCredentials = res.credentials;
          state.googleAccount = res.account;
          saveState();
          syncAccountUI();
          closeModal();
          showToast(`✨ ¡Cuenta conectada! ${res.account?.name || ''}`);
          shortsList = [];
          shortsPage = 0;
          googleLibrary = null;
          loadCategoryFeed('forYou');
          loadGoogleLibrary();
          if (currentTab === 'subscriptions') loadSubscriptionsView();
          if (currentVideo) openVideo(currentVideo.id, currentVideo);
        } else if (res.status === 'error' || res.status === 'expired') {
          clearInterval(authPollInterval);
          const st = $('authPollStatus');
          if (st) st.textContent = 'Código caducado o cancelado. Pulsa reintentar.';
        }
      } catch {
        // retry next tick
      }
    };

    openModal('Conectar tu cuenta de Google', (body) => {
      body.innerHTML = `
        <p style="font-size:13.5px;color:var(--text-secondary);margin-top:0;line-height:1.5;">
          <strong>Paso 1:</strong> Toca <strong>Copiar y abrir Google</strong>.<br/>
          <strong>Paso 2:</strong> Inicia sesión en Google, pega el código y pulsa <em>Permitir</em>.<br/>
          <strong>Paso 3:</strong> Vuelve a Lumen: tu cuenta y tus vídeos se sincronizarán solos.
        </p>
        <div class="auth-code-box">
          <div style="font-size:12px;color:var(--text-secondary);font-weight:600;">TU CÓDIGO DE GOOGLE</div>
          <div class="auth-code-value" id="googleDeviceCode">${escapeHtml(flow.userCode)}</div>
          <button class="coral-text-btn small" id="copyCodeBtn">📋 Copiar código</button>
        </div>
        <a id="openGoogleDeviceLink" href="${escapeHtml(flow.verificationUrl)}" target="_blank" rel="noopener" class="coral-btn" style="display:block;text-align:center;text-decoration:none;width:100%;margin-bottom:10px;">
          Copiar código y abrir Google ↗
        </a>
        <button class="glass-btn" id="manualCheckAuthBtn" style="width:100%;margin-bottom:8px;">
          Ya he confirmado en Google — comprobar ahora
        </button>
        <div id="authPollStatus" style="text-align:center;font-size:12.5px;color:var(--text-secondary);padding:4px 0;">
          Esperando confirmación automática de Google...
        </div>
      `;

      const copyCode = async () => {
        try {
          await navigator.clipboard.writeText(flow.userCode);
          showToast('Código copiado: ' + flow.userCode);
        } catch {
          showToast('Tu código es: ' + flow.userCode);
        }
      };

      $('copyCodeBtn').onclick = copyCode;
      $('openGoogleDeviceLink').onclick = () => { copyCode(); };
      $('manualCheckAuthBtn').onclick = () => {
        $('authPollStatus').textContent = 'Comprobando con Google...';
        checkAuthNow();
      };
    });

    authPollInterval = setInterval(checkAuthNow, 3000);
  } catch (err) {
    openModal('Conectar tu cuenta de Google', (body) => {
      body.innerHTML = `
        <p style="font-size:14px;color:var(--text-secondary);margin-top:0;line-height:1.5;">
          El servidor estaba despertando o hubo un error al pedir el código a Google:<br/>
          <strong style="color:#ff6961;">${escapeHtml(err.message)}</strong>
        </p>
        <button class="coral-btn" id="retryGoogleAuthBtn" style="width:100%;">Reintentar ahora</button>
      `;
      $('retryGoogleAuthBtn').onclick = openGoogleLoginModal;
    });
  }
}

async function logoutGoogle() {
  try { await apiJson('/api/auth/logout', { method: 'POST' }); } catch { /* ignore */ }
  state.googleCredentials = null;
  state.googleAccount = null;
  googleLibrary = null;
  saveState();
  syncAccountUI();
  showToast('Cuenta de Google desconectada');
  loadCategoryFeed('forYou');
  if (currentTab === 'you') renderLibraryView();
}

// ==========================================================================
// THEME, SETTINGS & CARDS
// ==========================================================================
function applySettingsUI() {
  document.documentElement.setAttribute('data-theme', state.settings.darkMode ? 'dark' : 'light');
  const meta = document.querySelector('meta[name="theme-color"]');
  if (meta) meta.setAttribute('content', state.settings.darkMode ? '#08090E' : '#F3F3F8');

  $('settingDarkMode').checked = state.settings.darkMode;
  $('settingAutoplay').checked = state.settings.autoplay;
  $('playerAutoplayToggle').checked = state.settings.autoplay;
  $('settingAudioDefault').checked = state.settings.audioDefault;
  $('settingQuality').value = state.settings.quality;
  $('settingSbSponsor').checked = state.settings.sbSponsor;
  $('settingSbIntro').checked = state.settings.sbIntro;
  $('settingSbSelfPromo').checked = state.settings.sbSelfPromo;
  $('queueCountBadge').textContent = String(state.queue.length);
}

function renderSkeletons(container, count = 6) {
  container.innerHTML = Array.from({ length: count }, () => `
    <div class="skeleton-card">
      <div class="skeleton-thumb"></div>
      <div class="skeleton-lines">
        <div class="skeleton-line"></div>
        <div class="skeleton-line short"></div>
      </div>
    </div>
  `).join('');
}

function createVideoCard(video) {
  const card = document.createElement('article');
  card.className = 'video-card';

  const hist = state.history.find((h) => h.id === video.id);
  const progressPct = hist && hist.duration > 10
    ? Math.min(100, Math.round((hist.progress / hist.duration) * 100))
    : 0;
  const metaParts = [video.author, video.views, video.published].filter(Boolean);
  const initial = (video.author || video.title || '?').charAt(0).toUpperCase();

  card.innerHTML = `
    <div class="thumb-wrap">
      <img src="${escapeHtml(video.thumbnail)}" alt="" loading="lazy" />
      ${video.duration ? `<span class="duration-badge ${video.isLive ? 'live' : ''}">${escapeHtml(video.duration)}</span>` : ''}
      ${progressPct > 2 ? `<div class="resume-bar"><div class="resume-bar-fill" style="width:${progressPct}%"></div></div>` : ''}
    </div>
    <div class="card-body">
      ${video.avatar
        ? `<img class="card-avatar" src="${escapeHtml(video.avatar)}" alt="" loading="lazy" />`
        : `<div class="card-avatar-fallback">${escapeHtml(initial)}</div>`}
      <div class="card-text">
        <div class="card-title">${escapeHtml(video.title)}</div>
        <div class="card-meta">${escapeHtml(metaParts.join(' • '))}</div>
      </div>
      <button class="card-more-btn" aria-label="Opciones">⋮</button>
    </div>
  `;

  // Speed boost: warm stream cache as soon as finger touches card!
  card.addEventListener('touchstart', () => prefetchIds([video.id]), { passive: true, once: true });
  card.addEventListener('mouseenter', () => prefetchIds([video.id]), { once: true });

  card.addEventListener('click', (e) => {
    if (e.target.closest('.card-more-btn')) {
      e.stopPropagation();
      openVideoQuickMenu(video);
      return;
    }
    openVideo(video.id, video);
  });

  return card;
}

function renderVideoList(container, videos, emptyTitle, emptyMsg) {
  container.innerHTML = '';
  if (!videos?.length) {
    container.innerHTML = `
      <div class="empty-state">
        <div class="empty-emoji">✨</div>
        <h3>${escapeHtml(emptyTitle)}</h3>
        <p>${escapeHtml(emptyMsg)}</p>
      </div>
    `;
    return;
  }
  const frag = document.createDocumentFragment();
  for (const v of videos) frag.appendChild(createVideoCard(v));
  container.appendChild(frag);
}

// ==========================================================================
// HOME FEED & SEARCH WITH FULL YOUTUBE FILTERS
// ==========================================================================
async function loadCategoryFeed(category) {
  currentCategory = category;
  $('searchHeader').classList.add('hidden');
  document.querySelectorAll('#categoryStrip .cat-pill').forEach((b) => {
    b.classList.toggle('active', b.dataset.cat === category);
  });

  const grid = $('homeGrid');
  renderSkeletons(grid, 6);
  try {
    const data = await apiJson(`/api/feed?category=${encodeURIComponent(category)}`);
    renderVideoList(grid, data.videos, 'Sin vídeos ahora mismo', 'Prueba otra categoría o usa el buscador.');
  } catch (err) {
    grid.innerHTML = `<div class="empty-state"><div class="empty-emoji">⚠️</div><h3>Error al cargar</h3><p>${escapeHtml(err.message)}</p></div>`;
  }
}

async function performSearch(rawQuery) {
  const q = String(rawQuery || '').trim();
  if (!q) return;

  const directId = extractYouTubeId(q);
  if (directId) {
    closeSearchOverlay();
    openVideo(directId);
    return;
  }

  closeSearchOverlay();
  switchTab('home');
  $('searchHeader').classList.remove('hidden');
  $('searchHeaderTitle').textContent = `"${q}"`;

  const grid = $('homeGrid');
  renderSkeletons(grid, 6);

  const sort = $('searchSortSelect').value;
  const duration = $('searchDurationSelect').value;

  try {
    const url = `/api/search?q=${encodeURIComponent(q)}&type=${encodeURIComponent(currentSearchType)}&sort=${encodeURIComponent(sort)}&duration=${encodeURIComponent(duration)}`;
    const data = await apiJson(url);

    if (currentSearchType === 'channel') {
      grid.innerHTML = '';
      if (!data.channels?.length) return renderVideoList(grid, [], 'Sin canales', 'Prueba otro término.');
      for (const ch of data.channels) {
        const el = document.createElement('div');
        el.className = 'channel-card';
        const isSub = state.subscriptions.some((s) => s.id === ch.id);
        el.innerHTML = `
          <img src="${escapeHtml(ch.avatar || '/icon.svg')}" alt="" />
          <div class="channel-card-info">
            <div class="channel-card-name">${escapeHtml(ch.name)}</div>
            <div class="channel-card-sub">${escapeHtml(ch.subscribers || ch.description || '')}</div>
          </div>
          <button class="coral-btn small ${isSub ? 'subscribed' : ''}">${isSub ? 'Suscrito' : 'Suscribirse'}</button>
        `;
        el.onclick = (e) => {
          if (e.target.closest('.coral-btn')) {
            e.stopPropagation();
            handleSubscribeToggle({ id: ch.id, name: ch.name, avatar: ch.avatar }, e.target.closest('.coral-btn'));
            return;
          }
          openChannelSheet(ch.id);
        };
        grid.appendChild(el);
      }
    } else if (currentSearchType === 'playlist') {
      grid.innerHTML = '';
      if (!data.playlists?.length) return renderVideoList(grid, [], 'Sin listas', 'Prueba otro término.');
      for (const pl of data.playlists) {
        const el = document.createElement('div');
        el.className = 'playlist-card';
        el.innerHTML = `
          <div class="playlist-card-left">
            <div class="playlist-thumb-box">${pl.thumbnail ? `<img src="${escapeHtml(pl.thumbnail)}" alt="" />` : '♫'}</div>
            <div>
              <div style="font-weight:700;font-size:15px;">${escapeHtml(pl.name)}</div>
              <div style="font-size:12.5px;color:var(--text-secondary);">${escapeHtml([pl.author, pl.count].filter(Boolean).join(' • '))}</div>
            </div>
          </div>
          <span style="color:var(--text-secondary);font-size:18px;">›</span>
        `;
        el.onclick = () => openRemotePlaylist(pl.id, pl.name);
        grid.appendChild(el);
      }
    } else {
      renderVideoList(grid, data.videos, 'Sin resultados', `No hay vídeos para "${q}".`);
    }
  } catch (err) {
    showToast('Error al buscar: ' + err.message);
  }
}

let suggestTimer = null;
function handleSearchInput(val) {
  $('clearSearchBtn').classList.toggle('hidden', !val);
  clearTimeout(suggestTimer);
  const q = val.trim();
  if (!q || extractYouTubeId(q)) {
    $('suggestionsList').classList.add('hidden');
    return;
  }
  suggestTimer = setTimeout(async () => {
    try {
      const { suggestions } = await apiJson(`/api/suggest?q=${encodeURIComponent(q)}`);
      const list = $('suggestionsList');
      if (!suggestions?.length) return list.classList.add('hidden');
      list.innerHTML = suggestions.map((s) => `
        <button type="button" class="suggestion-item" data-q="${escapeHtml(s)}">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><circle cx="11" cy="11" r="7"/><line x1="21" y1="21" x2="16.65" y2="16.65"/></svg>
          <span>${escapeHtml(s)}</span>
        </button>
      `).join('');
      list.classList.remove('hidden');
      list.querySelectorAll('.suggestion-item').forEach((b) => {
        b.onclick = () => { $('searchInput').value = b.dataset.q; performSearch(b.dataset.q); };
      });
    } catch { /* ignore */ }
  }, 190);
}

function openSearchOverlay() {
  $('searchOverlay').classList.remove('hidden');
  setTimeout(() => $('searchInput').focus(), 40);
}
function closeSearchOverlay() {
  $('searchOverlay').classList.add('hidden');
  $('suggestionsList').classList.add('hidden');
  $('searchInput').blur();
}

// ==========================================================================
// FULL-SCREEN VERTICAL YOUTUBE SHORTS (WITH PREFETCH & ZERO ADS!)
// ==========================================================================
function pauseAllShorts() {
  document.querySelectorAll('.short-video').forEach((v) => v.pause());
}

async function loadShortsFeed(reset = false) {
  const feed = $('shortsFeed');
  if (reset) {
    pauseAllShorts();
    for (const h of shortsHlsMap.values()) h.destroy();
    shortsHlsMap.clear();
    shortsList = [];
    shortsPage = 0;
    feed.innerHTML = '<div class="short-slide"><div class="spinner"></div></div>';
  }

  try {
    const data = await apiJson(`/api/shorts?topic=${encodeURIComponent(shortsTopic)}&page=${shortsPage}`);
    shortsPage = data.nextPage || (shortsPage + 1);
    const incoming = (data.shorts || []).filter((s) => !shortsList.some((x) => x.id === s.id));
    if (reset) feed.innerHTML = '';
    if (!incoming.length && shortsList.length === 0) {
      feed.innerHTML = '<div class="short-slide"><div class="empty-state"><h3>Sin Shorts disponibles</h3></div></div>';
      return;
    }

    const startIdx = shortsList.length;
    shortsList.push(...incoming);

    incoming.forEach((short, offset) => {
      const idx = startIdx + offset;
      const slide = document.createElement('div');
      slide.className = 'short-slide';
      slide.dataset.shortId = short.id;
      slide.dataset.shortIdx = String(idx);

      const liked = state.favorites.some((f) => f.id === short.id);
      slide.innerHTML = `
        <video class="short-video" playsinline webkit-playsinline loop preload="metadata" poster="${escapeHtml(short.thumbnail)}"></video>
        <div class="short-play-indicator hidden">▶</div>
        <div class="short-gradient"></div>
        <div class="short-side-actions">
          <button class="short-action-btn ${liked ? 'liked' : ''}" data-act="like">
            <div class="short-action-circle">♥</div>
            <span>Me gusta</span>
          </button>
          <button class="short-action-btn" data-act="comments">
            <div class="short-action-circle">💬</div>
            <span>Coment.</span>
          </button>
          <button class="short-action-btn" data-act="save">
            <div class="short-action-circle">🔖</div>
            <span>Guardar</span>
          </button>
          <button class="short-action-btn" data-act="mute">
            <div class="short-action-circle">${shortsMuted ? '🔇' : '🔊'}</div>
            <span>Sonido</span>
          </button>
          <button class="short-action-btn" data-act="share">
            <div class="short-action-circle">↗</div>
            <span>Enviar</span>
          </button>
          <button class="short-action-btn" data-act="openFull">
            <div class="short-action-circle">⛶</div>
            <span>PiP</span>
          </button>
        </div>
        <div class="short-bottom-info">
          <div class="short-author-row">
            <img src="${escapeHtml(short.avatar || '/icon.svg')}" alt="" />
            <span class="short-author-name">${escapeHtml(short.author || 'YouTube Shorts')}</span>
          </div>
          <div class="short-title">${escapeHtml(short.title)}</div>
        </div>
      `;

      const vidEl = slide.querySelector('.short-video');
      const playInd = slide.querySelector('.short-play-indicator');
      vidEl.addEventListener('play', () => playInd?.classList.add('hidden'));
      vidEl.addEventListener('pause', () => playInd?.classList.remove('hidden'));
      vidEl.onclick = () => {
        if (vidEl.paused) {
          vidEl.muted = shortsMuted;
          vidEl.play().catch(() => { vidEl.muted = true; vidEl.play().catch(() => {}); });
        } else {
          vidEl.pause();
        }
      };

      slide.querySelector('.short-author-row').onclick = () => {
        if (short.channelId) openChannelSheet(short.channelId);
      };

      slide.querySelectorAll('.short-action-btn').forEach((btn) => {
        btn.onclick = async (e) => {
          e.stopPropagation();
          const act = btn.dataset.act;
          if (act === 'like') {
            const added = toggleListEntry('favorites', short, 'Me gusta guardado', 'Quitado de Me gusta');
            btn.classList.toggle('liked', added);
            if (state.googleCredentials) {
              apiJson('/api/interact', {
                method: 'POST',
                headers: { 'Content-Type': 'application/json' },
                body: JSON.stringify({ action: added ? 'like' : 'removeRating', videoId: short.id })
              }).catch(() => {});
            }
          } else if (act === 'comments') {
            openCommentsModal(short.id);
          } else if (act === 'save') {
            toggleListEntry('watchLater', short, 'Guardado en Ver más tarde', 'Quitado de Ver más tarde');
          } else if (act === 'mute') {
            shortsMuted = !shortsMuted;
            document.querySelectorAll('.short-video').forEach((v) => { v.muted = shortsMuted; });
            document.querySelectorAll('[data-act="mute"] .short-action-circle').forEach((c) => { c.textContent = shortsMuted ? '🔇' : '🔊'; });
          } else if (act === 'share') {
            shareVideoUrl(short.id, short.title);
          } else if (act === 'openFull') {
            vidEl.pause();
            openVideo(short.id, short);
          }
        };
      });

      feed.appendChild(slide);
    });

    setupShortsObserver();
  } catch (err) {
    showToast('Error cargando Shorts: ' + err.message);
  }
}

function attachShortStream(slide) {
  const id = slide.dataset.shortId;
  const videoEl = slide.querySelector('.short-video');
  if (!videoEl || videoEl.dataset.loaded === '1') return;
  videoEl.dataset.loaded = '1';
  videoEl.muted = shortsMuted;

  // Automatic fallback to clean vertical nocookie embed if cloud server IP is blocked
  videoEl.onerror = () => {
    if (slide.dataset.fallback === '1') return;
    slide.dataset.fallback = '1';
    videoEl.classList.add('hidden');
    slide.querySelector('.short-play-indicator')?.classList.add('hidden');
    const iframe = document.createElement('iframe');
    iframe.className = 'short-iframe';
    iframe.src = `https://www.youtube-nocookie.com/embed/${encodeURIComponent(id)}?autoplay=1&mute=${shortsMuted ? 1 : 0}&playsinline=1&loop=1&playlist=${encodeURIComponent(id)}&rel=0&modestbranding=1`;
    iframe.allow = 'accelerometer; autoplay; clipboard-write; encrypted-media; gyroscope; picture-in-picture';
    iframe.allowFullscreen = true;
    slide.prepend(iframe);
  };

  const sidParam = state.googleCredentials ? `&sid=${encodeURIComponent(state.sessionId)}` : '';
  videoEl.src = `/api/stream/${encodeURIComponent(id)}?mode=video${sidParam}`;
  videoEl.load();
}

function setupShortsObserver() {
  if (shortsObserver) shortsObserver.disconnect();
  const feed = $('shortsFeed');
  shortsObserver = new IntersectionObserver((entries) => {
    for (const entry of entries) {
      const slide = entry.target;
      const vid = slide.querySelector('.short-video');
      const idx = Number(slide.dataset.shortIdx || 0);
      if (entry.isIntersecting && entry.intersectionRatio >= 0.65) {
        attachShortStream(slide);
        if (currentTab === 'shorts') {
          vid.play().catch(() => {
            vid.muted = true;
            vid.play().catch(() => {});
          });
        }
        // Prefetch next 2 Shorts for zero-delay swipe!
        const nextIds = shortsList.slice(idx + 1, idx + 3).map((s) => s.id);
        prefetchIds(nextIds);
        const nextSlide = feed.querySelector(`.short-slide[data-short-idx="${idx + 1}"]`);
        if (nextSlide) attachShortStream(nextSlide);
        // Load more when reaching near the end
        if (idx >= shortsList.length - 3) loadShortsFeed(false);
      } else {
        vid.pause();
      }
    }
  }, { root: feed, threshold: [0.25, 0.7] });

  feed.querySelectorAll('.short-slide').forEach((s) => shortsObserver.observe(s));
}

// ==========================================================================
// SUBSCRIPTIONS & FULL CHANNEL PAGES
// ==========================================================================
async function handleSubscribeToggle(channel, btnEl = null) {
  if (!channel?.id) return;
  const localIdx = state.subscriptions.findIndex((s) => s.id === channel.id);
  const willSub = localIdx < 0;

  if (willSub) {
    state.subscriptions.unshift({ id: channel.id, name: channel.name || 'Canal', avatar: channel.avatar || '' });
  } else {
    state.subscriptions.splice(localIdx, 1);
  }
  saveState();

  if (btnEl) {
    btnEl.classList.toggle('subscribed', willSub);
    btnEl.textContent = willSub ? 'Suscrito' : 'Suscribirse';
  }

  if (state.googleCredentials) {
    try {
      await apiJson('/api/interact', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ action: willSub ? 'subscribe' : 'unsubscribe', channelId: channel.id })
      });
      showToast(willSub ? `Suscrito a ${channel.name} en tu cuenta Google` : `Cancelada suscripción a ${channel.name}`);
      return;
    } catch { /* fallback message below */ }
  }
  showToast(willSub ? `Suscrito a ${channel.name}` : `Cancelada suscripción a ${channel.name}`);
}

async function loadSubscriptionsView() {
  const bar = $('subsChannelsBar');
  const grid = $('subsFeedGrid');
  renderSkeletons(grid, 6);

  if (state.googleCredentials) {
    $('subsSubtitle').textContent = 'Sincronizado con tu cuenta de Google • Sin anuncios';
    bar.innerHTML = '';
    try {
      const data = await apiJson('/api/subscriptions');
      if (data.signedIn) {
        renderVideoList(grid, data.videos, 'Sin vídeos recientes', 'Tus canales suscritos aparecerán aquí.');
        return;
      }
    } catch { /* fallback to local below */ }
  }

  $('subsSubtitle').textContent = 'Suscripciones locales (conecta Google en "Tú" para sincronizar)';
  if (!state.subscriptions.length) {
    bar.innerHTML = '';
    return renderVideoList(grid, [], 'Aún no tienes suscripciones', 'Conecta tu cuenta de Google en la pestaña "Tú" o suscríbete a cualquier canal.');
  }

  bar.innerHTML = state.subscriptions.map((ch) => `
    <button class="sub-bubble" data-chid="${escapeHtml(ch.id)}">
      ${ch.avatar ? `<img src="${escapeHtml(ch.avatar)}" alt="" />` : `<div class="sub-bubble-fallback">${escapeHtml(ch.name.charAt(0).toUpperCase())}</div>`}
      <span>${escapeHtml(ch.name)}</span>
    </button>
  `).join('');
  bar.querySelectorAll('.sub-bubble').forEach((b) => { b.onclick = () => openChannelSheet(b.dataset.chid); });

  try {
    const data = await apiJson('/api/subscriptions/local-feed', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ channelIds: state.subscriptions.map((s) => s.id) })
    });
    renderVideoList(grid, data.videos, 'Sin novedades', 'Pulsa un canal arriba para explorar sus vídeos.');
  } catch (err) {
    showToast(err.message);
  }
}

async function openChannelSheet(channelId, tab = 'videos') {
  if (!channelId) return;
  const sheet = $('channelSheet');
  const body = $('channelSheetBody');
  sheet.classList.remove('hidden');
  $('channelSheetTitle').textContent = 'Cargando canal...';
  body.innerHTML = '<div class="video-grid">' + Array.from({ length: 4 }, () => '<div class="skeleton-card"><div class="skeleton-thumb"></div></div>').join('') + '</div>';

  try {
    const ch = await apiJson(`/api/channel/${encodeURIComponent(channelId)}?tab=${encodeURIComponent(tab)}`);
    $('channelSheetTitle').textContent = ch.name;
    const subBtn = $('channelSheetSubBtn');
    const isSub = state.subscriptions.some((s) => s.id === ch.id);
    subBtn.classList.toggle('subscribed', isSub);
    subBtn.textContent = isSub ? 'Suscrito' : 'Suscribirse';
    subBtn.onclick = () => handleSubscribeToggle({ id: ch.id, name: ch.name, avatar: ch.avatar }, subBtn);

    body.innerHTML = `
      <div class="channel-hero">
        <img src="${escapeHtml(ch.avatar || '/icon.svg')}" alt="" />
        <div>
          <div style="font-size:18px;font-weight:760;">${escapeHtml(ch.name)}</div>
          <div style="font-size:13px;color:var(--text-secondary);margin-top:3px;">${escapeHtml(ch.subscribers || '')}</div>
        </div>
      </div>
      <div class="channel-tabs-bar">
        <button class="filter-pill ${tab === 'videos' ? 'active' : ''}" data-chtab="videos">Vídeos</button>
        <button class="filter-pill ${tab === 'shorts' ? 'active' : ''}" data-chtab="shorts">Shorts</button>
        <button class="filter-pill ${tab === 'live' ? 'active' : ''}" data-chtab="live">Directos</button>
        <button class="filter-pill ${tab === 'playlists' ? 'active' : ''}" data-chtab="playlists">Listas</button>
      </div>
      <div class="video-grid" id="channelSheetVideos"></div>
    `;

    body.querySelectorAll('[data-chtab]').forEach((b) => {
      b.onclick = () => openChannelSheet(channelId, b.dataset.chtab);
    });

    const container = $('channelSheetVideos');
    if (tab === 'playlists') {
      if (!ch.playlists?.length) return renderVideoList(container, [], 'Sin listas', 'Este canal no tiene listas públicas.');
      for (const pl of ch.playlists) {
        const el = document.createElement('div');
        el.className = 'playlist-card';
        el.innerHTML = `
          <div class="playlist-card-left">
            <div class="playlist-thumb-box">${pl.thumbnail ? `<img src="${escapeHtml(pl.thumbnail)}" alt="" />` : '♫'}</div>
            <div><div style="font-weight:700;">${escapeHtml(pl.name)}</div><div style="font-size:12px;color:var(--text-secondary);">${escapeHtml(pl.count || '')}</div></div>
          </div>
          <span>›</span>
        `;
        el.onclick = () => openRemotePlaylist(pl.id, pl.name);
        container.appendChild(el);
      }
    } else {
      renderVideoList(container, ch.videos, 'Sin contenido en esta pestaña', 'Prueba con otra pestaña del canal.');
    }
  } catch (err) {
    body.innerHTML = `<div class="empty-state"><h3>Error</h3><p>${escapeHtml(err.message)}</p></div>`;
  }
}

async function openRemotePlaylist(playlistId, title = 'Lista') {
  const sheet = $('playlistSheet');
  sheet.classList.remove('hidden');
  $('playlistSheetTitle').textContent = title;
  const grid = $('playlistSheetVideos');
  renderSkeletons(grid, 4);

  try {
    const pl = await apiJson(`/api/playlist/${encodeURIComponent(playlistId)}`);
    $('playlistSheetTitle').textContent = pl.title || title;
    renderVideoList(grid, pl.videos, 'Lista vacía', 'No hay vídeos disponibles.');
    $('playAllPlaylistBtn').onclick = () => {
      if (!pl.videos?.length) return;
      state.queue = pl.videos.slice(1).map(toVideoSummary);
      saveState();
      applySettingsUI();
      sheet.classList.add('hidden');
      openVideo(pl.videos[0].id, pl.videos[0]);
      showToast(`Reproduciendo lista (${pl.videos.length} vídeos)`);
    };
  } catch (err) {
    grid.innerHTML = `<div class="empty-state"><h3>Error cargando lista</h3><p>${escapeHtml(err.message)}</p></div>`;
  }
}

// ==========================================================================
// LIBRARY, QUEUE & GOOGLE SYNCED ACCOUNT DATA
// ==========================================================================
function toVideoSummary(v) {
  return {
    id: v.id,
    title: v.title,
    author: v.author,
    channelId: v.channelId || '',
    avatar: v.avatar || '',
    duration: v.durationText || v.duration || '',
    views: v.viewsText || v.views || '',
    published: v.publishDate || v.published || '',
    thumbnail: v.thumbnail || `https://i.ytimg.com/vi/${v.id}/hqdefault.jpg`
  };
}

function toggleListEntry(listName, video, addedMsg, removedMsg) {
  const list = state[listName];
  const idx = list.findIndex((i) => i.id === video.id);
  if (idx >= 0) {
    list.splice(idx, 1);
    saveState();
    showToast(removedMsg);
    return false;
  }
  list.unshift(toVideoSummary(video));
  saveState();
  showToast(addedMsg);
  return true;
}

function recordHistory(video, progress = 0, duration = 0) {
  if (!video?.id) return;
  const idx = state.history.findIndex((h) => h.id === video.id);
  const existing = idx >= 0 ? state.history[idx] : null;
  if (idx >= 0) state.history.splice(idx, 1);
  state.history.unshift({
    ...toVideoSummary(video),
    watchedAt: Date.now(),
    progress: progress || existing?.progress || 0,
    duration: duration || video.duration || existing?.duration || 0
  });
  if (state.history.length > 120) state.history.length = 120;
  saveState();
}

async function loadGoogleLibrary() {
  if (!state.googleCredentials) {
    googleLibrary = null;
    return;
  }
  try {
    const data = await apiJson('/api/account/library');
    if (data.signedIn) googleLibrary = data;
  } catch { /* ignore */ }
  if (currentTab === 'you') renderLibraryView();
}

function renderLibraryView() {
  document.querySelectorAll('#libraryTabs .cat-pill').forEach((b) => {
    b.classList.toggle('active', b.dataset.lib === currentLibTab);
  });

  const isSettings = currentLibTab === 'settings';
  $('settingsPanel').classList.toggle('hidden', !isSettings);
  $('libraryContent').classList.toggle('hidden', isSettings);
  if (isSettings) return;

  const container = $('libraryContent');
  if (currentLibTab === 'history') {
    const items = googleLibrary?.history?.length ? googleLibrary.history : state.history;
    renderVideoList(container, items, 'Historial vacío', 'Los vídeos que veas aparecerán aquí con tu punto de reanudación.');
  } else if (currentLibTab === 'watchLater') {
    const items = googleLibrary?.watchLater?.length ? googleLibrary.watchLater : state.watchLater;
    renderVideoList(container, items, 'Ver más tarde vacío', 'Guarda vídeos para verlos luego sin anuncios.');
  } else if (currentLibTab === 'favorites') {
    const items = googleLibrary?.liked?.length ? googleLibrary.liked : state.favorites;
    renderVideoList(container, items, 'Sin vídeos que te gusten', 'Pulsa "Me gusta" en cualquier vídeo o Short.');
  } else if (currentLibTab === 'queue') {
    if (!state.queue.length) {
      return renderVideoList(container, [], 'Cola de reproducción vacía', 'Usa el botón "Cola" en cualquier vídeo para reproducir varios seguidos.');
    }
    container.innerHTML = `
      <div style="grid-column:1/-1;display:flex;justify-content:space-between;align-items:center;">
        <strong>Siguiente en cola (${state.queue.length})</strong>
        <button class="coral-text-btn small" id="clearQueueBtn">Vaciar cola</button>
      </div>
    `;
    $('clearQueueBtn').onclick = () => { state.queue = []; saveState(); applySettingsUI(); renderLibraryView(); };
    for (const v of state.queue) container.appendChild(createVideoCard(v));
  } else if (currentLibTab === 'playlists') {
    container.innerHTML = '';
    const remotePls = googleLibrary?.playlists || [];
    if (!remotePls.length && !state.playlists.length) {
      return renderVideoList(container, [], 'Sin listas todavía', 'Crea una lista nueva en Ajustes o conecta tu cuenta Google.');
    }
    for (const pl of remotePls) {
      const card = document.createElement('div');
      card.className = 'playlist-card';
      card.innerHTML = `
        <div class="playlist-card-left">
          <div class="playlist-thumb-box">${pl.thumbnail ? `<img src="${escapeHtml(pl.thumbnail)}" alt="" />` : '♫'}</div>
          <div>
            <div style="font-weight:700;font-size:15px;">${escapeHtml(pl.name)}</div>
            <div style="font-size:12px;color:var(--text-secondary);">Google • ${escapeHtml(pl.count || '')}</div>
          </div>
        </div>
        <span>›</span>
      `;
      card.onclick = () => openRemotePlaylist(pl.id, pl.name);
      container.appendChild(card);
    }
    for (const pl of state.playlists) {
      const card = document.createElement('div');
      card.className = 'playlist-card';
      card.innerHTML = `
        <div class="playlist-card-left">
          <div class="playlist-thumb-box">♫</div>
          <div>
            <div style="font-weight:700;font-size:15px;">${escapeHtml(pl.name)}</div>
            <div style="font-size:12px;color:var(--text-secondary);">Local • ${pl.videos.length} vídeos</div>
          </div>
        </div>
        <span>›</span>
      `;
      card.onclick = () => {
        const sheet = $('playlistSheet');
        sheet.classList.remove('hidden');
        $('playlistSheetTitle').textContent = pl.name;
        renderVideoList($('playlistSheetVideos'), pl.videos, 'Lista vacía', 'Añade vídeos desde el reproductor.');
        $('playAllPlaylistBtn').onclick = () => {
          if (!pl.videos.length) return;
          state.queue = pl.videos.slice(1);
          saveState();
          applySettingsUI();
          sheet.classList.add('hidden');
          openVideo(pl.videos[0].id, pl.videos[0]);
        };
      };
      container.appendChild(card);
    }
  }
}

// ==========================================================================
// LUMEN VIDEO PLAYER (HLS HD, PiP, SOLO AUDIO, CHAPTERS, COMMENTS, SPONSORBLOCK)
// ==========================================================================
function destroyHls() {
  if (hlsInstance) { hlsInstance.destroy(); hlsInstance = null; }
}

function destroyEmbedPlayer() {
  if (ytEmbedTicker) { clearInterval(ytEmbedTicker); ytEmbedTicker = null; }
  if (ytEmbedPlayer) {
    try { ytEmbedPlayer.destroy(); } catch { /* ignore */ }
    ytEmbedPlayer = null;
  }
  isEmbedFallback = false;
  const stage = $('embedFallbackStage');
  if (stage) {
    stage.classList.add('hidden');
    stage.innerHTML = '<div id="ytFallbackMount"></div>';
  }
}

function stopAllMedia() {
  destroyHls();
  destroyEmbedPlayer();
  const v = $('videoPlayer');
  const a = $('audioPlayer');
  v.pause(); v.removeAttribute('src'); v.innerHTML = ''; v.load();
  a.pause(); a.removeAttribute('src'); a.load();
}

async function openVideo(videoId, previewData = null) {
  pauseAllShorts();
  $('playerSheet').classList.remove('hidden');
  $('miniPlayer').classList.add('hidden');
  $('playerLoading').classList.remove('hidden');
  $('playerDetailsScroll').scrollTop = 0;

  if (previewData) {
    $('playerTitle').textContent = previewData.title || 'Cargando...';
    $('playerChannelName').textContent = previewData.author || '';
    $('playerChannelAvatar').src = previewData.avatar || '/icon.svg';
    $('audioCover').src = previewData.thumbnail || '';
    $('audioBgBlur').style.backgroundImage = previewData.thumbnail ? `url("${previewData.thumbnail}")` : '';
  }

  stopAllMedia();
  skippedSegmentIds = new Set();
  currentComments = null;

  try {
    const data = await apiJson(`/api/video/${encodeURIComponent(videoId)}`);
    currentVideo = data;

    $('playerTitle').textContent = data.title;
    const meta = [];
    if (data.viewsText) meta.push(`${data.viewsText} visualizaciones`);
    if (data.publishDate) meta.push(data.publishDate);
    if (data.sponsorSegments?.length) meta.push(`🛡 ${data.sponsorSegments.length} cortes SponsorBlock`);
    $('playerMetaLine').textContent = meta.join(' • ');

    $('playerChannelName').textContent = data.author || 'Canal';
    $('playerChannelSubs').textContent = data.subscribers || '';
    $('playerChannelAvatar').src = data.avatar || '/icon.svg';
    $('audioCover').src = data.thumbnail;
    $('audioBgBlur').style.backgroundImage = `url("${data.thumbnail}")`;

    $('likeBtnLabel').textContent = data.likesText || 'Me gusta';
    $('dislikeBtnLabel').textContent = data.dislikesText || '';

    $('playerDescription').textContent = data.description || 'Sin descripción.';
    $('playerDescription').classList.add('collapsed');
    $('toggleDescBtn').textContent = 'Mostrar más';

    renderChapters(data.chapters || [], data.duration || 0);
    renderRelatedVideos(data.related || []);
    syncPlayerButtons();

    // Mini player sync
    $('miniThumb').src = data.thumbnail;
    $('miniTitle').textContent = data.title;
    $('miniAuthor').textContent = data.author;

    // Resume point
    const hist = state.history.find((h) => h.id === data.id);
    const resumeAt = hist && hist.progress > 10 && hist.duration > 30 && hist.progress < hist.duration - 15
      ? hist.progress
      : 0;
    recordHistory(data, resumeAt, data.duration);

    // Load comments asynchronously (never blocks video start!)
    loadCommentsPreview(videoId);

    // Warm next video in background
    if (data.related?.[0]?.id) prefetchIds([data.related[0].id]);

    isAudioMode = Boolean(state.settings.audioDefault && data.playback.audioUrl);
    await attachMediaSource(resumeAt, true);
    updateMediaSession(data);
  } catch (err) {
    $('playerLoading').classList.add('hidden');
    showToast('Error al cargar el vídeo: ' + err.message);
  }
}

function renderChapters(chapters, totalDuration) {
  const bar = $('chapterProgressBar');
  const section = $('chaptersSection');
  const carousel = $('chaptersCarousel');
  const banner = $('currentChapterBanner');

  if (!chapters.length) {
    bar.classList.add('hidden');
    section.classList.add('hidden');
    banner.classList.add('hidden');
    return;
  }

  bar.classList.remove('hidden');
  section.classList.remove('hidden');
  banner.classList.remove('hidden');
  $('chaptersCount').textContent = `${chapters.length} secciones`;
  $('currentChapterLabel').textContent = `${chapters[0].timeText} • ${chapters[0].title}`;

  // Visual segmented bar proportional to chapter lengths
  const dur = Math.max(totalDuration, chapters[chapters.length - 1].endTime || 1);
  bar.innerHTML = chapters.map((ch, idx) => {
    const span = Math.max(2, (ch.endTime || dur) - ch.time);
    return `<div class="chapter-seg" data-idx="${idx}" style="flex:${span};" title="${escapeHtml(ch.title)}"><div class="chapter-seg-fill" id="chSegFill_${idx}"></div></div>`;
  }).join('');

  bar.querySelectorAll('.chapter-seg').forEach((seg) => {
    seg.onclick = () => jumpToChapter(chapters[Number(seg.dataset.idx)]);
  });

  // Visual chapter cards with official thumbnails!
  carousel.innerHTML = chapters.map((ch, idx) => `
    <button class="chapter-card ${idx === 0 ? 'active' : ''}" data-ch-idx="${idx}">
      <div class="chapter-card-thumb">
        <img src="${escapeHtml(ch.thumbnail || currentVideo?.thumbnail || '')}" alt="" loading="lazy" />
        <span class="chapter-card-time">${escapeHtml(ch.timeText)}</span>
      </div>
      <div class="chapter-card-title">${escapeHtml(ch.title)}</div>
    </button>
  `).join('');

  carousel.querySelectorAll('.chapter-card').forEach((card) => {
    card.onclick = () => jumpToChapter(chapters[Number(card.dataset.chIdx)]);
  });
}

function jumpToChapter(ch) {
  if (!ch) return;
  if (isEmbedFallback && ytEmbedPlayer && typeof ytEmbedPlayer.seekTo === 'function') {
    ytEmbedPlayer.seekTo(ch.time, true);
    if (typeof ytEmbedPlayer.playVideo === 'function') ytEmbedPlayer.playVideo();
  } else {
    const media = getActiveMediaEl();
    media.currentTime = ch.time;
    media.play().catch(() => {});
  }
  showToast(`⏩ ${ch.title} (${ch.timeText})`, null, null, 1800);
}

function updateActiveChapter(currentTime, duration) {
  const chapters = currentVideo?.chapters;
  if (!chapters?.length) return;
  const dur = Math.max(duration || 0, currentVideo.duration || 1);
  let activeIdx = 0;

  chapters.forEach((ch, idx) => {
    const end = ch.endTime || dur;
    const fill = $(`chSegFill_${idx}`);
    if (currentTime >= ch.time) activeIdx = idx;
    if (fill) {
      if (currentTime >= end) fill.style.width = '100%';
      else if (currentTime <= ch.time) fill.style.width = '0%';
      else fill.style.width = `${Math.min(100, ((currentTime - ch.time) / Math.max(1, end - ch.time)) * 100)}%`;
    }
  });

  const active = chapters[activeIdx];
  if (active) {
    $('currentChapterLabel').textContent = `${active.timeText} • ${active.title}`;
    document.querySelectorAll('.chapter-card').forEach((c, i) => c.classList.toggle('active', i === activeIdx));
  }
}

function renderRelatedVideos(related) {
  const relList = $('relatedList');
  relList.innerHTML = '';
  for (const rv of related) {
    const item = document.createElement('div');
    item.className = 'related-item';
    item.innerHTML = `
      <div class="related-thumb-wrap">
        <img src="${escapeHtml(rv.thumbnail)}" alt="" loading="lazy" />
        ${rv.duration ? `<span class="duration-badge">${escapeHtml(rv.duration)}</span>` : ''}
      </div>
      <div class="related-meta">
        <div class="related-title">${escapeHtml(rv.title)}</div>
        <div class="related-sub">${escapeHtml([rv.author, rv.views].filter(Boolean).join(' • '))}</div>
      </div>
    `;
    item.onclick = () => openVideo(rv.id, rv);
    relList.appendChild(item);
  }
}

async function loadCommentsPreview(videoId) {
  $('commentsCountLabel').textContent = 'Cargando...';
  $('commentsPreviewSnippet').textContent = 'Cargando comentarios...';
  try {
    const data = await apiJson(`/api/video/${encodeURIComponent(videoId)}/comments`);
    currentComments = data;
    $('commentsCountLabel').textContent = `${data.total || data.comments.length} ›`;
    if (data.comments?.[0]) {
      const c = data.comments[0];
      $('commentsPreviewSnippet').textContent = `${c.author}: ${c.text.slice(0, 110)}${c.text.length > 110 ? '…' : ''}`;
    } else {
      $('commentsPreviewSnippet').textContent = 'Aún no hay comentarios.';
    }
  } catch {
    $('commentsCountLabel').textContent = 'Ver ›';
    $('commentsPreviewSnippet').textContent = 'Toca para ver comentarios.';
  }
}

async function openCommentsModal(videoId) {
  openModal('Comentarios', (body) => {
    body.innerHTML = '<div style="display:flex;justify-content:center;padding:24px;"><div class="spinner"></div></div>';
  });

  const renderCommentsBody = async (sort = 'top') => {
    try {
      const data = (sort === 'top' && currentVideo?.id === videoId && currentComments)
        ? currentComments
        : await apiJson(`/api/video/${encodeURIComponent(videoId)}/comments?sort=${sort}`);

      openModal(`Comentarios (${data.total || data.comments.length})`, (body) => {
        const controls = document.createElement('div');
        controls.style.cssText = 'display:flex;gap:8px;margin-bottom:12px;';
        controls.innerHTML = `
          <button class="filter-pill ${sort === 'top' ? 'active' : ''}" id="sortTopBtn">Destacados</button>
          <button class="filter-pill ${sort === 'newest' ? 'active' : ''}" id="sortNewBtn">Más recientes</button>
        `;
        body.appendChild(controls);
        $('sortTopBtn').onclick = () => renderCommentsBody('top');
        $('sortNewBtn').onclick = () => renderCommentsBody('newest');

        if (state.googleCredentials) {
          const form = document.createElement('div');
          form.style.cssText = 'display:flex;gap:8px;margin-bottom:14px;';
          form.innerHTML = `
            <input id="newCommentInput" class="modal-input" style="margin-bottom:0;flex:1;" placeholder="Añade un comentario..." />
            <button class="coral-btn small" id="postCommentBtn">Enviar</button>
          `;
          body.appendChild(form);
          $('postCommentBtn').onclick = async () => {
            const text = $('newCommentInput').value.trim();
            if (!text) return;
            try {
              await apiJson('/api/interact', {
                method: 'POST',
                headers: { 'Content-Type': 'application/json' },
                body: JSON.stringify({ action: 'comment', videoId, text })
              });
              $('newCommentInput').value = '';
              showToast('Comentario publicado en YouTube');
            } catch (e) {
              showToast(e.message);
            }
          };
        }

        if (!data.comments?.length) {
          const p = document.createElement('p');
          p.style.color = 'var(--text-secondary)';
          p.textContent = 'No hay comentarios disponibles en este vídeo.';
          body.appendChild(p);
          return;
        }

        for (const c of data.comments) {
          const row = document.createElement('div');
          row.className = 'comment-item';
          row.innerHTML = `
            <img src="${escapeHtml(c.avatar || '/icon.svg')}" alt="" loading="lazy" />
            <div style="flex:1;min-width:0;">
              <div class="comment-author">${escapeHtml(c.author)}<span>${escapeHtml(c.published)}</span></div>
              <div class="comment-text">${escapeHtml(c.text)}</div>
              <div class="comment-stats">👍 ${escapeHtml(c.likes || '0')} ${c.replyCount ? `• 💬 ${escapeHtml(c.replyCount)} respuestas` : ''} ${c.isHearted ? '• ❤️' : ''}</div>
            </div>
          `;
          body.appendChild(row);
        }
      });
    } catch (err) {
      closeModal();
      showToast('No se pudieron cargar los comentarios');
    }
  };

  renderCommentsBody('top');
}

async function attachMediaSource(startTime = 0, autoPlay = true) {
  if (!currentVideo) return;
  const pb = currentVideo.playback;
  const videoEl = $('videoPlayer');
  const audioEl = $('audioPlayer');
  const audioStage = $('audioOnlyStage');

  destroyHls();
  destroyEmbedPlayer();
  videoEl.pause();
  audioEl.pause();

  if (isAudioMode && pb.audioUrl) {
    videoEl.classList.add('hidden');
    audioStage.classList.remove('hidden');
    $('playerStreamBadge').textContent = 'AUDIO M4A';
    $('toggleAudioModeBtn').classList.add('active');

    audioEl.src = pb.audioUrl;
    audioEl.playbackRate = playbackRate;
    audioEl.loop = isLooping;
    audioEl.load();
    audioEl.onloadedmetadata = () => {
      $('playerLoading').classList.add('hidden');
      if (startTime > 0 && Number.isFinite(audioEl.duration) && startTime < audioEl.duration) audioEl.currentTime = startTime;
      if (autoPlay) audioEl.play().catch(() => {});
    };
    audioEl.onerror = () => {
      isAudioMode = false;
      attachMediaSource(startTime, autoPlay);
    };
    return;
  }

  isAudioMode = false;
  audioStage.classList.add('hidden');
  videoEl.classList.remove('hidden');
  $('toggleAudioModeBtn').classList.remove('active');

  videoEl.innerHTML = '';
  for (const cap of pb.captions || []) {
    const track = document.createElement('track');
    track.kind = 'subtitles';
    track.label = cap.name;
    track.srclang = cap.lang;
    track.src = cap.url;
    videoEl.appendChild(track);
  }

  const preferHls = state.settings.quality !== 'progressive' && Boolean(pb.hlsUrl);
  const canNativeHls = videoEl.canPlayType('application/vnd.apple.mpegurl') !== '';

  const startEmbedFallback = () => {
    destroyHls();
    destroyEmbedPlayer();
    isEmbedFallback = true;
    videoEl.classList.add('hidden');
    audioStage.classList.add('hidden');
    const stage = $('embedFallbackStage');
    stage.classList.remove('hidden');
    stage.innerHTML = '<div id="ytFallbackMount"></div>';
    $('playerLoading').classList.add('hidden');
    $('playerStreamBadge').textContent = 'PLAYER CLOUD';

    if (pb.requiresGoogleAuth) {
      showToast('Conecta Google para activar HD nativo, PiP y Solo Audio', 'Conectar', openGoogleLoginModal, 5500);
    }

    if (window.YT && window.YT.Player) {
      ytEmbedPlayer = new window.YT.Player('ytFallbackMount', {
        videoId: currentVideo.id,
        host: 'https://www.youtube-nocookie.com',
        playerVars: {
          autoplay: autoPlay ? 1 : 0,
          playsinline: 1,
          rel: 0,
          modestbranding: 1,
          start: Math.floor(startTime || 0)
        },
        events: {
          onReady: (e) => {
            if (playbackRate !== 1) e.target.setPlaybackRate(playbackRate);
            ytEmbedTicker = setInterval(() => {
              if (!ytEmbedPlayer || typeof ytEmbedPlayer.getCurrentTime !== 'function') return;
              const t = ytEmbedPlayer.getCurrentTime() || 0;
              const d = ytEmbedPlayer.getDuration() || currentVideo?.duration || 0;
              updateActiveChapter(t, d);
              if (d > 0) $('miniProgressFill').style.width = `${Math.min(100, (t / d) * 100)}%`;
            }, 800);
          },
          onStateChange: (e) => {
            if (e.data === 0 && state.settings.autoplay && !isLooping) playNextInQueueOrRelated();
          }
        }
      });
    } else {
      stage.innerHTML = `<iframe src="https://www.youtube-nocookie.com/embed/${encodeURIComponent(currentVideo.id)}?autoplay=${autoPlay ? 1 : 0}&playsinline=1&rel=0&modestbranding=1&start=${Math.floor(startTime || 0)}" allow="accelerometer; autoplay; clipboard-write; encrypted-media; gyroscope; picture-in-picture" allowfullscreen></iframe>`;
    }
  };

  const startProgressive = () => {
    destroyHls();
    if (!pb.progressiveUrl) {
      startEmbedFallback();
      return;
    }
    $('playerStreamBadge').textContent = pb.progressiveQuality ? `MP4 ${pb.progressiveQuality}` : 'MP4';
    videoEl.src = pb.progressiveUrl;
    videoEl.playbackRate = playbackRate;
    videoEl.loop = isLooping;
    videoEl.load();
    videoEl.onloadedmetadata = () => {
      $('playerLoading').classList.add('hidden');
      if (startTime > 0 && Number.isFinite(videoEl.duration) && startTime < videoEl.duration) videoEl.currentTime = startTime;
      if (autoPlay) videoEl.play().catch(() => {});
    };
    videoEl.onerror = () => {
      videoEl.onerror = null;
      startEmbedFallback();
    };
  };

  if (preferHls && canNativeHls) {
    $('playerStreamBadge').textContent = 'HD HLS';
    videoEl.src = pb.hlsUrl;
    videoEl.playbackRate = playbackRate;
    videoEl.loop = isLooping;
    videoEl.load();
    videoEl.onloadedmetadata = () => {
      $('playerLoading').classList.add('hidden');
      if (startTime > 0 && Number.isFinite(videoEl.duration) && startTime < videoEl.duration) videoEl.currentTime = startTime;
      if (autoPlay) videoEl.play().catch(() => {});
    };
    videoEl.onerror = () => { videoEl.onerror = null; startProgressive(); };
  } else if (preferHls && window.Hls && window.Hls.isSupported()) {
    $('playerStreamBadge').textContent = 'HD HLS';
    hlsInstance = new window.Hls({ maxBufferLength: 25, startLevel: -1 });
    hlsInstance.loadSource(pb.hlsUrl);
    hlsInstance.attachMedia(videoEl);
    hlsInstance.on(window.Hls.Events.MANIFEST_PARSED, () => {
      $('playerLoading').classList.add('hidden');
      videoEl.playbackRate = playbackRate;
      videoEl.loop = isLooping;
      if (startTime > 0) videoEl.currentTime = startTime;
      if (autoPlay) videoEl.play().catch(() => {});
    });
    hlsInstance.on(window.Hls.Events.ERROR, (_e, d) => { if (d.fatal) startProgressive(); });
  } else {
    startProgressive();
  }
}

function syncPlayerButtons() {
  if (!currentVideo) return;
  const isSub = currentVideo.isSubscribed || state.subscriptions.some((s) => s.id === currentVideo.channelId);
  const subBtn = $('playerSubscribeBtn');
  subBtn.classList.toggle('subscribed', isSub);
  subBtn.textContent = isSub ? 'Suscrito' : 'Suscribirse';

  const liked = currentVideo.isLiked || state.favorites.some((f) => f.id === currentVideo.id);
  $('likeBtn').classList.toggle('active', liked);
  $('watchLaterBtn').classList.toggle('active', state.watchLater.some((w) => w.id === currentVideo.id));
  $('loopBtn').classList.toggle('active', isLooping);
  $('speedBtnLabel').textContent = `${playbackRate}x`;

  if (window.WebKitPlaybackTargetAvailabilityEvent || typeof $('videoPlayer').webkitShowPlaybackTargetPicker === 'function') {
    $('airplayBtn').classList.remove('hidden');
  }
}

function updateMediaSession(video) {
  if (!('mediaSession' in navigator) || !video) return;
  try {
    navigator.mediaSession.metadata = new MediaMetadata({
      title: video.title,
      artist: video.author || 'Lumen',
      album: 'Lumen • Sin anuncios',
      artwork: [{ src: video.thumbnail, sizes: '480x360', type: 'image/jpeg' }]
    });
    navigator.mediaSession.setActionHandler('play', () => getActiveMediaEl().play());
    navigator.mediaSession.setActionHandler('pause', () => getActiveMediaEl().pause());
    navigator.mediaSession.setActionHandler('seekbackward', (d) => {
      const m = getActiveMediaEl();
      m.currentTime = Math.max(0, m.currentTime - (d.seekOffset || 10));
    });
    navigator.mediaSession.setActionHandler('seekforward', (d) => {
      const m = getActiveMediaEl();
      m.currentTime = Math.min(m.duration || 0, m.currentTime + (d.seekOffset || 10));
    });
    navigator.mediaSession.setActionHandler('nexttrack', () => playNextInQueueOrRelated());
  } catch { /* ignore */ }
}

function playNextInQueueOrRelated() {
  if (state.queue.length > 0) {
    const next = state.queue.shift();
    saveState();
    applySettingsUI();
    openVideo(next.id, next);
    return;
  }
  const rel = currentVideo?.related?.[0];
  if (rel) openVideo(rel.id, rel);
}

// ---------- SponsorBlock, Chapters Live Highlight & Mini-Player ----------
const SB_LABELS = { sponsor: 'Patrocinador', intro: 'Intro', outro: 'Outro', selfpromo: 'Autopromoción', interaction: 'Recordatorio' };

function shouldSkipCategory(cat) {
  if (cat === 'sponsor') return state.settings.sbSponsor;
  if (cat === 'intro' || cat === 'outro') return state.settings.sbIntro;
  if (cat === 'selfpromo' || cat === 'interaction') return state.settings.sbSelfPromo;
  return false;
}

function bindMediaEvents(el) {
  el.addEventListener('timeupdate', () => {
    if (!currentVideo || el !== getActiveMediaEl()) return;
    const t = el.currentTime;
    const dur = el.duration || currentVideo.duration || 0;
    if (dur > 0) $('miniProgressFill').style.width = `${Math.min(100, (t / dur) * 100)}%`;

    updateActiveChapter(t, dur);

    const now = Date.now();
    if (now - lastProgressSave > 5000 && t > 3) {
      lastProgressSave = now;
      recordHistory(currentVideo, Math.floor(t), Math.floor(dur));
    }

    if (currentVideo.sponsorSegments?.length) {
      for (const seg of currentVideo.sponsorSegments) {
        if (!shouldSkipCategory(seg.category) || skippedSegmentIds.has(seg.uuid)) continue;
        if (t >= seg.start && t < seg.end - 0.5) {
          skippedSegmentIds.add(seg.uuid);
          const prev = t;
          const saved = Math.round(seg.end - t);
          el.currentTime = seg.end;
          showToast(`🛡 ${SB_LABELS[seg.category] || 'Corte'} saltado (+${saved}s)`, 'Deshacer', () => { el.currentTime = prev; }, 4000);
          break;
        }
      }
    }
  });

  el.addEventListener('play', updateMiniPlayIcon);
  el.addEventListener('pause', updateMiniPlayIcon);
  el.addEventListener('ended', () => {
    if (el !== getActiveMediaEl()) return;
    if (sleepAtVideoEnd) {
      clearSleepTimer();
      showToast('🌙 Temporizador: vídeo detenido');
      return;
    }
    if (state.settings.autoplay && !isLooping) playNextInQueueOrRelated();
  });
}

function updateMiniPlayIcon() {
  const m = getActiveMediaEl();
  $('miniPlayIcon').innerHTML = m.paused
    ? '<polygon points="6 4 20 12 6 20 6 4"/>'
    : '<rect x="6" y="4" width="4" height="16"/><rect x="14" y="4" width="4" height="16"/>';
}

// Double-tap ±10s gesture on media stage
let lastTapTime = 0;
let lastTapSide = '';
function bindDoubleTapSeek() {
  const stage = $('mediaStage');
  stage.addEventListener('touchend', (e) => {
    if (isAudioMode || e.target.closest('button')) return;
    const now = Date.now();
    const rect = stage.getBoundingClientRect();
    const x = (e.changedTouches?.[0]?.clientX ?? 0) - rect.left;
    const side = x < rect.width * 0.35 ? 'left' : x > rect.width * 0.65 ? 'right' : '';
    if (!side) return;
    if (now - lastTapTime < 300 && side === lastTapSide) {
      const m = getActiveMediaEl();
      const delta = side === 'left' ? -10 : 10;
      m.currentTime = Math.max(0, Math.min(m.duration || 0, m.currentTime + delta));
      const badge = side === 'left' ? $('seekFeedbackLeft') : $('seekFeedbackRight');
      badge.classList.remove('hidden');
      setTimeout(() => badge.classList.add('hidden'), 650);
      lastTapTime = 0;
    } else {
      lastTapTime = now;
      lastTapSide = side;
    }
  }, { passive: true });
}

// ---------- Sleep Timer, Modals & Share ----------
function clearSleepTimer() {
  if (sleepTimerId) clearInterval(sleepTimerId);
  sleepTimerId = null;
  sleepTimerEndAt = null;
  sleepAtVideoEnd = false;
  $('sleepTimerBadge').classList.add('hidden');
  $('sleepTimerBtn').classList.remove('active');
}

function setSleepTimer(minutes) {
  clearSleepTimer();
  if (minutes === 0) return showToast('Temporizador desactivado');
  if (minutes === 'end') {
    sleepAtVideoEnd = true;
    $('sleepTimerBadge').textContent = '🌙 Fin';
    $('sleepTimerBadge').classList.remove('hidden');
    $('sleepTimerBtn').classList.add('active');
    return showToast('Se pausará al terminar este vídeo');
  }
  sleepTimerEndAt = Date.now() + minutes * 60 * 1000;
  $('sleepTimerBadge').classList.remove('hidden');
  $('sleepTimerBtn').classList.add('active');
  const tick = () => {
    const rem = Math.max(0, Math.ceil((sleepTimerEndAt - Date.now()) / 1000));
    $('sleepTimerBadge').textContent = `🌙 ${Math.floor(rem / 60)}:${String(rem % 60).padStart(2, '0')}`;
    if (rem <= 0) {
      getActiveMediaEl().pause();
      clearSleepTimer();
      showToast('🌙 Temporizador finalizado');
    }
  };
  tick();
  sleepTimerId = setInterval(tick, 1000);
  showToast(`Temporizador: ${minutes} min`);
}

function openModal(title, renderFn) {
  $('modalTitle').textContent = title;
  const body = $('modalBody');
  body.innerHTML = '';
  renderFn(body);
  $('modalBackdrop').classList.remove('hidden');
}

function closeModal() {
  clearInterval(authPollInterval);
  $('modalBackdrop').classList.add('hidden');
}

async function shareVideoUrl(id, title) {
  const url = `https://youtu.be/${id}`;
  if (navigator.share) {
    try { await navigator.share({ title, url }); return; } catch { /* cancelled */ }
  }
  try { await navigator.clipboard.writeText(url); showToast('Enlace copiado'); }
  catch { showToast(url); }
}

function openVideoQuickMenu(video) {
  openModal(video.title, (body) => {
    const actions = [
      { label: '▶ Reproducir sin anuncios', fn: () => openVideo(video.id, video) },
      { label: '⏭ Añadir a la cola', fn: () => { state.queue.push(toVideoSummary(video)); saveState(); applySettingsUI(); showToast('Añadido a la cola'); } },
      { label: '🔖 Guardar en Ver más tarde', fn: () => toggleListEntry('watchLater', video, 'Guardado en Ver más tarde', 'Quitado de Ver más tarde') },
      { label: '➕ Añadir a lista...', fn: () => openAddToPlaylistModal(video) },
      ...(video.channelId ? [{ label: `👤 Ir al canal (${video.author})`, fn: () => openChannelSheet(video.channelId) }] : []),
      { label: '↗ Compartir', fn: () => shareVideoUrl(video.id, video.title) }
    ];
    for (const a of actions) {
      const btn = document.createElement('button');
      btn.className = 'modal-option';
      btn.textContent = a.label;
      btn.onclick = () => { closeModal(); a.fn(); };
      body.appendChild(btn);
    }
  });
}

function openAddToPlaylistModal(video) {
  openModal('Guardar en lista', (body) => {
    const remotePls = googleLibrary?.playlists || [];
    for (const pl of remotePls) {
      const btn = document.createElement('button');
      btn.className = 'modal-option';
      btn.innerHTML = `<span>${escapeHtml(pl.name)}</span><span style="font-size:12px;color:var(--coral-1);">Google</span>`;
      btn.onclick = async () => {
        try {
          await apiJson('/api/interact', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ action: 'addToPlaylist', playlistId: pl.id, videoId: video.id })
          });
          showToast(`Añadido a "${pl.name}" en Google`);
        } catch (e) { showToast(e.message); }
        closeModal();
      };
      body.appendChild(btn);
    }

    for (const pl of state.playlists) {
      const exists = pl.videos.some((v) => v.id === video.id);
      const btn = document.createElement('button');
      btn.className = `modal-option ${exists ? 'active' : ''}`;
      btn.innerHTML = `<span>${escapeHtml(pl.name)}</span><span>${exists ? '✓ Guardado' : '+ Añadir'}</span>`;
      btn.onclick = () => {
        if (exists) pl.videos = pl.videos.filter((v) => v.id !== video.id);
        else pl.videos.unshift(toVideoSummary(video));
        saveState();
        showToast(exists ? `Quitado de "${pl.name}"` : `Guardado en "${pl.name}"`);
        closeModal();
      };
      body.appendChild(btn);
    }

    const createBtn = document.createElement('button');
    createBtn.className = 'coral-btn';
    createBtn.style.cssText = 'width:100%;margin-top:8px;';
    createBtn.textContent = '+ Crear nueva lista local';
    createBtn.onclick = () => openCreatePlaylistModal(video);
    body.appendChild(createBtn);
  });
}

function openCreatePlaylistModal(initialVideo = null) {
  openModal('Nueva lista', (body) => {
    const input = document.createElement('input');
    input.className = 'modal-input';
    input.placeholder = 'Ej. Música, Entrenamiento, Podcasts...';
    const btn = document.createElement('button');
    btn.className = 'coral-btn';
    btn.style.width = '100%';
    btn.textContent = 'Crear lista';
    btn.onclick = () => {
      const name = input.value.trim();
      if (!name) return;
      state.playlists.unshift({ id: 'pl_' + Date.now(), name, videos: initialVideo ? [toVideoSummary(initialVideo)] : [] });
      saveState();
      closeModal();
      showToast(`Lista "${name}" creada`);
      if (currentTab === 'you') renderLibraryView();
    };
    body.appendChild(input);
    body.appendChild(btn);
    setTimeout(() => input.focus(), 50);
  });
}

// ==========================================================================
// NAVIGATION & EVENTS
// ==========================================================================
function switchTab(tab) {
  currentTab = tab;
  document.querySelectorAll('.tab-view').forEach((v) => v.classList.remove('active'));
  $(`view-${tab}`).classList.add('active');
  document.querySelectorAll('.tab-btn').forEach((b) => b.classList.toggle('active', b.dataset.tab === tab));

  const isShorts = tab === 'shorts';
  $('topbar').classList.toggle('shorts-hidden', isShorts);
  $('mainContent').classList.toggle('shorts-mode', isShorts);

  if (isShorts) {
    if (!shortsList.length) loadShortsFeed(true);
    else {
      // Resume visible short
      const feed = $('shortsFeed');
      const idx = Math.round(feed.scrollTop / window.innerHeight);
      const slide = feed.querySelector(`.short-slide[data-short-idx="${idx}"]`);
      if (slide) slide.querySelector('.short-video')?.play().catch(() => {});
    }
  } else {
    pauseAllShorts();
  }

  if (tab === 'subscriptions') loadSubscriptionsView();
  if (tab === 'you') {
    syncAccountUI();
    renderLibraryView();
    if (state.googleCredentials && !googleLibrary) loadGoogleLibrary();
  }
}

function bindAllEvents() {
  bindMediaEvents($('videoPlayer'));
  bindMediaEvents($('audioPlayer'));
  bindDoubleTapSeek();

  $('brandBtn').onclick = () => { switchTab('home'); loadCategoryFeed('forYou'); window.scrollTo({ top: 0, behavior: 'smooth' }); };
  $('headerAccountBtn').onclick = () => {
    if (state.googleCredentials) switchTab('you');
    else openGoogleLoginModal();
  };

  $('bannerConnectBtn').onclick = openGoogleLoginModal;
  $('connectGoogleBtn').onclick = openGoogleLoginModal;
  $('syncGoogleBtn').onclick = async () => {
    showToast('Sincronizando con tu cuenta Google...');
    await loadGoogleLibrary();
    showToast('✨ Biblioteca sincronizada');
  };
  $('logoutGoogleBtn').onclick = logoutGoogle;
  $('dismissBannerBtn').onclick = () => { state.bannerDismissed = true; saveState(); syncAccountUI(); };

  // Search
  $('openSearchBtn').onclick = openSearchOverlay;
  $('cancelSearchBtn').onclick = closeSearchOverlay;
  $('clearSearchBtn').onclick = () => { $('searchInput').value = ''; handleSearchInput(''); $('searchInput').focus(); };
  $('searchInput').addEventListener('input', (e) => handleSearchInput(e.target.value));
  $('searchForm').addEventListener('submit', (e) => { e.preventDefault(); performSearch($('searchInput').value); });

  document.querySelectorAll('[data-search-type]').forEach((b) => {
    b.onclick = () => {
      currentSearchType = b.dataset.searchType;
      document.querySelectorAll('[data-search-type]').forEach((x) => x.classList.toggle('active', x === b));
      if ($('searchInput').value.trim()) performSearch($('searchInput').value);
    };
  });
  $('searchSortSelect').onchange = () => { if ($('searchInput').value.trim()) performSearch($('searchInput').value); };
  $('searchDurationSelect').onchange = () => { if ($('searchInput').value.trim()) performSearch($('searchInput').value); };

  // Paste URL
  $('pasteUrlBtn').onclick = async () => {
    try {
      const clip = await navigator.clipboard.readText();
      const id = extractYouTubeId(clip);
      if (id) { showToast('Enlace de YouTube detectado'); return openVideo(id); }
    } catch { /* open modal */ }
    openModal('Abrir enlace de YouTube', (body) => {
      const input = document.createElement('input');
      input.className = 'modal-input';
      input.placeholder = 'Pega un enlace de youtube.com, youtu.be o Shorts...';
      const btn = document.createElement('button');
      btn.className = 'coral-btn';
      btn.style.width = '100%';
      btn.textContent = 'Reproducir sin anuncios';
      btn.onclick = () => {
        const id = extractYouTubeId(input.value);
        if (!id) return showToast('Enlace no válido');
        closeModal();
        openVideo(id);
      };
      body.appendChild(input);
      body.appendChild(btn);
      setTimeout(() => input.focus(), 50);
    });
  };

  // Categories & Shorts Topics
  document.querySelectorAll('#categoryStrip .cat-pill').forEach((b) => { b.onclick = () => loadCategoryFeed(b.dataset.cat); });
  $('clearResultsBtn').onclick = () => loadCategoryFeed(currentCategory);
  document.querySelectorAll('.shorts-topic-pill').forEach((b) => {
    b.onclick = () => {
      shortsTopic = b.dataset.shortsTopic;
      document.querySelectorAll('.shorts-topic-pill').forEach((x) => x.classList.toggle('active', x === b));
      loadShortsFeed(true);
    };
  });

  // Tabs & Library
  document.querySelectorAll('.tab-btn').forEach((b) => { b.onclick = () => switchTab(b.dataset.tab); });
  $('refreshSubsBtn').onclick = loadSubscriptionsView;
  document.querySelectorAll('#libraryTabs .cat-pill').forEach((b) => {
    b.onclick = () => { currentLibTab = b.dataset.lib; renderLibraryView(); };
  });

  // Sheets
  $('closeChannelSheet').onclick = () => $('channelSheet').classList.add('hidden');
  $('closePlaylistSheet').onclick = () => $('playlistSheet').classList.add('hidden');
  $('openChannelFromPlayer').onclick = () => {
    if (currentVideo?.channelId) {
      $('playerSheet').classList.add('hidden');
      $('miniPlayer').classList.remove('hidden');
      openChannelSheet(currentVideo.channelId);
    }
  };

  // Player actions
  $('minimizePlayerBtn').onclick = () => { $('playerSheet').classList.add('hidden'); if (currentVideo) $('miniPlayer').classList.remove('hidden'); };
  $('closePlayerBtn').onclick = () => { stopAllMedia(); clearSleepTimer(); currentVideo = null; $('playerSheet').classList.add('hidden'); $('miniPlayer').classList.add('hidden'); };
  $('expandMiniPlayer').onclick = () => { $('miniPlayer').classList.add('hidden'); $('playerSheet').classList.remove('hidden'); };
  $('miniPlayPauseBtn').onclick = () => { const m = getActiveMediaEl(); if (m.paused) m.play().catch(() => {}); else m.pause(); };
  $('miniCloseBtn').onclick = () => $('closePlayerBtn').click();

  // Chapters modal shortcut
  $('currentChapterBanner').onclick = () => {
    if (!currentVideo?.chapters?.length) return;
    openModal(`Secciones (${currentVideo.chapters.length})`, (body) => {
      for (const ch of currentVideo.chapters) {
        const btn = document.createElement('button');
        btn.className = 'modal-option';
        btn.innerHTML = `<span style="flex:1;padding-right:10px;">${escapeHtml(ch.title)}</span><strong style="color:var(--coral-1);font-variant-numeric:tabular-nums;">${escapeHtml(ch.timeText)}</strong>`;
        btn.onclick = () => { closeModal(); jumpToChapter(ch); };
        body.appendChild(btn);
      }
    });
  };

  // Comments drawer
  $('openCommentsBtn').onclick = () => { if (currentVideo) openCommentsModal(currentVideo.id); };

  // PiP (Native iOS WebKit + Standard)
  $('pipBtn').onclick = async () => {
    const v = $('videoPlayer');
    if (isAudioMode) return showToast('Desactiva Solo Audio para usar ventana PiP');
    try {
      if (document.pictureInPictureElement) await document.exitPictureInPicture();
      else if (typeof v.webkitSetPresentationMode === 'function') {
        v.webkitSetPresentationMode(v.webkitPresentationMode === 'picture-in-picture' ? 'inline' : 'picture-in-picture');
      } else if (typeof v.requestPictureInPicture === 'function') {
        await v.requestPictureInPicture();
      } else {
        showToast('Abre pantalla completa en iPhone para activar PiP');
      }
    } catch {
      showToast('Pulsa Play primero para activar Picture-in-Picture');
    }
  };

  // Solo Audio (Background / Lock Screen)
  $('toggleAudioModeBtn').onclick = async () => {
    if (!currentVideo) return;
    if (!currentVideo.playback.audioUrl) return showToast('Audio independiente no disponible');
    const prev = getActiveMediaEl();
    const pos = prev.currentTime || 0;
    const playing = !prev.paused;
    isAudioMode = !isAudioMode;
    $('playerLoading').classList.remove('hidden');
    await attachMediaSource(pos, playing);
    showToast(isAudioMode ? '🎧 Modo Solo Audio: puedes bloquear el iPhone o salir de la app' : '🎬 Modo Vídeo');
  };

  // Speed
  $('speedBtn').onclick = () => {
    const speeds = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2];
    openModal('Velocidad de reproducción', (body) => {
      for (const s of speeds) {
        const btn = document.createElement('button');
        btn.className = `modal-option ${playbackRate === s ? 'active' : ''}`;
        btn.innerHTML = `<span>${s === 1 ? '1x (Normal)' : `${s}x`}</span>${playbackRate === s ? '<span>✓</span>' : ''}`;
        btn.onclick = () => {
          playbackRate = s;
          $('videoPlayer').playbackRate = s;
          $('audioPlayer').playbackRate = s;
          $('speedBtnLabel').textContent = `${s}x`;
          closeModal();
        };
        body.appendChild(btn);
      }
    });
  };

  // Sleep timer
  $('sleepTimerBtn').onclick = () => {
    const opts = [
      { label: 'Desactivar temporizador', val: 0 },
      { label: 'Al terminar este vídeo', val: 'end' },
      { label: '15 minutos', val: 15 },
      { label: '30 minutos', val: 30 },
      { label: '45 minutos', val: 45 },
      { label: '60 minutos', val: 60 }
    ];
    openModal('Temporizador de apagado', (body) => {
      for (const o of opts) {
        const btn = document.createElement('button');
        btn.className = 'modal-option';
        btn.textContent = o.label;
        btn.onclick = () => { setSleepTimer(o.val); closeModal(); };
        body.appendChild(btn);
      }
    });
  };

  $('loopBtn').onclick = () => {
    isLooping = !isLooping;
    $('videoPlayer').loop = isLooping;
    $('audioPlayer').loop = isLooping;
    $('loopBtn').classList.toggle('active', isLooping);
    showToast(isLooping ? '🔁 Bucle activado' : 'Bucle desactivado');
  };

  $('airplayBtn').onclick = () => {
    const v = $('videoPlayer');
    if (typeof v.webkitShowPlaybackTargetPicker === 'function') v.webkitShowPlaybackTargetPicker();
  };

  // Like / Dislike / Watch Later / Playlist / Queue / Subscribe / Share
  $('likeBtn').onclick = async () => {
    if (!currentVideo) return;
    const added = toggleListEntry('favorites', currentVideo, 'Añadido a Me gusta', 'Quitado de Me gusta');
    currentVideo.isLiked = added;
    syncPlayerButtons();
    if (state.googleCredentials) {
      apiJson('/api/interact', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ action: added ? 'like' : 'removeRating', videoId: currentVideo.id })
      }).catch(() => {});
    }
  };

  $('dislikeBtn').onclick = async () => {
    if (!currentVideo) return;
    $('dislikeBtn').classList.toggle('active');
    if (state.googleCredentials) {
      apiJson('/api/interact', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ action: 'dislike', videoId: currentVideo.id })
      }).catch(() => {});
    }
    showToast('Voto negativo registrado');
  };

  $('watchLaterBtn').onclick = async () => {
    if (!currentVideo) return;
    const added = toggleListEntry('watchLater', currentVideo, 'Guardado en Ver más tarde', 'Quitado de Ver más tarde');
    syncPlayerButtons();
    if (added && state.googleCredentials) {
      apiJson('/api/interact', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ action: 'addToWatchLater', videoId: currentVideo.id })
      }).catch(() => {});
    }
  };

  $('addToPlaylistBtn').onclick = () => { if (currentVideo) openAddToPlaylistModal(currentVideo); };
  $('addToQueueBtn').onclick = () => {
    if (!currentVideo) return;
    state.queue.push(toVideoSummary(currentVideo));
    saveState();
    applySettingsUI();
    showToast('Añadido a la cola');
  };
  $('playerSubscribeBtn').onclick = () => {
    if (!currentVideo?.channelId) return;
    handleSubscribeToggle({ id: currentVideo.channelId, name: currentVideo.author, avatar: currentVideo.avatar }, $('playerSubscribeBtn'));
  };
  $('shareBtn').onclick = () => { if (currentVideo) shareVideoUrl(currentVideo.id, currentVideo.title); };
  $('toggleDescBtn').onclick = () => {
    const c = $('playerDescription').classList.toggle('collapsed');
    $('toggleDescBtn').textContent = c ? 'Mostrar más' : 'Mostrar menos';
  };

  // Settings
  $('playerAutoplayToggle').onchange = (e) => { state.settings.autoplay = e.target.checked; $('settingAutoplay').checked = e.target.checked; saveState(); };
  $('settingDarkMode').onchange = (e) => { state.settings.darkMode = e.target.checked; saveState(); applySettingsUI(); };
  $('settingAutoplay').onchange = (e) => { state.settings.autoplay = e.target.checked; $('playerAutoplayToggle').checked = e.target.checked; saveState(); };
  $('settingAudioDefault').onchange = (e) => { state.settings.audioDefault = e.target.checked; saveState(); };
  $('settingQuality').onchange = (e) => { state.settings.quality = e.target.value; saveState(); };
  $('settingSbSponsor').onchange = (e) => { state.settings.sbSponsor = e.target.checked; saveState(); };
  $('settingSbIntro').onchange = (e) => { state.settings.sbIntro = e.target.checked; saveState(); };
  $('settingSbSelfPromo').onchange = (e) => { state.settings.sbSelfPromo = e.target.checked; saveState(); };

  $('newPlaylistBtn').onclick = () => openCreatePlaylistModal();
  $('exportDataBtn').onclick = () => {
    const safeExport = { ...state, googleCredentials: null };
    const blob = new Blob([JSON.stringify(safeExport, null, 2)], { type: 'application/json' });
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url;
    a.download = `lumen-backup-${new Date().toISOString().slice(0, 10)}.json`;
    a.click();
    URL.revokeObjectURL(url);
    showToast('Copia exportada');
  };
  $('importDataBtn').onclick = () => $('importFileInput').click();
  $('importFileInput').onchange = async (e) => {
    const f = e.target.files?.[0];
    if (!f) return;
    try {
      const parsed = JSON.parse(await f.text());
      state = { ...state, ...parsed, sessionId: state.sessionId, googleCredentials: state.googleCredentials };
      saveState();
      applySettingsUI();
      showToast('Copia restaurada');
    } catch { showToast('Archivo inválido'); }
    e.target.value = '';
  };
  $('clearHistoryBtn').onclick = () => { state.history = []; saveState(); showToast('Historial local borrado'); };

  const braveBtn = $('openInBraveBtn');
  if (braveBtn) {
    braveBtn.href = `brave://open-url?url=${encodeURIComponent(location.origin + location.pathname)}`;
  }

  $('modalCloseBtn').onclick = closeModal;
  $('modalBackdrop').addEventListener('click', (e) => { if (e.target === $('modalBackdrop')) closeModal(); });
}

// ==========================================================================
// BOOT
// ==========================================================================
window.addEventListener('DOMContentLoaded', async () => {
  applySettingsUI();
  bindAllEvents();
  await ensureSessionRestored();
  loadCategoryFeed('forYou');

  const params = new URLSearchParams(location.search);
  const vParam = params.get('v');
  if (vParam) {
    const id = extractYouTubeId(vParam);
    if (id) openVideo(id);
  }

  if ('serviceWorker' in navigator) {
    navigator.serviceWorker.register('/sw.js').catch(() => {});
  }
});
