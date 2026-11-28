import express from 'express';
import cors from 'cors';
import compression from 'compression';
import crypto from 'crypto';
import fs from 'fs';
import os from 'os';
import path from 'path';
import { fileURLToPath } from 'url';
import { Readable } from 'stream';
import { Innertube, Log } from 'youtubei.js';

Log.setLevel(Log.Level.NONE);

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

const PORT = Number(process.env.PORT || 3456);
const HOST = process.env.HOST || '0.0.0.0';
const DATA_DIR = path.join(__dirname, '.data');
const SESSIONS_FILE = path.join(DATA_DIR, 'sessions.json');

const app = express();
app.set('trust proxy', 1);
app.use(cors());
app.use(compression({
  filter: (req, res) => {
    if (req.path.startsWith('/api/stream/') || req.path.startsWith('/api/hls-proxy')) return false;
    return compression.filter(req, res);
  }
}));
app.use(express.json({ limit: '2mb' }));
app.use(express.static(path.join(__dirname, 'public'), {
  maxAge: '1h',
  setHeaders(res, filePath) {
    if (filePath.endsWith('sw.js') || filePath.endsWith('index.html')) {
      res.setHeader('Cache-Control', 'no-cache');
    }
  }
}));

// ============================================================================
// Persistent Session Store + Anonymous & Per-User Authenticated InnerTube Pool
// ============================================================================
let anonYT = null;
let anonYTInit = null;

async function getAnonYT() {
  if (anonYT) return anonYT;
  if (!anonYTInit) {
    anonYTInit = Innertube.create({
      lang: 'es',
      location: 'ES',
      retrieve_player: true
    }).then((yt) => {
      anonYT = yt;
      return yt;
    }).catch((err) => {
      anonYTInit = null;
      throw err;
    });
  }
  return anonYTInit;
}

// Per-user authenticated sessions: sessionId -> { yt, credentials, account, updatedAt }
const USER_SESSIONS = new Map();
// Active OAuth device flows: flowId -> { status, verificationUrl, userCode, expiresIn, sessionId, credentials, account, error, createdAt }
const AUTH_FLOWS = new Map();

function loadDiskSessions() {
  try {
    if (!fs.existsSync(SESSIONS_FILE)) return {};
    return JSON.parse(fs.readFileSync(SESSIONS_FILE, 'utf8'));
  } catch {
    return {};
  }
}

function saveDiskSession(sessionId, credentials, account) {
  try {
    fs.mkdirSync(DATA_DIR, { recursive: true });
    const all = loadDiskSessions();
    all[sessionId] = { credentials, account, updatedAt: Date.now() };
    fs.writeFileSync(SESSIONS_FILE, JSON.stringify(all, null, 2));
  } catch {
    // Cloud ephemeral filesystems may be read-only; client also keeps credentials backup
  }
}

function deleteDiskSession(sessionId) {
  try {
    if (!fs.existsSync(SESSIONS_FILE)) return;
    const all = loadDiskSessions();
    delete all[sessionId];
    fs.writeFileSync(SESSIONS_FILE, JSON.stringify(all, null, 2));
  } catch {
    // ignore
  }
}

