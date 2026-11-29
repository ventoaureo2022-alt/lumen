#!/usr/bin/env node
/**
 * LUMEN test fixture generator.
 *
 * Reads the real InnerTube / RSS / HLS captures from CAPTURE_DIR (read-only), trims and
 * sanitizes them, and writes the deterministic fixtures consumed by the host-side Swift
 * test harness into tests/Fixtures/.
 *
 *   node tests/make_fixtures.mjs
 *   CAPTURE_DIR=D:\probe node tests/make_fixtures.mjs
 *
 * Requirements honoured:
 *  - No dependencies (Node >= 18 ESM, node:fs / node:path / node:crypto only).
 *  - Deterministic + idempotent: output is a pure function of the captures (same bytes,
 *    same sha256 on every run).
 *  - Exits non-zero if any fixture fails to build, write, parse or pass its self-check.
 *  - No signed / IP-bound URL is committed: every googlevideo.com host is either dropped
 *    or rewritten to example.invalid, and the player URLs are placeholders.
 *
 * Capture date: 2026-11-29. Source captures: C:\Users\vento\lumen-probe (overridable).
 */
import { existsSync, mkdirSync, readFileSync, statSync, writeFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { dirname, join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = resolve(HERE, '..');
const OUT_DIR = join(HERE, 'Fixtures');
const CAPTURE_DATE = '2026-11-29';
const DEFAULT_CAPTURE_DIR = String.raw`C:\Users\vento\lumen-probe`;
const CAPTURE_DIR = resolve(process.env.CAPTURE_DIR || DEFAULT_CAPTURE_DIR);

/** Keys that are pure YouTube UI noise / tracking / signed-URL helpers (dropped recursively). */
const NOISE_KEYS = new Set([
  'menuRenderer',
  'buttonRenderer',
  'themedPalette',
  'trackingParams',
  'watchEndpointSupportedOnesieConfig', // holds full googlevideo.com signed init URLs
]);
const NOISE_KEY_PREFIXES = ['hotkeyDialog'];

const failures = [];
const results = [];

// ---------------------------------------------------------------------------------------
// generic helpers
// ---------------------------------------------------------------------------------------

function ensure(condition, message) {
  if (!condition) throw new Error(message);
}

function clone(value) {
  return JSON.parse(JSON.stringify(value));
}

function prune(node) {
  if (Array.isArray(node)) return node.map((entry) => prune(entry));
  if (node && typeof node === 'object') {
    const out = {};
    for (const [key, value] of Object.entries(node)) {
      if (NOISE_KEYS.has(key)) continue;
      if (NOISE_KEY_PREFIXES.some((prefix) => key.startsWith(prefix))) continue;
      out[key] = prune(value);
    }
    return out;
  }
  return node;
}

function walk(node, visit, path = 'root') {
  visit(node, path);
  if (Array.isArray(node)) {
    node.forEach((child, index) => walk(child, visit, `${path}[${index}]`));
  } else if (node && typeof node === 'object') {
    for (const [key, child] of Object.entries(node)) walk(child, visit, `${path}.${key}`);
  }
}

function countKeyDeep(node, key) {
  let count = 0;
  walk(node, (current) => {
    if (current && typeof current === 'object' && !Array.isArray(current) && key in current) count += 1;
  });
  return count;
}

function collectStrings(node, matcher, found = []) {
  walk(node, (current) => {
    if (typeof current === 'string' && matcher.test(current)) found.push(current);
  });
  return found;
}

function assertNoSignedUrls(text, name) {
  ensure(!/googlevideo\.com/i.test(text), `${name}: contains googlevideo.com (signed live URL)`);
  ensure(!/signatureCipher/.test(text), `${name}: contains signatureCipher`);
  ensure(!/"cipher"\s*:/.test(text), `${name}: contains cipher`);
}

function assertNoKeyDeep(node, key, scope) {
  walk(node, (current) => {
    ensure(
      !(current && typeof current === 'object' && !Array.isArray(current) && key in current),
      `${scope}: forbidden key "${key}" present`,
    );
  });
}

function readCapture(name) {
  const file = join(CAPTURE_DIR, name);
  ensure(existsSync(file), `missing capture: ${file} (set CAPTURE_DIR)`);
  return readFileSync(file, 'utf8');
}

function readCaptureJson(name) {
  const file = join(CAPTURE_DIR, name);
  const text = readCapture(name);
  try {
    return JSON.parse(text);
  } catch (error) {
    throw new Error(`${name}: invalid JSON capture (${error.message})`);
  }
}

function toJson(value) {
  return `${JSON.stringify(value, null, 2)}\n`;
}

function sha12(text) {
  return createHash('sha256').update(text, 'utf8').digest('hex').slice(0, 12);
}

// ---------------------------------------------------------------------------------------
// player fixtures
// ---------------------------------------------------------------------------------------

const PLACEHOLDER_VIDEO = (itag) => `https://example.invalid/video/${itag}.mp4`;
const PLACEHOLDER_AUDIO = (itag) => `https://example.invalid/audio/${itag}.m4a`;

/** Keep only the fields the Swift LumenFormat parser consumes, in a fixed order. */
function projectFormat(format) {
  const isAudio = typeof format.audioQuality === 'string' || /^audio\//i.test(String(format.mimeType || ''));
  const out = {
    itag: format.itag,
    url: isAudio ? PLACEHOLDER_AUDIO(format.itag) : PLACEHOLDER_VIDEO(format.itag),
  };
  for (const key of ['mimeType', 'bitrate', 'width', 'height', 'contentLength', 'qualityLabel', 'audioQuality', 'fps']) {
    if (format[key] !== undefined) out[key] = format[key];
  }
  return out;
}

function buildPlayerVod() {
  const raw = readCaptureJson('player-ios.json');
  const streaming = raw.streamingData;
  ensure(streaming && Array.isArray(streaming.adaptiveFormats), 'player-ios: streamingData.adaptiveFormats missing');
  ensure(raw.videoDetails && raw.videoDetails.videoId === 'dQw4w9WgXcQ', 'player-ios: unexpected videoId');

  const adaptive = streaming.adaptiveFormats;
  const videoOnly = adaptive.filter((format) => format.height > 0 && !format.audioQuality);
  const avc1 = videoOnly
    .filter((format) => /avc1/i.test(String(format.mimeType || '')))
    .sort((a, b) => b.height - a.height || (b.bitrate || 0) - (a.bitrate || 0));
  const topAvc1 = avc1[0];
  ensure(topAvc1, 'player-ios: no avc1 video-only format');
  ensure(topAvc1.height === 1080, `player-ios: expected 1080p as top avc1, got ${topAvc1.height}p`);
  const avc1_720 = avc1.find((format) => format.height === 720);
  ensure(avc1_720, 'player-ios: no 720p avc1 format');
  const av01 = videoOnly.find((format) => /av01/i.test(String(format.mimeType || '')) && format.height === 1080);
  ensure(av01, 'player-ios: no av01 1080p format');
  const vp9 = videoOnly.find((format) => /vp09/i.test(String(format.mimeType || '')) && format.height === 1080);
  ensure(vp9, 'player-ios: no vp09 1080p format');
  const m4a = adaptive
    .filter((format) => /^audio\/mp4/i.test(String(format.mimeType || '')) && format.audioQuality)
    .sort((a, b) => (b.bitrate || 0) - (a.bitrate || 0))[0];
  ensure(m4a, 'player-ios: no audio/mp4 format');

  const fixture = {
    playabilityStatus: clone(raw.playabilityStatus),
    videoDetails: clone(raw.videoDetails),
    captions: clone(raw.captions),
    // The captured IOS response has no microformat node; the key is kept (empty) because the
    // Swift parser reads microformat.playerMicroformatRenderer.publishDate defensively.
    microformat: clone(raw.microformat || {}),
    streamingData: {
      expiresInSeconds: streaming.expiresInSeconds,
      adaptiveFormats: [topAvc1, avc1_720, av01, vp9, m4a].map(projectFormat),
      hlsManifestUrl: 'https://example.invalid/master.m3u8',
    },
  };

  const formats = fixture.streamingData.adaptiveFormats;
  ensure(formats.length === 5, `player_vod_ios: expected 5 formats, got ${formats.length}`);
  ensure(!('formats' in fixture.streamingData), 'player_vod_ios: unexpected streamingData.formats');
  ensure(formats[0].height === 1080 && /avc1/i.test(formats[0].mimeType), 'player_vod_ios: formats[0] must be avc1 1080p');
  ensure(formats[1].height === 720 && /avc1/i.test(formats[1].mimeType), 'player_vod_ios: formats[1] must be avc1 720p');
  ensure(/av01/i.test(formats[2].mimeType) && formats[2].height === 1080, 'player_vod_ios: formats[2] must be av01 1080p');
  ensure(/vp09/i.test(formats[3].mimeType) && formats[3].height === 1080, 'player_vod_ios: formats[3] must be vp09 1080p');
  ensure(/^audio\/mp4/i.test(formats[4].mimeType) && Boolean(formats[4].audioQuality), 'player_vod_ios: formats[4] must be m4a audio');
  for (const format of formats) {
    ensure(String(format.url).startsWith('https://example.invalid/'), `player_vod_ios: non-placeholder url for itag ${format.itag}`);
    ensure(/codecs="/.test(String(format.mimeType)), `player_vod_ios: itag ${format.itag} mimeType lost its codecs`);
  }
  ensure(fixture.streamingData.hlsManifestUrl === 'https://example.invalid/master.m3u8', 'player_vod_ios: wrong HLS placeholder');
  assertNoKeyDeep(fixture, 'signatureCipher', 'player_vod_ios');
  assertNoKeyDeep(fixture, 'cipher', 'player_vod_ios');

  return {
    name: 'player_vod_ios.json',
    content: toJson(fixture),
    check: `5 formats (avc1 1080p+720p, av01, vp09, m4a); hls placeholder; no cipher`,
    info: { videoId: fixture.videoDetails.videoId, title: fixture.videoDetails.title },
  };
}

function buildPlayerLive() {
  const fixture = {
    playabilityStatus: { status: 'OK' },
    videoDetails: {
      videoId: 't3fvgmDDmdc',
      title: 'LIVE TEST',
      lengthSeconds: '0',
      isLiveContent: true,
      author: 'Test Channel',
      channelId: 'UCtest00000000000000000',
    },
    streamingData: {
      expiresInSeconds: 21600,
      hlsManifestUrl: 'https://example.invalid/live.m3u8',
      adaptiveFormats: [
        {
          itag: 137,
          url: PLACEHOLDER_VIDEO(137),
          mimeType: 'video/mp4; codecs="avc1.640028"',
          bitrate: 4334157,
          width: 1920,
          height: 1080,
          contentLength: '80911999',
          qualityLabel: '1080p',
          fps: 30,
        },
      ],
    },
  };

  ensure(fixture.playabilityStatus.status === 'OK', 'player_live_android: playabilityStatus must be OK');
  ensure(fixture.videoDetails.isLiveContent === true, 'player_live_android: isLiveContent must be true');
  ensure(fixture.videoDetails.lengthSeconds === '0', 'player_live_android: lengthSeconds must be "0"');
  ensure(fixture.streamingData.hlsManifestUrl === 'https://example.invalid/live.m3u8', 'player_live_android: bad HLS url');
  ensure(!('formats' in fixture.streamingData), 'player_live_android: streamingData.formats must be absent');
  ensure(fixture.streamingData.adaptiveFormats.length === 1, 'player_live_android: expected exactly 1 adaptive format');
  ensure(/avc1/i.test(fixture.streamingData.adaptiveFormats[0].mimeType), 'player_live_android: adaptive format must be avc1');
  ensure(String(fixture.streamingData.adaptiveFormats[0].url).startsWith('https://example.invalid/'), 'player_live_android: non-placeholder url');

  return {
    name: 'player_live_android.json',
    content: toJson(fixture),
    check: 'live HLS only; 1 avc1 adaptive; no formats[]',
    info: { videoId: fixture.videoDetails.videoId, title: fixture.videoDetails.title },
  };
}

function buildPlayerNoHls() {
  const fixture = {
    playabilityStatus: { status: 'OK' },
    videoDetails: {
      videoId: '66ZZhoh9Kxg',
      title: 'No HLS: muxed 360p fallback',
      lengthSeconds: '120',
      isLiveContent: false,
      author: 'Test Channel',
      channelId: 'UCtest00000000000000000',
    },
    streamingData: {
      expiresInSeconds: 21540,
      formats: [
        {
          itag: 18,
          url: PLACEHOLDER_VIDEO(18),
          mimeType: 'video/mp4; codecs="avc1.42001E, mp4a.40.2"',
          bitrate: 500000,
          width: 640,
          height: 360,
          contentLength: '1000000',
          qualityLabel: '360p',
          audioQuality: 'AUDIO_QUALITY_LOW',
          fps: 30,
        },
      ],
      adaptiveFormats: [
        {
          itag: 399,
          url: PLACEHOLDER_VIDEO(399),
          mimeType: 'video/mp4; codecs="av01.0.08M.08"',
          bitrate: 1594543,
          width: 1920,
          height: 1080,
          contentLength: '30415996',
          qualityLabel: '1080p',
          fps: 30,
        },
        {
          itag: 248,
          url: PLACEHOLDER_VIDEO(248),
          mimeType: 'video/webm; codecs="vp09.00.40.08"',
          bitrate: 1549172,
          width: 1920,
          height: 1080,
          contentLength: '30846580',
          qualityLabel: '1080p',
          fps: 30,
        },
        {
          itag: 140,
          url: PLACEHOLDER_AUDIO(140),
          mimeType: 'audio/mp4; codecs="mp4a.40.2"',
          bitrate: 130677,
          contentLength: '3449447',
          audioQuality: 'AUDIO_QUALITY_MEDIUM',
        },
      ],
    },
  };

  const { streamingData, videoDetails } = fixture;
  ensure(videoDetails.videoId === '66ZZhoh9Kxg', 'player_no_hls_android: unexpected videoId');
  ensure(!('hlsManifestUrl' in streamingData), 'player_no_hls_android: hlsManifestUrl must be absent');
  ensure(Array.isArray(streamingData.formats) && streamingData.formats.length === 1, 'player_no_hls_android: expected 1 muxed format');
  const muxed = streamingData.formats[0];
  ensure(muxed.height === 360, 'player_no_hls_android: muxed height must be 360');
  ensure(muxed.audioQuality === 'AUDIO_QUALITY_LOW', 'player_no_hls_android: muxed audioQuality must be AUDIO_QUALITY_LOW');
  ensure(/avc1/i.test(muxed.mimeType) && /mp4a/i.test(muxed.mimeType), 'player_no_hls_android: muxed format must be H.264 + AAC');
  const videoOnly = streamingData.adaptiveFormats.filter((format) => format.height > 0);
  ensure(videoOnly.length === 2, `player_no_hls_android: expected 2 video-only adaptive formats, got ${videoOnly.length}`);
  ensure(videoOnly.every((format) => !/avc1/i.test(String(format.mimeType))), 'player_no_hls_android: adaptive video must not be H.264 (forces muxed fallback)');
  ensure(streamingData.adaptiveFormats.some((format) => /^audio\/mp4/i.test(format.mimeType)), 'player_no_hls_android: missing audio/mp4 adaptive format');
  for (const format of [...streamingData.formats, ...streamingData.adaptiveFormats]) {
    ensure(String(format.url).startsWith('https://example.invalid/'), `player_no_hls_android: non-placeholder url for itag ${format.itag}`);
  }

  return {
    name: 'player_no_hls_android.json',
    content: toJson(fixture),
    check: 'muxed 360p H.264+AAC fallback; adaptive av01/vp09 only; no HLS',
    info: { videoId: videoDetails.videoId, title: videoDetails.title },
  };
}

// ---------------------------------------------------------------------------------------
// feed fixtures (search / next / channel share the lockup projection)
// ---------------------------------------------------------------------------------------

function assertVideoRenderer(renderer, scope) {
  ensure(/^[A-Za-z0-9_-]{11}$/.test(String(renderer.videoId || '')), `${scope}: bad videoId`);
  const title = (renderer.title && Array.isArray(renderer.title.runs) ? renderer.title.runs : [])
    .map((run) => String(run.text || ''))
    .join('');
  ensure(title.trim().length > 0, `${scope}: empty title.runs[].text`);
  const owner = renderer.ownerText && Array.isArray(renderer.ownerText.runs) ? renderer.ownerText.runs[0] : null;
  ensure(owner && String(owner.text || '').trim().length > 0, `${scope}: empty ownerText.runs[0].text`);
  const browseId = owner.navigationEndpoint && owner.navigationEndpoint.browseEndpoint
    ? owner.navigationEndpoint.browseEndpoint.browseId
    : '';
  ensure(/^UC[A-Za-z0-9_-]{22}$/.test(String(browseId || '')), `${scope}: bad ownerText.runs[0].navigationEndpoint.browseEndpoint.browseId`);
  for (const field of ['lengthText', 'viewCountText', 'publishedTimeText']) {
    ensure(
      renderer[field] && typeof renderer[field].simpleText === 'string' && renderer[field].simpleText.length > 0,
      `${scope}: missing ${field}.simpleText`,
    );
  }
}

function projectLockup(lockup) {
  const metadata = (lockup.metadata && lockup.metadata.lockupMetadataViewModel) || {};
  const sources = (lockup.contentImage && lockup.contentImage.thumbnailViewModel && lockup.contentImage.thumbnailViewModel.image
    && lockup.contentImage.thumbnailViewModel.image.sources) || [];
  const rows = (metadata.metadata && metadata.metadata.contentMetadataViewModel
    && metadata.metadata.contentMetadataViewModel.metadataRows) || [];
  const watch = lockup.rendererContext && lockup.rendererContext.commandContext
    && lockup.rendererContext.commandContext.onTap && lockup.rendererContext.commandContext.onTap.innertubeCommand
    && lockup.rendererContext.commandContext.onTap.innertubeCommand.watchEndpoint;
  const videoId = watch && watch.videoId;

  ensure(/^[A-Za-z0-9_-]{11}$/.test(String(lockup.contentId || '')), 'lockup: bad contentId');
  ensure(typeof lockup.contentType === 'string' && lockup.contentType.length > 0, 'lockup: missing contentType');
  ensure(metadata.title && typeof metadata.title.content === 'string' && metadata.title.content.length > 0, 'lockup: missing metadata.lockupMetadataViewModel.title.content');
  ensure(/^[A-Za-z0-9_-]{11}$/.test(String(videoId || '')), 'lockup: missing rendererContext.commandContext.onTap.innertubeCommand.watchEndpoint.videoId');
  ensure(sources.length > 0, 'lockup: missing contentImage.thumbnailViewModel.image.sources');

  const out = {
    contentImage: {
      thumbnailViewModel: {
        image: {
          sources: sources.map((source) => ({ url: source.url, width: source.width, height: source.height })),
        },
      },
    },
    metadata: {
      lockupMetadataViewModel: {
        title: { content: metadata.title.content },
      },
    },
    contentId: lockup.contentId,
    contentType: lockup.contentType,
    rendererContext: {
      commandContext: {
        onTap: {
          innertubeCommand: {
            watchEndpoint: { videoId },
          },
        },
      },
    },
  };
  if (rows.length > 0) {
    out.metadata.lockupMetadataViewModel.metadata = {
      contentMetadataViewModel: {
        metadataRows: rows.map((row) => ({
          metadataParts: (row.metadataParts || []).map((part) => {
            const projected = { text: { content: (part.text && part.text.content) || '' } };
            if (part.accessibilityLabel) projected.accessibilityLabel = part.accessibilityLabel;
            return projected;
          }),
        })),
      },
    };
  }
  return { node: out, videoId, title: metadata.title.content };
}

function assertLockupNode(lockup, scope) {
  const meta = lockup.metadata && lockup.metadata.lockupMetadataViewModel;
  ensure(meta && meta.title && meta.title.content, `${scope}: missing lockup title`);
  const sources = lockup.contentImage && lockup.contentImage.thumbnailViewModel
    && lockup.contentImage.thumbnailViewModel.image && lockup.contentImage.thumbnailViewModel.image.sources;
  ensure(Array.isArray(sources) && sources.length > 0, `${scope}: missing thumbnail sources`);
  const videoId = lockup.rendererContext && lockup.rendererContext.commandContext
    && lockup.rendererContext.commandContext.onTap && lockup.rendererContext.commandContext.onTap.innertubeCommand
    && lockup.rendererContext.commandContext.onTap.innertubeCommand.watchEndpoint
    && lockup.rendererContext.commandContext.onTap.innertubeCommand.watchEndpoint.videoId;
  ensure(/^[A-Za-z0-9_-]{11}$/.test(String(videoId || '')), `${scope}: missing watchEndpoint.videoId`);
}

function buildSearch() {
  const raw = readCaptureJson('search-web.json');
  const sections = raw.contents
    && raw.contents.twoColumnSearchResultsRenderer
    && raw.contents.twoColumnSearchResultsRenderer.primaryContents
    && raw.contents.twoColumnSearchResultsRenderer.primaryContents.sectionListRenderer
    && raw.contents.twoColumnSearchResultsRenderer.primaryContents.sectionListRenderer.contents;
  ensure(Array.isArray(sections) && sections.length > 0, 'search-web: sectionListRenderer.contents missing');

  const itemSection = sections.find((section) => section && section.itemSectionRenderer);
  ensure(itemSection, 'search-web: itemSectionRenderer section missing');
  const continuationSection = sections.find((section) => section && section.continuationItemRenderer);

  const keptItems = [];
  const keptVideos = [];
  const skippedVideos = [];
  let videoCount = 0;
  let shortsCount = 0;

  for (const item of itemSection.itemSectionRenderer.contents || []) {
    if (item.videoRenderer) {
      if (videoCount >= 6) continue;
      const renderer = prune(item.videoRenderer);
      // The fixture contract requires ownerText.runs[0].navigationEndpoint.browseEndpoint.browseId.
      // One real result ("FailArmy and 3 more") links to a collaborators dialog instead, so it is
      // skipped in favour of later results that carry a real channel browseId.
      try {
        assertVideoRenderer(renderer, `search-web videoRenderer ${renderer.videoId}`);
      } catch (error) {
        skippedVideos.push(`${renderer.videoId} (${error.message})`);
        continue;
      }
      keptVideos.push({
        videoId: renderer.videoId,
        title: renderer.title.runs.map((run) => String(run.text || '')).join(''),
      });
      keptItems.push({ videoRenderer: renderer });
      videoCount += 1;
      continue;
    }
    if (item.gridShelfViewModel && shortsCount < 2) {
      const shelf = prune(item.gridShelfViewModel);
      const remaining = 2 - shortsCount;
      const shorts = (shelf.contents || [])
        .filter((entry) => entry && entry.shortsLockupViewModel)
        .slice(0, remaining)
        .map((entry) => ({ shortsLockupViewModel: entry.shortsLockupViewModel }));
      shortsCount += shorts.length;
      keptItems.push({ gridShelfViewModel: { ...shelf, contents: shorts } });
    }
  }

  ensure(videoCount === 6, `search-web: expected 6 videoRenderer, kept ${videoCount}`);
  ensure(shortsCount === 2, `search-web: expected 2 shortsLockupViewModel, kept ${shortsCount}`);

  const trimmed = {
    responseContext: prune(raw.responseContext),
    estimatedResults: raw.estimatedResults,
    contents: {
      twoColumnSearchResultsRenderer: {
        primaryContents: {
          sectionListRenderer: {
            contents: [
              { itemSectionRenderer: { contents: keptItems } },
              ...(continuationSection ? [prune(continuationSection)] : []),
            ],
          },
        },
      },
    },
    targetId: raw.targetId,
  };

  ensure(countKeyDeep(trimmed, 'videoRenderer') === 6, 'search-web: videoRenderer count exceeds 6');
  ensure(countKeyDeep(trimmed, 'shortsLockupViewModel') === 2, 'search-web: shortsLockupViewModel count is not 2');

  return {
    name: 'search_web.json',
    content: toJson(trimmed),
    check: '6 videoRenderer + 2 shortsLockupViewModel; continuation kept',
    info: { videos: keptVideos, skipped: skippedVideos },
  };
}

function buildNext() {
  const raw = readCaptureJson('next-WEB.json');
  const contents = raw.contents && raw.contents.twoColumnWatchNextResults;
  const resultsArray = contents && contents.secondaryResults && contents.secondaryResults.secondaryResults
    && contents.secondaryResults.secondaryResults.results;
  ensure(Array.isArray(resultsArray) && resultsArray.length > 0, 'next-WEB: secondaryResults.results missing');

  const keptItems = [];
  const keptLockups = [];
  let lockupCount = 0;
  let continuation = null;
  for (const entry of resultsArray) {
    if (entry.lockupViewModel && lockupCount < 5) {
      const projected = projectLockup(entry.lockupViewModel);
      assertLockupNode(projected.node, `next-web lockup ${lockupCount}`);
      keptItems.push({ lockupViewModel: projected.node });
      keptLockups.push({ videoId: projected.videoId, title: projected.title });
      lockupCount += 1;
    } else if (entry.continuationItemRenderer) {
      continuation = prune(entry.continuationItemRenderer);
    }
  }
  ensure(lockupCount === 5, `next-web: expected 5 lockupViewModel, kept ${lockupCount}`);
  ensure(continuation, 'next-web: continuationItemRenderer missing');
  keptItems.push({ continuationItemRenderer: continuation });

  const trimmed = {
    responseContext: prune(raw.responseContext),
    contents: {
      twoColumnWatchNextResults: {
        secondaryResults: {
          secondaryResults: {
            results: keptItems,
            targetId: contents.secondaryResults.secondaryResults.targetId,
          },
        },
      },
    },
    currentVideoEndpoint: prune(raw.currentVideoEndpoint),
    microformat: prune(raw.microformat),
  };

  ensure(countKeyDeep(trimmed, 'lockupViewModel') === 5, 'next-web: lockupViewModel count exceeds 5');
  ensure(countKeyDeep(trimmed, 'continuationCommand') === 1, 'next-web: expected exactly 1 continuationCommand token');

  return {
    name: 'next_web.json',
    content: toJson(trimmed),
    check: '5 lockupViewModel + 1 continuation token',
    info: { lockups: keptLockups },
  };
}

function buildChannel() {
  const raw = readCaptureJson('channel.json');
  const tabs = raw.contents && raw.contents.twoColumnBrowseResultsRenderer && raw.contents.twoColumnBrowseResultsRenderer.tabs;
  ensure(Array.isArray(tabs) && tabs.length > 0, 'channel: tabs missing');
  const tab = tabs[0].tabRenderer;
  ensure(tab && tab.content && tab.content.sectionListRenderer, 'channel: tabs[0].tabRenderer.content.sectionListRenderer missing');

  const sections = tab.content.sectionListRenderer.contents;
  const videosSection = sections.find(
    (section) => section
      && section.itemSectionRenderer
      && (section.itemSectionRenderer.contents || []).some((entry) => entry && entry.shelfRenderer && entry.shelfRenderer.content
        && entry.shelfRenderer.content.horizontalListRenderer),
  );
  ensure(videosSection, 'channel: no shelf with horizontalListRenderer');

  const shelf = videosSection.itemSectionRenderer.contents.find((entry) => entry && entry.shelfRenderer).shelfRenderer;
  ensure(shelf && shelf.title && Array.isArray(shelf.title.runs) && shelf.title.runs.length > 0, 'channel: Videos shelf title missing');

  const items = shelf.content.horizontalListRenderer.items || [];
  const lockups = items
    .map((entry) => entry && entry.lockupViewModel)
    .filter(Boolean)
    .slice(0, 5);
  ensure(lockups.length === 5, `channel: expected 5 lockupViewModel in Videos shelf, got ${lockups.length}`);

  const keptLockups = [];
  const keptItems = lockups.map((lockup, index) => {
    const projected = projectLockup(lockup);
    assertLockupNode(projected.node, `channel lockup ${index}`);
    keptLockups.push({ videoId: projected.videoId, title: projected.title });
    return { lockupViewModel: projected.node };
  });

  const trimmed = {
    responseContext: prune(raw.responseContext),
    contents: {
      twoColumnBrowseResultsRenderer: {
        tabs: [
          {
            tabRenderer: {
              title: tab.title,
              selected: tab.selected,
              content: {
                sectionListRenderer: {
                  contents: [
                    {
                      itemSectionRenderer: {
                        contents: [
                          {
                            shelfRenderer: {
                              title: prune(shelf.title),
                              content: { horizontalListRenderer: { items: keptItems } },
                            },
                          },
                        ],
                      },
                    },
                  ],
                },
              },
            },
          },
        ],
      },
    },
    metadata: prune(raw.metadata),
  };

  ensure(countKeyDeep(trimmed, 'lockupViewModel') === 5, 'channel: lockupViewModel count exceeds 5');

  return {
    name: 'channel_videos.json',
    content: toJson(trimmed),
    check: '5 lockupViewModel from "Videos" shelf + channel metadata',
    info: { lockups: keptLockups },
  };
}

// ---------------------------------------------------------------------------------------
// RSS + HLS
// ---------------------------------------------------------------------------------------

function checkXmlWellFormed(text, scope) {
  const stack = [];
  const tagPattern = /<[^>]+>/g;
  let match;
  while ((match = tagPattern.exec(text)) !== null) {
    const tag = match[0];
    if (tag.startsWith('<?') || tag.startsWith('<!')) continue;
    const nameMatch = /^<\/?([A-Za-z_][\w:.-]*)/.exec(tag);
    ensure(nameMatch, `${scope}: malformed tag at index ${match.index}`);
    const name = nameMatch[1];
    if (tag.startsWith('</')) {
      const open = stack.pop();
      ensure(open === name, `${scope}: mismatched close </${name}> (open <${open}>)`);
    } else if (!tag.endsWith('/>')) {
      stack.push(name);
    }
  }
  ensure(stack.length === 0, `${scope}: unclosed tags: ${stack.join(', ')}`);
}

function buildRss() {
  const raw = readCapture('rss.xml');
  const entries = raw.match(/<entry>[\s\S]*?<\/entry>/g) || [];
  ensure(entries.length === 15, `rss: expected 15 captured entries, got ${entries.length}`);
  const firstEntry = raw.indexOf('<entry>');
  ensure(firstEntry > 0, 'rss: no <entry> element');
  const head = raw.slice(0, firstEntry);
  const kept = entries.slice(0, 5);
  const content = `${head}${kept.join('\n ')}\n</feed>\n`;

  ensure((content.match(/<entry>/g) || []).length === 5, 'rss: fixture must contain 5 entries');
  ensure((content.match(/<\/entry>/g) || []).length === 5, 'rss: entry close count mismatch');
  ensure(content.startsWith('<?xml version="1.0" encoding="UTF-8"?>'), 'rss: missing XML declaration');
  ensure(content.includes('<feed '), 'rss: missing <feed> header');
  ensure(content.includes('<yt:channelId>'), 'rss: missing yt:channelId');
  ensure(content.includes('<title>'), 'rss: missing title');
  ensure(content.includes('<published>'), 'rss: missing published');
  for (const entry of kept) {
    for (const tag of ['<id>', '<yt:videoId>', '<title>', '<link ', '<media:group>', '<media:statistics ']) {
      ensure(entry.includes(tag), `rss: kept entry missing ${tag}`);
    }
  }
  checkXmlWellFormed(content, 'rss_channel');

  return {
    name: 'rss_channel.xml',
    content,
    check: '5 entries; feed header kept; well-formed XML',
    info: {
      channelId: (content.match(/<yt:channelId>([^<]+)<\/yt:channelId>/) || [])[1],
      videoIds: kept
        .map((entry) => (entry.match(/<yt:videoId>([^<]+)<\/yt:videoId>/) || [])[1])
        .filter(Boolean),
    },
  };
}

function buildHls() {
  const raw = readCapture('hls_master.m3u8');
  // The captured master points every URI at signed, IP-bound manifest/chunk hosts. The spec
  // requires the playlist verbatim but also forbids committing googlevideo.com URLs, so the
  // host and the client IP are rewritten to non-routable placeholders; every other byte stays.
  const content = raw
    .replaceAll('googlevideo.com', 'example.invalid')
    .replaceAll('213.94.47.208', '203.0.113.1');

  const lines = content.split('\n');
  const streamInf = lines.filter((line) => line.startsWith('#EXT-X-STREAM-INF:'));
  const avc1Lines = lines.filter((line) => line.includes('CODECS=') && line.includes('avc1'));
  const vp09Lines = lines.filter((line) => line.includes('CODECS=') && line.includes('vp09'));
  const mediaCount = lines.filter((line) => line.startsWith('#EXT-X-MEDIA:')).length;

  ensure(content.startsWith('#EXTM3U'), 'hls: missing #EXTM3U');
  ensure(streamInf.length === 17, `hls: expected 17 variants, got ${streamInf.length}`);
  ensure(avc1Lines.length >= 5, `hls: expected >=5 avc1 variants, got ${avc1Lines.length}`);
  ensure(vp09Lines.length >= 5, `hls: expected >=5 vp09 variants, got ${vp09Lines.length}`);
  ensure(mediaCount === 7, `hls: expected 7 EXT-X-MEDIA renditions, got ${mediaCount}`);
  ensure(!/googlevideo/i.test(content), 'hls: googlevideo host still present');

  return {
    name: 'hls_master.m3u8',
    content,
    check: `${streamInf.length} variants (avc1=${avc1Lines.length}, vp09=${vp09Lines.length}); ${mediaCount} EXT-X-MEDIA`,
    info: { mediaCount },
  };
}

// ---------------------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------------------

function safeBuild(builder) {
  let name = builder.name || 'fixture';
  try {
    const result = builder();
    name = result.name;
    ensure(typeof result.content === 'string' && result.content.length > 0, `${name}: empty content`);
    assertNoSignedUrls(result.content, name);
    return result;
  } catch (error) {
    failures.push({ name, message: error && error.message ? error.message : String(error) });
    return null;
  }
}

function verifyWritten(result) {
  const outPath = join(OUT_DIR, result.name);
  try {
    ensure(existsSync(outPath), `${result.name}: file was not written`);
    const onDisk = readFileSync(outPath, 'utf8');
    ensure(onDisk === result.content, `${result.name}: on-disk content differs from generated content`);
    const bytes = statSync(outPath).size;
    if (result.name.endsWith('.json')) {
      JSON.parse(onDisk);
    } else if (result.name.endsWith('.xml')) {
      checkXmlWellFormed(onDisk, result.name);
    }
    return bytes;
  } catch (error) {
    failures.push({ name: result.name, message: `verification: ${error.message}` });
    return 0;
  }
}

function pad(text, width) {
  return text + ' '.repeat(Math.max(0, width - text.length));
}

function main() {
  console.log(`LUMEN fixtures generator (capture date ${CAPTURE_DATE})`);
  console.log(`  captures: ${CAPTURE_DIR}`);
  console.log(`  output:   ${OUT_DIR}`);
  console.log('');

  mkdirSync(OUT_DIR, { recursive: true });

  const builders = [
    buildPlayerVod,
    buildPlayerLive,
    buildPlayerNoHls,
    buildSearch,
    buildNext,
    buildChannel,
    buildRss,
    buildHls,
  ];

  const built = [];
  for (const builder of builders) {
    const result = safeBuild(builder);
    if (!result) continue;
    try {
      const outPath = join(OUT_DIR, result.name);
      writeFileSync(outPath, result.content, 'utf8');
      built.push(result);
    } catch (error) {
      failures.push({ name: result.name, message: `write: ${error.message}` });
    }
  }

  for (const result of built) {
    const bytes = verifyWritten(result);
    if (bytes > 0) {
      results.push({
        ...result,
        bytes,
        sha: sha12(result.content),
        path: relative(REPO_ROOT, join(OUT_DIR, result.name)).replaceAll('\\', '/'),
      });
    }
  }

  const nameWidth = Math.max('fixture'.length, ...results.map((row) => row.path.length));
  const checkWidth = Math.max('self-check'.length, ...results.map((row) => row.check.length));
  console.log(`${pad('fixture', nameWidth)}  ${pad('bytes', 7)}  ${pad('sha256/12', 11)}  ${pad('self-check', checkWidth)}`);
  console.log(`${'-'.repeat(nameWidth)}  ${'-'.repeat(7)}  ${'-'.repeat(11)}  ${'-'.repeat(checkWidth)}`);
  for (const row of results) {
    console.log(`${pad(row.path, nameWidth)}  ${pad(String(row.bytes), 7)}  ${pad(row.sha, 11)}  ${row.check}`);
  }

  const detailed = results.filter((row) => row.info && (row.info.videos || row.info.lockups));
  if (detailed.length > 0) {
    console.log('');
    console.log('Kept feed items:');
    for (const row of detailed) {
      for (const video of row.info.videos || []) {
        console.log(`  ${row.name}.videoRenderer  ${video.videoId}  ${video.title}`);
      }
      for (const lockup of row.info.lockups || []) {
        console.log(`  ${row.name}.lockupViewModel  ${lockup.videoId}  ${lockup.title}`);
      }
      for (const skipped of row.info.skipped || []) {
        console.log(`  ${row.name}.skipped  ${skipped}`);
      }
    }
  }

  console.log('');
  if (failures.length > 0) {
    console.error(`FAILED: ${failures.length} problem(s)`);
    for (const failure of failures) console.error(`  - ${failure.name}: ${failure.message}`);
    process.exitCode = 1;
    return;
  }
  console.log(`OK: ${results.length} fixtures written, verified and idempotent (sha256 prefixes above)`);
}

main();