async function fetchAccountProfile(yt) {
  // 1. Try TV account_menu (matches TV OAuth2 token!)
  try {
    const r = await yt.actions.execute('/account/account_menu', { client: 'TV', parse: false });
    const raw = JSON.stringify(r.data || {});
    const nameMatch = raw.match(/"accountName":\{"(?:simpleText|runs":\[\{"text"):"([^"]+)"/);
    const handleMatch = raw.match(/"channelHandle":\{"(?:simpleText|runs":\[\{"text"):"([^"]+)"/);
    const avatarMatch = raw.match(/"accountPhoto":\{"thumbnails":\[\{"url":"([^"]+)"/);
    if (nameMatch?.[1]) {
      return {
        name: nameMatch[1],
        handle: handleMatch?.[1] || '',
        avatar: avatarMatch?.[1] || ''
      };
    }
  } catch { /* fallback below */ }

  // 2. Fallback to standard account.getInfo()
  try {
    const info = await yt.account.getInfo();
    const contents = info?.contents?.contents || [];
    const header = contents[0];
    const name = textOf(header?.account_name) || textOf(info?.account_name) || 'Mi cuenta Google';
    const handle = textOf(header?.channel_handle) || textOf(header?.email) || '';
    const avatar = pickThumb(header?.account_photo) || '';
    return { name, handle, avatar };
  } catch {
    return { name: 'Cuenta Google conectada', handle: '', avatar: '' };
  }
}

async function createAuthSession(sessionId, credentials) {
  const yt = await Innertube.create({ lang: 'es', location: 'ES', retrieve_player: true });
  await yt.session.signIn(credentials);
  yt.session.on('update-credentials', ({ credentials: updated }) => {
    const entry = USER_SESSIONS.get(sessionId);
    if (entry) {
      entry.credentials = updated;
      saveDiskSession(sessionId, updated, entry.account);
    }
  });
  const account = await fetchAccountProfile(yt);
  const entry = { yt, credentials, account, updatedAt: Date.now() };
  USER_SESSIONS.set(sessionId, entry);
  saveDiskSession(sessionId, credentials, account);
  return entry;
}

async function getRequestYT(req) {
  const sid = String(req.headers['x-lumen-session'] || req.query.sid || '').trim();
  if (sid) {
    const active = USER_SESSIONS.get(sid);
    if (active) {
      active.updatedAt = Date.now();
      return { yt: active.yt, signedIn: true, account: active.account, sessionId: sid };
    }
    // Try restoring from disk if server restarted
    const disk = loadDiskSessions()[sid];
    if (disk?.credentials) {
      try {
        const restored = await createAuthSession(sid, disk.credentials);
        return { yt: restored.yt, signedIn: true, account: restored.account, sessionId: sid };
      } catch {
        deleteDiskSession(sid);
      }
    }
  }
  const yt = await getAnonYT();
  return { yt, signedIn: false, account: null, sessionId: sid || null };
}

// ============================================================================
// High-Speed In-Memory Cache & Safe Tokenized Proxy Registry
// ============================================================================
const TTL_CACHE = new Map();
function cacheGet(key) {
  const e = TTL_CACHE.get(key);
  if (!e) return null;
  if (Date.now() > e.exp) {
    TTL_CACHE.delete(key);
    return null;
  }
  return e.val;
}
function cacheSet(key, val, ttlMs = 5 * 60 * 1000) {
  if (TTL_CACHE.size > 1000) {
    const first = TTL_CACHE.keys().next().value;
    TTL_CACHE.delete(first);
  }
  TTL_CACHE.set(key, { val, exp: Date.now() + ttlMs });
}

const PROXY_URLS = new Map();
const ALLOWED_PROXY_HOSTS = ['googlevideo.com', 'youtube.com', 'ytimg.com'];

function isAllowedHost(rawUrl) {
  try {
    const u = new URL(rawUrl);
    return ALLOWED_PROXY_HOSTS.some((h) => u.hostname === h || u.hostname.endsWith('.' + h));
  } catch {
    return false;
  }
}

function registerProxyUrl(rawUrl) {
  const token = crypto.createHash('sha256').update(rawUrl).digest('base64url').slice(0, 22);
  if (PROXY_URLS.size > 8000) {
    const oldest = PROXY_URLS.keys().next().value;
    PROXY_URLS.delete(oldest);
  }
  PROXY_URLS.set(token, { url: rawUrl, exp: Date.now() + 2 * 60 * 60 * 1000 });
  return token;
}

function resolveProxyToken(token) {
  const e = PROXY_URLS.get(token);
  if (!e) return null;
  if (Date.now() > e.exp) {
    PROXY_URLS.delete(token);
    return null;
  }
  return e.url;
}

// ============================================================================
// Normalization & Parsing Helpers
// ============================================================================
function textOf(node) {
  if (!node) return '';
  if (typeof node === 'string') return node;
  if (typeof node.toString === 'function') {
    const s = node.toString();
    if (s && s !== '[object Object]') return s;
  }
  return node.text || node.simpleText || '';
}

function pickThumb(thumbnails, videoId) {
  if (Array.isArray(thumbnails) && thumbnails.length > 0) {
    const sorted = [...thumbnails].sort((a, b) => (b.width || 0) - (a.width || 0));
    const preferred = sorted.find((t) => (t.width || 0) <= 720) || sorted[0];
    if (preferred?.url) return preferred.url.startsWith('//') ? 'https:' + preferred.url : preferred.url;
  }
  if (videoId) return `https://i.ytimg.com/vi/${videoId}/hqdefault.jpg`;
  return '';
}

function formatDuration(seconds) {
  const s = Math.max(0, Math.floor(Number(seconds) || 0));
  if (!s) return '';
  const h = Math.floor(s / 3600);
  const m = Math.floor((s % 3600) / 60);
  const sec = s % 60;
  if (h > 0) return `${h}:${String(m).padStart(2, '0')}:${String(sec).padStart(2, '0')}`;
  return `${m}:${String(sec).padStart(2, '0')}`;
}

function parseDurationToSeconds(text) {
  if (!text) return 0;
  const parts = String(text).trim().split(':').map((n) => parseInt(n, 10));
  if (parts.some((n) => Number.isNaN(n))) return 0;
  if (parts.length === 3) return parts[0] * 3600 + parts[1] * 60 + parts[2];
  if (parts.length === 2) return parts[0] * 60 + parts[1];
  return parts[0] || 0;
}

function formatCount(n) {
  const num = Number(n);
  if (!Number.isFinite(num) || num <= 0) return '';
  if (num >= 1_000_000_000) return `${(num / 1_000_000_000).toFixed(1).replace('.0', '')} B`;
  if (num >= 1_000_000) return `${(num / 1_000_000).toFixed(1).replace('.0', '')} M`;
  if (num >= 1_000) return `${(num / 1_000).toFixed(1).replace('.0', '')} K`;
  return String(num);
}

function normalizeVideoItem(item) {
  if (!item) return null;

  // ShortsLockupView (returned in Shorts tabs / shelves)
  if (item.type === 'ShortsLockupView' || item.on_tap_endpoint?.payload?.videoId) {
    const id = item.on_tap_endpoint?.payload?.videoId || item.entity_id?.replace(/^shorts-shelf-item-/, '');
    if (!id || !/^[a-zA-Z0-9_-]{11}$/.test(id)) return null;
    const title = textOf(item.overlay_metadata?.primary_text) || textOf(item.accessibility_text) || 'Short';
    const views = textOf(item.overlay_metadata?.secondary_text) || '';
    const thumb = pickThumb(item.thumbnail || item.thumbnail_view_model?.image, id);
    return {
      id,
      title,
      author: '',
      channelId: '',
      avatar: '',
      duration: 'SHORT',
      durationSeconds: 30,
      isShort: true,
      isLive: false,
      views,
      published: '',
      thumbnail: thumb
    };
  }

  // LockupView (youtubei.js v18 Watch Next / Home / Subscriptions)
  if (item.type === 'LockupView' && item.content_id) {
    const id = item.content_id;
    const title = textOf(item.metadata?.title);
    if (!id || !title || item.content_type === 'PLAYLIST') return null;
    const rows = item.metadata?.metadata?.metadata_rows || [];
    const author = textOf(rows[0]?.metadata_parts?.[0]?.text) || '';
    const metaParts = rows[1]?.metadata_parts || [];
    const views = textOf(metaParts[0]?.text) || '';
    const published = textOf(metaParts[1]?.text) || '';
    const overlays = item.content_image?.overlays || [];
    let duration = '';
    for (const ov of overlays) {
      for (const b of ov?.badges || []) {
        const t = textOf(b?.text);
        if (t && (/\d+:\d+/.test(t) || /LIVE|DIRECTO|SHORTS/i.test(t))) duration = t;
      }
    }
    const thumbs = item.content_image?.image || [];
    const avatar = item.metadata?.image?.avatar?.image?.[0]?.url || '';
    const channelId = item.metadata?.image?.renderer_context?.command_context?.on_tap?.payload?.browseId || '';
    const durSec = parseDurationToSeconds(duration);
    return {
      id,
      title,
      author,
      channelId,
      avatar,
      duration,
      durationSeconds: durSec,
      isShort: duration.toUpperCase() === 'SHORTS',
      isLive: /LIVE|DIRECTO/i.test(duration),
      views,
      published,
      thumbnail: pickThumb(thumbs, id)
    };
  }

  // Standard Video / CompactVideo / GridVideo / PlaylistVideo
  const id = item.id || item.video_id;
  if (!id || typeof id !== 'string' || !/^[a-zA-Z0-9_-]{11}$/.test(id)) return null;

  const title = textOf(item.title);
  if (!title) return null;

  const author = item.author?.name || textOf(item.author) || textOf(item.byline_text) || '';
  const channelId = item.author?.id || item.author?.endpoint?.payload?.browseId || '';
  const avatar = item.author?.thumbnails?.[0]?.url || '';
  const duration = item.duration?.text || textOf(item.length_text) || formatDuration(item.duration?.seconds) || '';
  const durationSeconds = Number(item.duration?.seconds) || parseDurationToSeconds(duration);
  const views = textOf(item.short_view_count) || textOf(item.view_count) || '';
  const published = textOf(item.published) || '';
  const thumbnail = pickThumb(item.thumbnails, id);
  const isLive = Boolean(item.is_live) || /LIVE|EN DIRECTO/i.test(duration);
  const isShort = Boolean(item.is_short) || (durationSeconds > 0 && durationSeconds <= 61 && /#shorts|\bshorts?\b/i.test(title));

  return {
    id,
    title,
    author,
    channelId,
    avatar,
    duration: isLive ? 'EN DIRECTO' : duration,
    durationSeconds,
    isShort,
    isLive,
    views,
    published,
    thumbnail
  };
}

function extractChapters(info, description, totalDuration) {
  // 1. Official YouTube Chapters (with per-chapter thumbnails!)
  const markersMap = info?.player_overlays?.decorated_player_bar?.player_bar?.markers_map || [];
  for (const entry of markersMap) {
    const rawChapters = entry?.value?.chapters;
    if (Array.isArray(rawChapters) && rawChapters.length >= 2) {
      return rawChapters.map((ch, idx) => {
        const startSec = Math.floor((Number(ch.time_range_start_millis) || 0) / 1000);
        const nextMs = rawChapters[idx + 1]?.time_range_start_millis;
        const endSec = nextMs ? Math.floor(Number(nextMs) / 1000) : (Number(totalDuration) || startSec + 60);
        return {
          title: textOf(ch.title) || `Sección ${idx + 1}`,
          time: startSec,
          endTime: endSec,
          timeText: formatDuration(startSec) || '0:00',
          thumbnail: pickThumb(ch.thumbnail)
        };
      });
    }
  }

  // 2. Fallback: Parse timestamp chapters from video description
  if (!description) return [];
  const lines = description.split('\n');
  const parsed = [];
  const regex = /^(?:[-•*[\]()]\s*)?(\d{1,2}:)?(\d{1,2}):(\d{2})(?:[\]()])?\s*[-–—:|]?\s*(.+)$/;
  for (const rawLine of lines) {
    const line = rawLine.trim();
    const m = line.match(regex);
    if (m) {
      const h = m[1] ? parseInt(m[1].replace(':', ''), 10) : 0;
      const min = parseInt(m[2], 10);
      const sec = parseInt(m[3], 10);
      const time = h * 3600 + min * 60 + sec;
      const title = m[4].trim();
      if (title && (!totalDuration || time < totalDuration)) {
        parsed.push({ title, time, timeText: formatDuration(time) || '0:00', thumbnail: '' });
      }
    }
  }
  if (parsed.length < 2) return [];
  return parsed.map((c, idx) => ({
    ...c,
    endTime: parsed[idx + 1]?.time ?? (Number(totalDuration) || c.time + 60)
  }));
}

// ============================================================================
// Ultra-Fast Stream Extraction + Caching + Prefetching
// ============================================================================
const INFLIGHT_STREAMS = new Map();

async function getVideoStreams(videoId, ytOverride = null, sessionKey = 'anon') {
  const cacheKey = `streams:${sessionKey}:${videoId}`;
  const cached = cacheGet(cacheKey);
  if (cached) return cached;

  const inflightKey = `${sessionKey}:${videoId}`;
  if (INFLIGHT_STREAMS.has(inflightKey)) {
    return INFLIGHT_STREAMS.get(inflightKey);
  }

  const promise = (async () => {
    const yt = ytOverride || await getAnonYT();
    const isAuthed = Boolean(ytOverride && sessionKey !== 'anon');

    // When signed in on a cloud server, TV + IOS + ANDROID with OAuth bypass anonymous datacenter bot checks!
    const clientList = isAuthed
      ? ['IOS', 'ANDROID', 'TV', 'ANDROID_VR']
      : ['IOS', 'ANDROID', 'ANDROID_VR'];

    const settled = await Promise.allSettled(
      clientList.map((client) => yt.getBasicInfo(videoId, { client }))
    );

    const infos = settled
      .filter((r) => r.status === 'fulfilled' && r.value)
      .map((r) => r.value);

    const hlsUrl = infos.find((i) => i.streaming_data?.hls_manifest_url)?.streaming_data?.hls_manifest_url || null;

    const progCandidates = [];
    const adaptCandidates = [];
    for (const inf of infos) {
      if (inf.streaming_data?.formats) progCandidates.push(...inf.streaming_data.formats);
      if (inf.streaming_data?.adaptive_formats) adaptCandidates.push(...inf.streaming_data.adaptive_formats);
    }

    let progressive = null;
    for (const f of progCandidates) {
      if (f.has_video && f.has_audio && f.mime_type?.includes('video/mp4')) {
        try {
          const url = await f.decipher(yt.session.player);
          if (url) {
            progressive = {
              itag: f.itag,
              quality: f.quality_label || '360p',
              mimeType: f.mime_type.split(';')[0],
              url
            };
            break;
          }
        } catch {
          // continue
        }
      }
    }

    let audio = null;
    const audioFormats = adaptCandidates
      .filter((f) => f.has_audio && !f.has_video && f.mime_type?.includes('audio/mp4'))
      .sort((a, b) => (b.bitrate || 0) - (a.bitrate || 0));

    for (const f of audioFormats) {
      try {
        const url = await f.decipher(yt.session.player);
        if (url) {
          audio = { itag: f.itag, mimeType: 'audio/mp4', url };
          break;
        }
      } catch {
        // continue
      }
    }

    if (!audio) {
      const anyAudio = adaptCandidates.filter((f) => f.has_audio && !f.has_video).sort((a, b) => (b.bitrate || 0) - (a.bitrate || 0));
      for (const f of anyAudio) {
        try {
          const url = await f.decipher(yt.session.player);
          if (url) {
            audio = { itag: f.itag, mimeType: f.mime_type?.split(';')[0] || 'audio/mp4', url };
            break;
          }
        } catch {
          // continue
        }
      }
    }

    const captionsRaw = infos.find((i) => i.captions?.caption_tracks?.length)?.captions?.caption_tracks || [];
    const captions = captionsRaw
      .slice(0, 10)
      .map((c) => ({
        lang: c.language_code,
        name: textOf(c.name) || c.language_code,
        token: c.base_url ? registerProxyUrl(c.base_url + '&fmt=vtt') : null
      }))
      .filter((c) => c.token);

    // Pre-fetch & rewrite master HLS manifest right now so <video> starts instantly!
    let cachedMasterM3u8 = null;
    if (hlsUrl) {
      try {
        const ctrl = new AbortController();
        const t = setTimeout(() => ctrl.abort(), 2000);
        const up = await fetch(hlsUrl, {
          signal: ctrl.signal,
          headers: { 'User-Agent': 'com.google.ios.youtube/19.29.1 (iPhone16,2; U; CPU iOS 17_5_1 like Mac OS X;)' }
        });
        clearTimeout(t);
        if (up.ok) {
          const txt = await up.text();
          if (txt.includes('#EXTM3U')) cachedMasterM3u8 = rewriteM3u8(txt, hlsUrl);
        }
      } catch {
        // will fetch on demand if pre-warm timed out
      }
    }

    const anyBasic = infos.find((i) => i.basic_info?.title)?.basic_info || {};
    const result = {
      hlsUrl,
      cachedMasterM3u8,
      hasHls: Boolean(hlsUrl),
      progressive,
      audio,
      captions,
      basicFallback: {
        title: anyBasic.title || '',
        author: anyBasic.author || '',
        channelId: anyBasic.channel_id || '',
        duration: anyBasic.duration || 0,
        views: anyBasic.view_count || 0
      },
      isLive: Boolean(infos.some((i) => i.basic_info?.is_live))
    };
    // Only cache long-term if we actually obtained at least one playable stream
    const hasAnyStream = Boolean(result.hasHls || result.progressive || result.audio);
    cacheSet(cacheKey, result, hasAnyStream ? 25 * 60 * 1000 : 15 * 1000);
    return result;
  })();

  INFLIGHT_STREAMS.set(inflightKey, promise);
  try {
    return await promise;
  } finally {
    INFLIGHT_STREAMS.delete(inflightKey);
  }
}

async function fetchWithTimeout(url, timeoutMs = 1300) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), timeoutMs);
  try {
    return await fetch(url, { signal: ctrl.signal });
  } finally {
    clearTimeout(timer);
  }
}

async function getSponsorSegments(videoId) {
  const ck = `sb:${videoId}`;
  const hit = cacheGet(ck);
  if (hit !== null) return hit;
  try {
    const cats = encodeURIComponent(JSON.stringify(['sponsor', 'selfpromo', 'interaction', 'intro', 'outro']));
    const r = await fetchWithTimeout(`https://sponsor.ajay.app/api/skipSegments?videoID=${encodeURIComponent(videoId)}&categories=${cats}`, 1300);
    if (!r.ok) {
      cacheSet(ck, [], 15 * 60 * 1000);
      return [];
    }
    const data = await r.json();
    const segments = Array.isArray(data)
      ? data.map((s) => ({
          category: s.category,
          start: s.segment?.[0] ?? 0,
          end: s.segment?.[1] ?? 0,
          uuid: s.UUID
        })).filter((s) => s.end > s.start)
      : [];
    cacheSet(ck, segments, 30 * 60 * 1000);
    return segments;
  } catch {
    return [];
  }
}

async function getDislikeCount(videoId) {
  const ck = `ryd:${videoId}`;
  const hit = cacheGet(ck);
  if (hit !== null) return hit;
  try {
    const r = await fetchWithTimeout(`https://returnyoutubedislikeapi.com/votes?videoId=${encodeURIComponent(videoId)}`, 1200);
    if (!r.ok) return null;
    const data = await r.json();
    const dislikes = Number(data?.dislikes) || 0;
    cacheSet(ck, dislikes, 60 * 60 * 1000);
    return dislikes;
  } catch {
    return null;
  }
}

function rewriteM3u8(content, baseUrl) {
  return content
    .split('\n')
    .map((line) => {
      const trimmed = line.trim();
      if (!trimmed) return line;
      if (trimmed.startsWith('#')) {
        return line.replace(/URI="([^"]+)"/g, (_m, uri) => {
          try {
            const abs = new URL(uri, baseUrl).toString();
            if (!isAllowedHost(abs)) return `URI="${uri}"`;
            return `URI="/api/hls-proxy?t=${registerProxyUrl(abs)}"`;
          } catch {
            return `URI="${uri}"`;
          }
        });
      }
      try {
        const abs = new URL(trimmed, baseUrl).toString();
        if (!isAllowedHost(abs)) return line;
        return `/api/hls-proxy?t=${registerProxyUrl(abs)}`;
      } catch {
        return line;
      }
    })
    .join('\n');
}

// ============================================================================
// GOOGLE ACCOUNT AUTH ROUTES (Official Google Device OAuth Flow)
// ============================================================================
app.get('/api/auth/status', async (req, res) => {
  try {
    const ctx = await getRequestYT(req);
    res.json({ signedIn: ctx.signedIn, account: ctx.account });
  } catch {
    res.json({ signedIn: false, account: null });
  }
});

app.post('/api/auth/start', async (req, res) => {
  try {
    const sessionId = String(req.headers['x-lumen-session'] || crypto.randomBytes(16).toString('hex'));
    const flowId = crypto.randomBytes(12).toString('hex');
    const yt = await Innertube.create({ lang: 'es', location: 'ES', retrieve_player: true });

    const flowState = {
      flowId,
      sessionId,
      status: 'starting',
      verificationUrl: '',
      userCode: '',
      expiresIn: 1800,
      credentials: null,
      account: null,
      error: null,
      createdAt: Date.now()
    };
    AUTH_FLOWS.set(flowId, flowState);

    // Clean up old flows
    for (const [k, v] of AUTH_FLOWS.entries()) {
      if (Date.now() - v.createdAt > 30 * 60 * 1000) AUTH_FLOWS.delete(k);
    }

    const pendingPromise = new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error('Tiempo de espera agotado al solicitar código a Google')), 25000);

      yt.session.on('auth-pending', (data) => {
        clearTimeout(timer);
        flowState.status = 'pending';
        flowState.verificationUrl = data.verification_url || 'https://www.google.com/device';
        flowState.userCode = data.user_code;
        flowState.expiresIn = data.expires_in || 1800;
        resolve(flowState);
      });

      yt.session.on('auth', async ({ credentials }) => {
        try {
          const account = await fetchAccountProfile(yt);
          flowState.status = 'authenticated';
          flowState.credentials = credentials;
          flowState.account = account;
          USER_SESSIONS.set(sessionId, { yt, credentials, account, updatedAt: Date.now() });
          saveDiskSession(sessionId, credentials, account);
          yt.session.on('update-credentials', ({ credentials: updated }) => {
            const entry = USER_SESSIONS.get(sessionId);
            if (entry) {
              entry.credentials = updated;
              saveDiskSession(sessionId, updated, entry.account);
            }
          });
        } catch (err) {
          flowState.status = 'error';
          flowState.error = err.message;
        }
      });

      yt.session.on('auth-error', (err) => {
        clearTimeout(timer);
        flowState.status = 'error';
        flowState.error = err?.message || 'Error de autenticación con Google';
        reject(err);
      });
    });

    // Kick off signIn in background (resolves only after user approves on google.com/device)
    yt.session.signIn().catch((err) => {
      if (flowState.status !== 'authenticated') {
        flowState.status = 'error';
        flowState.error = err?.message || 'Autenticación cancelada';
      }
    });

    const ready = await pendingPromise;
    res.json({
      flowId: ready.flowId,
      sessionId: ready.sessionId,
      verificationUrl: ready.verificationUrl,
      userCode: ready.userCode,
      expiresIn: ready.expiresIn
    });
  } catch (err) {
    res.status(500).json({ error: 'No se pudo iniciar la conexión con Google', detail: err.message });
  }
});

app.get('/api/auth/poll/:flowId', (req, res) => {
  const flow = AUTH_FLOWS.get(req.params.flowId);
  if (!flow) return res.status(404).json({ status: 'expired' });
  if (flow.status === 'authenticated') {
    res.json({
      status: 'authenticated',
      sessionId: flow.sessionId,
      account: flow.account,
      credentials: flow.credentials
    });
    // Remove credentials from transient flow map after client retrieves them
    setTimeout(() => AUTH_FLOWS.delete(req.params.flowId), 15000);
    return;
  }
  res.json({ status: flow.status, error: flow.error || null });
});

app.post('/api/auth/restore', async (req, res) => {
  try {
    const sessionId = String(req.headers['x-lumen-session'] || req.body?.sessionId || '').trim();
    const credentials = req.body?.credentials;
    if (!sessionId || !credentials?.access_token) {
      return res.status(400).json({ error: 'Credenciales inválidas' });
    }
    const entry = await createAuthSession(sessionId, credentials);
    res.json({ signedIn: true, account: entry.account });
  } catch (err) {
    res.status(401).json({ signedIn: false, error: err.message });
  }
});

app.post('/api/auth/logout', async (req, res) => {
  const sid = String(req.headers['x-lumen-session'] || '').trim();
  if (sid) {
    const entry = USER_SESSIONS.get(sid);
    if (entry) {
      try { await entry.yt.session.signOut(); } catch { /* ignore */ }
      USER_SESSIONS.delete(sid);
    }
    deleteDiskSession(sid);
  }
  res.json({ ok: true });
});

// ============================================================================
// FEEDS, SHORTS, SUBSCRIPTIONS, LIBRARY & SEARCH
// ============================================================================
const CATEGORY_QUERIES = {
  forYou: 'tendencias españa hoy',
  music: 'musica oficial exitos 2026',
  tech: 'tecnologia apple iphone review español',
  gaming: 'gaming gameplay español',
  podcasts: 'podcast entrevista español',
  science: 'ciencia documental divulgacion',
  cinema: 'cine analisis trailers estrenos',
  sports: 'deportes futbol resumen hoy',
  live: 'en directo noticias musica lofi'
};

// ============================================================================
// Universal Raw InnerTube Extractor (Supports TV OAuth lockupViewModel/tileRenderer
// AND Web/Android renderers — while explicitly stripping ALL ad slots!)
// ============================================================================
function rawText(node) {
  if (!node) return '';
  if (typeof node === 'string') return node;
  if (typeof node.content === 'string') return node.content;
  if (typeof node.simpleText === 'string') return node.simpleText;
  if (Array.isArray(node.runs)) return node.runs.map((r) => r.text || '').join('');
  return '';
}

function extractItemsFromRaw(root) {
  const videos = [];
  const shorts = [];
  const playlists = [];
  const seenVideoIds = new Set();
  const seenPlaylistIds = new Set();

  function addVideo(v) {
    if (!v || !v.id || !/^[a-zA-Z0-9_-]{11}$/.test(v.id) || !v.title) return;
    if (seenVideoIds.has(v.id)) return;
    seenVideoIds.add(v.id);
    if (v.isShort) shorts.push(v);
    else videos.push(v);
  }

  function walk(node) {
    if (!node || typeof node !== 'object') return;
    if (Array.isArray(node)) {
      for (const el of node) walk(el);
      return;
    }

    // Explicitly skip ALL YouTube ad slots / promoted items!
    if (
      node.adSlotRenderer ||
      node.inFeedAdLayoutRenderer ||
      node.promotedSparklesWebRenderer ||
      node.promotedVideoRenderer ||
      node.adBadgeViewModel
    ) {
      return;
    }

    // 1. Modern YouTube TV & Web `lockupViewModel` (videos, Shorts, playlists)
    if (node.lockupViewModel) {
      const l = node.lockupViewModel;
      const cType = String(l.contentType || '');
      const title = rawText(l.metadata?.lockupMetadataViewModel?.title);
      const rows = l.metadata?.lockupMetadataViewModel?.metadata?.contentMetadataViewModel?.metadataRows || [];
      const rowTexts = rows.map((r) => (r.metadataParts || []).map((p) => rawText(p.text)).filter(Boolean));
      const author = rowTexts[0]?.[0] || '';
      const views = rowTexts[1]?.[0] || '';
      const published = rowTexts[1]?.[1] || '';

      const imgSources = l.contentImage?.thumbnailViewModel?.image?.sources ||
        l.contentImage?.collectionThumbnailViewModel?.primaryThumbnail?.thumbnailViewModel?.image?.sources || [];
      const thumb = imgSources.length ? imgSources[imgSources.length - 1].url : '';
      const avatar = l.metadata?.lockupMetadataViewModel?.image?.decoratedAvatarViewModel?.avatar?.avatarViewModel?.image?.sources?.[0]?.url || '';
      const channelId = l.metadata?.lockupMetadataViewModel?.image?.decoratedAvatarViewModel?.rendererContext?.commandContext?.onTap?.innertubeCommand?.browseEndpoint?.browseId || '';

      const overlays = l.contentImage?.thumbnailViewModel?.overlays || [];
      let duration = '';
      let isShortBadge = false;
      for (const ov of overlays) {
        const badges = ov.thumbnailBottomOverlayViewModel?.badges || ov.thumbnailOverlayBadgeViewModel?.thumbnailBadges || [];
        for (const b of badges) {
          const vm = b.thumbnailBadgeViewModel || b;
          const label = vm.text || vm.rendererContext?.accessibilityContext?.label || '';
          const iconName = vm.icon?.sources?.[0]?.clientResource?.imageName || '';
          if (/SHORTS/i.test(label) || /SHORTS/i.test(iconName)) isShortBadge = true;
          else if (label && (/\d+:\d+/.test(label) || /LIVE|DIRECTO/i.test(label))) duration = label;
        }
      }

      const cmd = l.rendererContext?.commandContext?.onTap?.innertubeCommand || {};
      const watchId = cmd.watchEndpoint?.videoId || cmd.reelWatchEndpoint?.videoId || l.contentId;

      if (cType.includes('PLAYLIST') || cType.includes('ALBUM') || cType.includes('MIX')) {
        const pid = l.contentId || cmd.watchEndpoint?.playlistId || cmd.browseEndpoint?.browseId?.replace(/^VL/, '');
        if (pid && title && !seenPlaylistIds.has(pid)) {
          seenPlaylistIds.add(pid);
          playlists.push({ id: pid, name: title, count: views || '', thumbnail: thumb });
        }
        return;
      }

      if (watchId && /^[a-zA-Z0-9_-]{11}$/.test(watchId)) {
        const isShort = isShortBadge || Boolean(cmd.reelWatchEndpoint) || cType.includes('SHORT');
        const durSec = parseDurationToSeconds(duration);
        addVideo({
          id: watchId,
          title,
          author,
          channelId,
          avatar,
          duration: isShort ? 'SHORT' : duration,
          durationSeconds: durSec,
          isShort,
          isLive: /LIVE|DIRECTO/i.test(duration),
          views,
          published,
          thumbnail: thumb || `https://i.ytimg.com/vi/${watchId}/hqdefault.jpg`
        });
        return;
      }
    }

    // 2. Classic YouTube TV `tileRenderer`
    if (node.tileRenderer) {
      const t = node.tileRenderer;
      const cmd = t.onSelectCommand || {};
      const watchId = cmd.watchEndpoint?.videoId || cmd.reelWatchEndpoint?.videoId || t.contentId;
      const title = rawText(t.metadata?.tileMetadataRenderer?.title);
      const lines = (t.metadata?.tileMetadataRenderer?.lines || [])
        .map((ln) => (ln.lineRenderer?.items || []).map((i) => rawText(i.lineItemRenderer?.text)).filter(Boolean));
      const author = lines[0]?.[0] || '';
      const views = lines[1]?.[0] || lines[0]?.[1] || '';
      const published = lines[1]?.[1] || '';
      const thumbs = t.header?.tileHeaderRenderer?.thumbnail?.thumbnails || [];
      const thumb = thumbs.length ? thumbs[thumbs.length - 1].url : '';
      let duration = '';
      for (const ov of t.header?.tileHeaderRenderer?.thumbnailOverlays || []) {
        const txt = rawText(ov.thumbnailOverlayTimeStatusRenderer?.text);
        if (txt) duration = txt;
      }
      const isShort = Boolean(cmd.reelWatchEndpoint) || String(t.contentType || '').includes('SHORT');

      if (String(t.contentType || '').includes('PLAYLIST')) {
        const pid = t.contentId || cmd.browseEndpoint?.browseId?.replace(/^VL/, '');
        if (pid && title && !seenPlaylistIds.has(pid)) {
          seenPlaylistIds.add(pid);
          playlists.push({ id: pid, name: title, count: views, thumbnail: thumb });
        }
        return;
      }

      if (watchId && /^[a-zA-Z0-9_-]{11}$/.test(watchId)) {
        addVideo({
          id: watchId,
          title,
          author,
          channelId: '',
          avatar: '',
          duration: isShort ? 'SHORT' : duration,
          durationSeconds: parseDurationToSeconds(duration),
          isShort,
          isLive: /LIVE|DIRECTO/i.test(duration),
          views,
          published,
          thumbnail: thumb || `https://i.ytimg.com/vi/${watchId}/hqdefault.jpg`
        });
        return;
      }
    }

    // 3. `shortsLockupViewModel` / `reelItemRenderer`
    if (node.shortsLockupViewModel) {
      const s = node.shortsLockupViewModel;
      const id = s.onTap?.innertubeCommand?.reelWatchEndpoint?.videoId ||
        String(s.entityId || '').replace(/^shorts-shelf-item-/, '');
      const title = rawText(s.overlayMetadata?.primaryText) || s.accessibilityText || 'Short';
      const views = rawText(s.overlayMetadata?.secondaryText);
      const thumbs = s.thumbnail?.sources || s.thumbnailViewModel?.image?.sources || [];
      const thumb = thumbs.length ? thumbs[thumbs.length - 1].url : '';
      if (id && /^[a-zA-Z0-9_-]{11}$/.test(id)) {
        addVideo({
          id, title, author: '', channelId: '', avatar: '',
          duration: 'SHORT', durationSeconds: 30, isShort: true, isLive: false,
          views, published: '', thumbnail: thumb || `https://i.ytimg.com/vi/${id}/hqdefault.jpg`
        });
        return;
      }
    }

    if (node.reelItemRenderer) {
      const r = node.reelItemRenderer;
      const id = r.videoId || r.navigationEndpoint?.reelWatchEndpoint?.videoId;
      const title = rawText(r.headline) || 'Short';
      const views = rawText(r.viewCountText);
      const thumbs = r.thumbnail?.thumbnails || [];
      const thumb = thumbs.length ? thumbs[thumbs.length - 1].url : '';
      if (id && /^[a-zA-Z0-9_-]{11}$/.test(id)) {
        addVideo({
          id, title, author: '', channelId: '', avatar: '',
          duration: 'SHORT', durationSeconds: 30, isShort: true, isLive: false,
          views, published: '', thumbnail: thumb || `https://i.ytimg.com/vi/${id}/hqdefault.jpg`
        });
        return;
      }
    }

    // 4. Standard `videoRenderer` / `gridVideoRenderer` / `playlistVideoRenderer` / `compactVideoRenderer`
    const std = node.videoRenderer || node.gridVideoRenderer || node.playlistVideoRenderer || node.compactVideoRenderer;
    if (std && std.videoId) {
      const id = std.videoId;
      const title = rawText(std.title);
      const author = rawText(std.ownerText || std.shortBylineText || std.longBylineText);
      const channelId = std.ownerText?.runs?.[0]?.navigationEndpoint?.browseEndpoint?.browseId ||
        std.shortBylineText?.runs?.[0]?.navigationEndpoint?.browseEndpoint?.browseId || '';
      const duration = rawText(std.lengthText);
      const views = rawText(std.shortViewCountText || std.viewCountText);
      const published = rawText(std.publishedTimeText);
      const thumbs = std.thumbnail?.thumbnails || [];
      const thumb = thumbs.length ? thumbs[thumbs.length - 1].url : '';
      const avatar = std.channelThumbnailSupportedRenderers?.channelThumbnailWithLinkRenderer?.thumbnail?.thumbnails?.[0]?.url || '';
      const durSec = parseDurationToSeconds(duration);
      addVideo({
        id, title, author, channelId, avatar,
        duration, durationSeconds: durSec,
        isShort: Boolean(std.navigationEndpoint?.reelWatchEndpoint),
        isLive: /LIVE|DIRECTO/i.test(duration),
        views, published, thumbnail: thumb || `https://i.ytimg.com/vi/${id}/hqdefault.jpg`
      });
      return;
    }

    for (const v of Object.values(node)) {
      if (v && typeof v === 'object') walk(v);
    }
  }

  walk(root);
  return { videos, shorts, playlists };
}

async function browseTV(yt, browseId) {
  const resp = await yt.actions.execute('/browse', { browseId, client: 'TV', parse: false });
  return extractItemsFromRaw(resp.data);
}

app.get('/api/health', (_req, res) => {
  res.json({ ok: true, app: 'Lumen', version: '2.0.0' });
});

app.get('/api/feed', async (req, res) => {
  try {
    const category = String(req.query.category || 'forYou');
    const ctx = await getRequestYT(req);

    // Personalized Google Home Feed when signed in! (Uses TV client matching the TV OAuth token!)
    if (category === 'forYou' && ctx.signedIn) {
      const ck = `home:${ctx.sessionId}`;
      const cached = cacheGet(ck);
      if (cached) return res.json(cached);

      // 1. Primary: YouTube TV browse (matches TV OAuth2 Bearer token!)
      try {
        const tvData = await browseTV(ctx.yt, 'FEwhat_to_watch');
        if (tvData.shorts.length > 0) {
          cacheSet(`user_shorts:${ctx.sessionId}`, tvData.shorts, 10 * 60 * 1000);
        }
        if (tvData.videos.length >= 2) {
          const payload = { category, personalized: true, source: 'tv-oauth', videos: tvData.videos.slice(0, 36) };
          cacheSet(ck, payload, 2 * 60 * 1000);
          return res.json(payload);
        }
      } catch {
        // try WEB fallback below
      }

      // 2. Fallback: WEB getHomeFeed
      try {
        const home = await ctx.yt.getHomeFeed();
        const rawVideos = home.videos || [];
        const videos = rawVideos.map(normalizeVideoItem).filter((v) => v && !v.isShort);
        if (videos.length >= 2) {
          const payload = { category, personalized: true, source: 'web', videos: videos.slice(0, 30) };
          cacheSet(ck, payload, 2 * 60 * 1000);
          return res.json(payload);
        }
      } catch {
        // fallback below
      }
    }

    const ck = `feed:${category}`;
    const cached = cacheGet(ck);
    if (cached) return res.json(cached);

    const q = CATEGORY_QUERIES[category] || CATEGORY_QUERIES.forYou;
    const searchOpts = category === 'live'
      ? { type: 'video', features: ['live'] }
      : { type: 'video' };
    const result = await ctx.yt.search(q, searchOpts);
    const videos = (result.videos || []).map(normalizeVideoItem).filter(Boolean).slice(0, 24);
    const payload = { category, personalized: false, videos };
    cacheSet(ck, payload, 4 * 60 * 1000);
    res.json(payload);
  } catch (err) {
    res.status(500).json({ error: 'No se pudo cargar el inicio', detail: err.message });
  }
});

// Dedicated YouTube Shorts Feed (personalized from Google Home/Subscriptions when signed in!)
const SHORTS_QUERIES = [
  '#shorts humor españa',
  '#shorts tecnologia curiosidades',
  '#shorts cocina recetas rapidas',
  '#shorts cine musica viral',
  '#shorts viajes naturaleza'
];

app.get('/api/shorts', async (req, res) => {
  try {
    const topic = String(req.query.topic || '').trim();
    const page = Math.max(0, Number(req.query.page || 0));
    const ctx = await getRequestYT(req);

    const ck = `shorts:${ctx.signedIn ? ctx.sessionId : 'anon'}:${topic || page}`;
    const cached = cacheGet(ck);
    if (cached) return res.json(cached);

    let shorts = [];

    // When signed in and browsing "Para ti" (page 0), pull user's real personalized Shorts from TV Home & Subscriptions!
    if (ctx.signedIn && !topic && page === 0) {
      const cachedHomeShorts = cacheGet(`user_shorts:${ctx.sessionId}`) || [];
      if (cachedHomeShorts.length >= 4) {
        shorts = cachedHomeShorts;
      } else {
        const [homeTv, subsTv] = await Promise.allSettled([
          browseTV(ctx.yt, 'FEwhat_to_watch'),
          browseTV(ctx.yt, 'FEsubscriptions')
        ]);
        const merged = [];
        if (homeTv.status === 'fulfilled') merged.push(...homeTv.value.shorts);
        if (subsTv.status === 'fulfilled') merged.push(...subsTv.value.shorts);
        const seen = new Set();
        shorts = merged.filter((s) => {
          if (seen.has(s.id)) return false;
          seen.add(s.id);
          return true;
        });
      }
    }

    if (shorts.length < 6) {
      const query = topic ? `${topic} #shorts` : SHORTS_QUERIES[page % SHORTS_QUERIES.length];
      const search = await ctx.yt.search(query, { type: 'video', duration: 'short' });
      const extra = (search.videos || [])
        .map(normalizeVideoItem)
        .filter((v) => v && (!v.durationSeconds || v.durationSeconds <= 75) && !v.isLive)
        .slice(0, 15)
        .map((v) => ({ ...v, isShort: true }));
      const seen = new Set(shorts.map((s) => s.id));
      for (const e of extra) {
        if (!seen.has(e.id)) {
          seen.add(e.id);
          shorts.push(e);
        }
      }
    }

    // Warm streams for the first 2 Shorts in background so playback is instant!
    const sk = ctx.signedIn ? ctx.sessionId : 'anon';
    for (const s of shorts.slice(0, 2)) {
      getVideoStreams(s.id, ctx.signedIn ? ctx.yt : null, sk).catch(() => {});
    }

    const payload = { shorts: shorts.slice(0, 20), nextPage: page + 1 };
    cacheSet(ck, payload, 5 * 60 * 1000);
    res.json(payload);
  } catch (err) {
    res.status(500).json({ error: 'No se pudieron cargar los Shorts', detail: err.message });
  }
});

app.get('/api/subscriptions', async (req, res) => {
  try {
    const ctx = await getRequestYT(req);
    if (!ctx.signedIn) {
      return res.json({ signedIn: false, videos: [] });
    }
    const ck = `subs:${ctx.sessionId}`;
    const cached = cacheGet(ck);
    if (cached) return res.json(cached);

    // 1. Primary: YouTube TV Subscriptions Feed (matches TV OAuth2 token!)
    try {
      const tvSubs = await browseTV(ctx.yt, 'FEsubscriptions');
      const combined = [...tvSubs.videos, ...tvSubs.shorts];
      if (combined.length > 0) {
        const payload = { signedIn: true, source: 'tv-oauth', videos: combined.slice(0, 36) };
        cacheSet(ck, payload, 2 * 60 * 1000);
        return res.json(payload);
      }
    } catch { /* fallback to WEB below */ }

    // 2. Fallback: WEB Subscriptions Feed
    const feed = await ctx.yt.getSubscriptionsFeed();
    const videos = (feed.videos || []).map(normalizeVideoItem).filter(Boolean).slice(0, 30);
    const payload = { signedIn: true, source: 'web', videos };
    cacheSet(ck, payload, 2 * 60 * 1000);
    res.json(payload);
  } catch (err) {
    res.status(500).json({ error: 'Error cargando tus suscripciones de Google', detail: err.message });
  }
});

app.post('/api/subscriptions/local-feed', async (req, res) => {
  try {
    const channelIds = Array.isArray(req.body?.channelIds) ? req.body.channelIds.slice(0, 15) : [];
    if (!channelIds.length) return res.json({ videos: [] });
    const yt = await getAnonYT();
    const settled = await Promise.allSettled(
      channelIds.map(async (cid) => {
        const ck = `chvids:${cid}`;
        const hit = cacheGet(ck);
        if (hit) return hit;
        const ch = await yt.getChannel(cid);
        const tab = await ch.getVideos();
        const chName = ch.metadata?.title || '';
        const chAvatar = pickThumb(ch.metadata?.avatar || ch.header?.author?.thumbnails);
        const list = (tab.videos || []).slice(0, 5).map((v) => {
          const norm = normalizeVideoItem(v);
          if (!norm) return null;
          if (!norm.author) norm.author = chName;
          if (!norm.channelId) norm.channelId = cid;
          if (!norm.avatar) norm.avatar = chAvatar;
          return norm;
        }).filter(Boolean);
        cacheSet(ck, list, 10 * 60 * 1000);
        return list;
      })
    );
    const buckets = settled.filter((r) => r.status === 'fulfilled').map((r) => r.value);
    const merged = [];
    for (let i = 0; i < 5; i++) {
      for (const b of buckets) {
        if (b[i]) merged.push(b[i]);
      }
    }
    res.json({ videos: merged });
  } catch (err) {
    res.status(500).json({ error: err.message });
  }
});

app.get('/api/account/library', async (req, res) => {
  try {
    const ctx = await getRequestYT(req);
    if (!ctx.signedIn) return res.json({ signedIn: false });

    // Primary: YouTube TV endpoints (matching TV OAuth2 token!)
    const [histTv, wlTv, llTv, libTv] = await Promise.allSettled([
      browseTV(ctx.yt, 'FEhistory'),
      browseTV(ctx.yt, 'VLWL'),
      browseTV(ctx.yt, 'VLLL'),
      browseTV(ctx.yt, 'FElibrary')
    ]);

    let history = histTv.status === 'fulfilled' ? [...histTv.value.videos, ...histTv.value.shorts].slice(0, 30) : [];
    let watchLater = wlTv.status === 'fulfilled' ? [...wlTv.value.videos, ...wlTv.value.shorts].slice(0, 30) : [];
    let liked = llTv.status === 'fulfilled' ? [...llTv.value.videos, ...llTv.value.shorts].slice(0, 30) : [];
    let playlists = libTv.status === 'fulfilled' ? libTv.value.playlists : [];

    // Fallback to WEB if TV returned empty for any bucket
    if (!history.length && !watchLater.length && !liked.length) {
      const [histRes, wlRes, llRes, plRes] = await Promise.allSettled([
        ctx.yt.getHistory(),
        ctx.yt.getPlaylist('WL'),
        ctx.yt.getPlaylist('LL'),
        ctx.yt.getPlaylists()
      ]);
      if (histRes.status === 'fulfilled') history = (histRes.value.videos || []).map(normalizeVideoItem).filter(Boolean).slice(0, 30);
      if (wlRes.status === 'fulfilled') watchLater = (wlRes.value.videos || []).map(normalizeVideoItem).filter(Boolean).slice(0, 30);
      if (llRes.status === 'fulfilled') liked = (llRes.value.videos || []).map(normalizeVideoItem).filter(Boolean).slice(0, 30);
      if (plRes.status === 'fulfilled') {
        playlists = (plRes.value.playlists || []).map((p) => ({
          id: p.id || p.content_id,
          name: textOf(p.title || p.metadata?.title),
          count: textOf(p.video_count),
          thumbnail: pickThumb(p.thumbnails || p.content_image?.primary_thumbnail?.image)
        })).filter((p) => p.id && p.name);
      }
    }

    res.json({ signedIn: true, history, watchLater, liked, playlists });
  } catch (err) {
    res.status(500).json({ error: 'No se pudo cargar tu biblioteca de Google', detail: err.message });
  }
});

app.get('/api/playlist/:id', async (req, res) => {
  try {
    const ctx = await getRequestYT(req);
    const pl = await ctx.yt.getPlaylist(req.params.id);
    res.json({
      id: req.params.id,
      title: textOf(pl.info?.title) || 'Lista',
      author: textOf(pl.info?.author?.name) || '',
      videos: (pl.videos || []).map(normalizeVideoItem).filter(Boolean)
    });
  } catch (err) {
    res.status(500).json({ error: 'No se pudo cargar la lista', detail: err.message });
  }
});

app.get('/api/suggest', async (req, res) => {
  try {
    const q = String(req.query.q || '').trim();
    if (!q) return res.json({ suggestions: [] });
    const yt = await getAnonYT();
    const suggestions = await yt.getSearchSuggestions(q);
    res.json({ suggestions: (suggestions || []).slice(0, 8) });
  } catch {
    res.json({ suggestions: [] });
  }
});

app.get('/api/search', async (req, res) => {
  try {
    const q = String(req.query.q || '').trim();
    if (!q) return res.json({ videos: [], channels: [], playlists: [] });

    const type = String(req.query.type || 'video');
    const sort_by = String(req.query.sort || 'relevance');
    const upload_date = String(req.query.upload_date || 'all');
    const duration = String(req.query.duration || 'all');

    const ck = `search:${type}:${sort_by}:${upload_date}:${duration}:${q.toLowerCase()}`;
    const cached = cacheGet(ck);
    if (cached) return res.json(cached);

    const yt = await getAnonYT();
    const filters = {};
    if (type !== 'all') filters.type = type;
    if (sort_by !== 'relevance') filters.sort_by = sort_by;
    if (upload_date !== 'all') filters.upload_date = upload_date;
    if (duration !== 'all') filters.duration = duration;

    const result = await yt.search(q, filters);
    const videos = (result.videos || []).map(normalizeVideoItem).filter(Boolean);
    const channels = (result.channels || []).map((c) => ({
      id: c.id || c.author?.id,
      name: textOf(c.author?.name || c.title),
      subscribers: textOf(c.subscribers || c.video_count),
      description: textOf(c.description_snippet),
      avatar: pickThumb(c.author?.thumbnails || c.thumbnails)
    })).filter((c) => c.id && c.name);
    const playlists = (result.playlists || []).map((p) => ({
      id: p.id || p.content_id,
      name: textOf(p.title || p.metadata?.title),
      count: textOf(p.video_count),
      author: textOf(p.author?.name),
      thumbnail: pickThumb(p.thumbnails || p.content_image?.primary_thumbnail?.image)
    })).filter((p) => p.id && p.name);

    const payload = { query: q, videos, channels, playlists };
    cacheSet(ck, payload, 3 * 60 * 1000);
    res.json(payload);
  } catch (err) {
    res.status(500).json({ error: 'Error al buscar en YouTube', detail: err.message });
  }
});

// ============================================================================
// VIDEO DETAILS, CHAPTERS, COMMENTS, PREFETCH & AUTH INTERACTIONS
// ============================================================================
app.post('/api/prefetch', async (req, res) => {
  const ids = Array.isArray(req.body?.ids) ? req.body.ids.slice(0, 4) : [];
  const ctx = await getRequestYT(req).catch(() => ({ yt: null, signedIn: false, sessionId: null }));
  const sk = ctx.signedIn ? ctx.sessionId : 'anon';
  for (const id of ids) {
    if (/^[a-zA-Z0-9_-]{11}$/.test(id)) {
      getVideoStreams(id, ctx.signedIn ? ctx.yt : null, sk).catch(() => {});
    }
  }
  res.json({ ok: true });
});

app.get('/api/video/:id', async (req, res) => {
  try {
    const videoId = String(req.params.id || '').trim();
    if (!/^[a-zA-Z0-9_-]{11}$/.test(videoId)) {
      return res.status(400).json({ error: 'ID de vídeo inválido' });
    }

    const ctx = await getRequestYT(req);
    const sk = ctx.signedIn ? ctx.sessionId : 'anon';
    const [infoRes, streamsRes, sponsorRes, dislikeRes] = await Promise.allSettled([
      ctx.yt.getInfo(videoId),
      getVideoStreams(videoId, ctx.signedIn ? ctx.yt : null, sk),
      getSponsorSegments(videoId),
      getDislikeCount(videoId)
    ]);

    if (infoRes.status !== 'fulfilled') throw infoRes.reason;

    const info = infoRes.value;
    const basic = info.basic_info || {};
    const streams = streamsRes.status === 'fulfilled'
      ? streamsRes.value
      : { hasHls: false, progressive: null, audio: null, captions: [], basicFallback: {} };
    const fb = streams.basicFallback || {};
    const sponsorSegments = sponsorRes.status === 'fulfilled' ? sponsorRes.value : [];
    const dislikes = dislikeRes.status === 'fulfilled' ? dislikeRes.value : null;

    const title = basic.title || textOf(info.primary_info?.title) || fb.title || 'Vídeo de YouTube';
    const author = basic.author || info.secondary_info?.owner?.author?.name || fb.author || '';
    const channelId = basic.channel_id || info.secondary_info?.owner?.author?.id || fb.channelId || '';
    const duration = basic.duration || fb.duration || 0;
    const viewsNum = basic.view_count || fb.views || 0;
    const description = basic.short_description || textOf(info.secondary_info?.description) || '';
    const avatar = info.secondary_info?.owner?.author?.thumbnails?.[0]?.url || '';
    const subscribers = textOf(info.secondary_info?.owner?.subscriber_count) || '';
    const publishDate = textOf(info.primary_info?.published) || '';
    const isLiked = Boolean(info.is_liked);
    const isSubscribed = Boolean(info.secondary_info?.subscribe_button?.subscribed);

    const related = (info.watch_next_feed || [])
      .map(normalizeVideoItem)
      .filter((v) => v && v.id !== videoId)
      .slice(0, 18);

    const chapters = extractChapters(info, description, duration);
    const sidParam = ctx.signedIn && ctx.sessionId ? `&sid=${encodeURIComponent(ctx.sessionId)}` : '';
    const sidQuery = ctx.signedIn && ctx.sessionId ? `?sid=${encodeURIComponent(ctx.sessionId)}` : '';

    res.json({
      id: videoId,
      title,
      author,
      channelId,
      avatar,
      subscribers,
      views: viewsNum,
      viewsText: formatCount(viewsNum) || textOf(info.primary_info?.view_count?.short_view_count) || '',
      likes: basic.like_count || 0,
      likesText: formatCount(basic.like_count),
      dislikes: dislikes || 0,
      dislikesText: dislikes ? formatCount(dislikes) : '',
      isLiked,
      isSubscribed,
      signedIn: ctx.signedIn,
      duration,
      durationText: formatDuration(duration),
      isLive: Boolean(basic.is_live || streams.isLive),
      publishDate,
      description,
      thumbnail: pickThumb(basic.thumbnail, videoId),
      chapters,
      sponsorSegments,
      related,
      playback: {
        hlsUrl: streams.hasHls ? `/api/hls/${videoId}/master.m3u8${sidQuery}` : null,
        progressiveUrl: streams.progressive ? `/api/stream/${videoId}?mode=video${sidParam}` : null,
        progressiveQuality: streams.progressive?.quality || null,
        audioUrl: streams.audio ? `/api/stream/${videoId}?mode=audio${sidParam}` : null,
        requiresGoogleAuth: !ctx.signedIn && !streams.hasHls && !streams.progressive && !streams.audio,
        captions: streams.captions.map((c) => ({
          lang: c.lang,
          name: c.name,
          url: `/api/caption?t=${c.token}`
        }))
      }
    });
  } catch (err) {
    res.status(500).json({ error: 'No se pudo cargar el vídeo', detail: err.message });
  }
});

app.get('/api/video/:id/comments', async (req, res) => {
  try {
    const videoId = String(req.params.id || '').trim();
    const sort = req.query.sort === 'newest' ? 'NEWEST_FIRST' : 'TOP_COMMENTS';
    const ck = `comments:${videoId}:${sort}`;
    const cached = cacheGet(ck);
    if (cached) return res.json(cached);

    const yt = await getAnonYT();
    const thread = await yt.getComments(videoId, sort);
    const items = (thread.contents || []).map((t) => {
      const c = t.comment;
      if (!c) return null;
      return {
        id: c.comment_id,
        author: c.author?.name || 'Usuario',
        avatar: c.author?.thumbnails?.[0]?.url || '',
        text: textOf(c.content),
        likes: textOf(c.like_count) || '',
        published: textOf(c.published_time) || '',
        replyCount: textOf(c.reply_count) || '',
        isPinned: Boolean(c.is_pinned),
        isHearted: Boolean(c.is_hearted)
      };
    }).filter((c) => c && c.text);

    const payload = {
      total: textOf(thread.header?.comments_count) || String(items.length),
      comments: items
    };
    cacheSet(ck, payload, 5 * 60 * 1000);
    res.json(payload);
  } catch (err) {
    res.json({ total: '0', comments: [], error: err.message });
  }
});

app.post('/api/interact', async (req, res) => {
  try {
    const ctx = await getRequestYT(req);
    if (!ctx.signedIn) {
      return res.status(401).json({ error: 'Conecta tu cuenta de Google para sincronizar esta acción' });
    }
    const { action, videoId, channelId, text, playlistId } = req.body || {};
    if (action === 'like' && videoId) await ctx.yt.interact.like(videoId);
    else if (action === 'dislike' && videoId) await ctx.yt.interact.dislike(videoId);
    else if (action === 'removeRating' && videoId) await ctx.yt.interact.removeRating(videoId);
    else if (action === 'subscribe' && channelId) await ctx.yt.interact.subscribe(channelId);
    else if (action === 'unsubscribe' && channelId) await ctx.yt.interact.unsubscribe(channelId);
    else if (action === 'comment' && videoId && text) await ctx.yt.interact.comment(videoId, text);
    else if (action === 'addToWatchLater' && videoId) await ctx.yt.playlist.addVideos('WL', [videoId]);
    else if (action === 'addToPlaylist' && playlistId && videoId) await ctx.yt.playlist.addVideos(playlistId, [videoId]);
    else return res.status(400).json({ error: 'Acción inválida' });

    res.json({ ok: true });
  } catch (err) {
    res.status(500).json({ error: 'No se pudo completar la acción en YouTube', detail: err.message });
  }
});

// ============================================================================
// FULL CHANNEL PAGES (Videos, Shorts, Live, Playlists)
// ============================================================================
app.get('/api/channel/:id', async (req, res) => {
  try {
    const channelId = String(req.params.id || '').trim();
    const tab = String(req.query.tab || 'videos');
    const ck = `channel:${channelId}:${tab}`;
    const cached = cacheGet(ck);
    if (cached) return res.json(cached);

    const yt = await getAnonYT();
    const channel = await yt.getChannel(channelId);

    let items = [];
    let playlists = [];
    if (tab === 'shorts') {
      try {
        const t = await channel.getShorts();
        items = (t.videos || t.contents || []).map(normalizeVideoItem).filter(Boolean).map((v) => ({ ...v, isShort: true }));
      } catch { items = []; }
    } else if (tab === 'live') {
      try {
        const t = await channel.getLiveStreams();
        items = (t.videos || []).map(normalizeVideoItem).filter(Boolean);
      } catch { items = []; }
    } else if (tab === 'playlists') {
      try {
        const t = await channel.getPlaylists();
        playlists = (t.playlists || []).map((p) => ({
          id: p.id || p.content_id,
          name: textOf(p.title || p.metadata?.title),
          count: textOf(p.video_count),
          thumbnail: pickThumb(p.thumbnails || p.content_image?.primary_thumbnail?.image)
        })).filter((p) => p.id && p.name);
      } catch { playlists = []; }
    } else {
      const t = await channel.getVideos();
      items = (t.videos || []).map(normalizeVideoItem).filter(Boolean);
    }

    const meta = channel.metadata || {};
    const payload = {
      id: channelId,
      name: meta.title || 'Canal',
      description: meta.description || '',
      avatar: pickThumb(meta.avatar || channel.header?.author?.thumbnails),
      banner: pickThumb(channel.header?.banner),
      subscribers: textOf(channel.header?.subscribers) || '',
      tab,
      videos: items.slice(0, 24),
      playlists
    };
    cacheSet(ck, payload, 10 * 60 * 1000);
    res.json(payload);
  } catch (err) {
    res.status(500).json({ error: 'No se pudo cargar el canal', detail: err.message });
  }
});

// ============================================================================
// FAST STREAMING PROXIES (HLS Native HD + Range MP4/M4A + WebVTT)
// ============================================================================
app.get('/api/hls/:id/master.m3u8', async (req, res) => {
  try {
    const videoId = String(req.params.id || '').trim();
    const ctx = await getRequestYT(req);
    const streams = await getVideoStreams(videoId, ctx.signedIn ? ctx.yt : null, ctx.signedIn ? ctx.sessionId : 'anon');
    if (!streams.hlsUrl) return res.status(404).send('HLS no disponible');

    res.setHeader('Content-Type', 'application/vnd.apple.mpegurl; charset=utf-8');
    res.setHeader('Cache-Control', 'no-cache');

    if (streams.cachedMasterM3u8) {
      return res.send(streams.cachedMasterM3u8);
    }

    const upstream = await fetch(streams.hlsUrl, {
      headers: { 'User-Agent': 'com.google.ios.youtube/19.29.1 (iPhone16,2; U; CPU iOS 17_5_1 like Mac OS X;)' }
    });
    if (!upstream.ok) return res.status(upstream.status).send('Error HLS');
    const text = await upstream.text();
    const rewritten = rewriteM3u8(text, streams.hlsUrl);
    streams.cachedMasterM3u8 = rewritten;
    res.send(rewritten);
  } catch (err) {
    res.status(500).send(err.message);
  }
});

app.get('/api/hls-proxy', async (req, res) => {
  try {
    const token = String(req.query.t || '');
    const targetUrl = resolveProxyToken(token);
    if (!targetUrl || !isAllowedHost(targetUrl)) return res.status(403).send('No autorizado');

    const headers = { 'User-Agent': 'com.google.ios.youtube/19.29.1 (iPhone16,2; U; CPU iOS 17_5_1 like Mac OS X;)' };
    if (req.headers.range) headers.Range = req.headers.range;

    const upstream = await fetch(targetUrl, { headers });
    const ct = upstream.headers.get('content-type') || '';

    if (ct.includes('mpegurl') || targetUrl.includes('hls_playlist') || targetUrl.includes('.m3u8')) {
      const text = await upstream.text();
      if (text.trimStart().startsWith('#EXTM3U')) {
        res.status(upstream.status);
        res.setHeader('Content-Type', 'application/vnd.apple.mpegurl; charset=utf-8');
        res.setHeader('Cache-Control', 'no-cache');
        return res.send(rewriteM3u8(text, targetUrl));
      }
      return res.status(upstream.status).send(text);
    }

    res.status(upstream.status);
    for (const h of ['content-type', 'content-length', 'content-range', 'accept-ranges']) {
      const val = upstream.headers.get(h);
      if (val) res.setHeader(h, val);
    }
    res.setHeader('Cache-Control', 'public, max-age=300');

    if (upstream.body) {
      const nodeStream = Readable.fromWeb(upstream.body);
      req.on('close', () => nodeStream.destroy());
      nodeStream.on('error', () => { if (!res.headersSent) res.status(502).end(); else res.end(); });
      nodeStream.pipe(res);
    } else {
      res.end();
    }
  } catch (err) {
    if (!res.headersSent) res.status(502).send(err.message);
  }
});

app.get('/api/stream/:id', async (req, res) => {
  try {
    const videoId = String(req.params.id || '').trim();
    const mode = String(req.query.mode || 'video');
    const ctx = await getRequestYT(req);
    const streams = await getVideoStreams(videoId, ctx.signedIn ? ctx.yt : null, ctx.signedIn ? ctx.sessionId : 'anon');
    const chosen = mode === 'audio' ? (streams.audio || streams.progressive) : (streams.progressive || streams.audio);
    if (!chosen?.url) return res.status(404).json({ error: 'Stream no disponible' });

    const headers = { 'User-Agent': 'com.google.android.youtube/19.29.37 (Linux; U; Android 14) gzip' };
    if (req.headers.range) headers.Range = req.headers.range;

    const upstream = await fetch(chosen.url, { headers });
    if (!upstream.ok && upstream.status !== 206) return res.status(upstream.status).end();

    res.status(upstream.status);
    res.setHeader('Accept-Ranges', 'bytes');
    res.setHeader('Content-Type', upstream.headers.get('content-type') || chosen.mimeType || 'video/mp4');
    if (upstream.headers.get('content-length')) res.setHeader('Content-Length', upstream.headers.get('content-length'));
    if (upstream.headers.get('content-range')) res.setHeader('Content-Range', upstream.headers.get('content-range'));
    res.setHeader('Cache-Control', 'no-store');

    if (upstream.body) {
      const nodeStream = Readable.fromWeb(upstream.body);
      req.on('close', () => nodeStream.destroy());
      nodeStream.on('error', () => { if (!res.headersSent) res.status(502).end(); else res.end(); });
      nodeStream.pipe(res);
    } else {
      res.end();
    }
  } catch (err) {
    if (!res.headersSent) res.status(502).json({ error: err.message });
  }
});

app.get('/api/caption', async (req, res) => {
  try {
    const targetUrl = resolveProxyToken(String(req.query.t || ''));
    if (!targetUrl || !isAllowedHost(targetUrl)) return res.status(403).send('No autorizado');
    const upstream = await fetch(targetUrl);
    res.setHeader('Content-Type', 'text/vtt; charset=utf-8');
    res.send(await upstream.text());
  } catch (err) {
    res.status(500).send(err.message);
  }
});

// SPA fallback
app.get('/{*splat}', (_req, res) => {
  res.sendFile(path.join(__dirname, 'public', 'index.html'));
});

app.listen(PORT, HOST, () => {
  console.log(`\n✦ Lumen activo en http://localhost:${PORT}`);
  const nets = os.networkInterfaces();
  for (const name of Object.keys(nets)) {
    for (const net of nets[name] || []) {
      if (net.family === 'IPv4' && !net.internal) {
        console.log(`  Red local: http://${net.address}:${PORT}`);
      }
    }
  }
});
