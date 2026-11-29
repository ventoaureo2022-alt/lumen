import Foundation

enum AdBlockEngine {
    /// WebKit-native content blocker rules for the Browse/Detail WebView (zero JS overhead).
    static let contentBlockerJSON: String = """
    [
      { "trigger": { "url-filter": ".*doubleclick\\\\.net.*" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": ".*googlesyndication\\\\.com.*" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": ".*googleadservices\\\\.com.*" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": ".*adservice\\\\.google\\\\..*" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": ".*google-analytics\\\\.com.*" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": ".*googletagmanager\\\\.com.*" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": ".*youtube\\\\.com/pagead/.*" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": ".*youtube\\\\.com/api/stats/ads.*" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": ".*youtube\\\\.com/get_midroll_.*" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": ".*youtube\\\\.com/pcs/activeview.*" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": ".*youtube\\\\.com/youtubei/v1/log_event.*" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": ".*play\\\\.google\\\\.com/log.*" }, "action": { "type": "block" } }
    ]
    """

    static func buildInjectionScript(
        adBlockEnabled: Bool,
        backgroundAudioEnabled: Bool,
        preferredQuality: LumenQuality = .p720
    ) -> String {
        let adFlag = adBlockEnabled ? "true" : "false"
        let bgFlag = backgroundAudioEnabled ? "true" : "false"
        let qRaw = preferredQuality.rawValue

        return """
        (function() {
          if (window.__lumenInjected) return;
          const host = (location.hostname || '').toLowerCase();
          if (!/(^|\\.)youtube\\.com$/.test(host) || host.startsWith('consent.')) return;
          window.__lumenInjected = true;

          const QUALITY_MAP = {
            '360p':  { token: 'medium',  height: 360 },
            '480p':  { token: 'large',   height: 480 },
            '720p':  { token: 'hd720',   height: 720 },
            '1080p': { token: 'hd1080',  height: 1080 }
          };

          window.__lumenConfig = {
            adBlock: \(adFlag),
            bgAudio: \(bgFlag),
            preferredQuality: '\(qRaw)',
            nativePlayerActive: false,
            nativeAudioBlocking: false,
            isShorts: false
          };

          let shortsRafId = 0;

          function send(payload) {
            try { window.webkit.messageHandlers.lumenBridge.postMessage(payload); } catch (e) {}
          }

          // 1. Preconnect / DNS-prefetch critical origins
          function injectResourceHints() {
            const head = document.head || document.documentElement;
            if (!head || document.getElementById('lumen-hints')) return;
            const frag = document.createDocumentFragment();
            const marker = document.createElement('meta');
            marker.id = 'lumen-hints';
            frag.appendChild(marker);
            for (const href of ['https://i.ytimg.com', 'https://www.youtube-nocookie.com', 'https://www.youtube.com', 'https://sponsor.ajay.app']) {
              const p = document.createElement('link');
              p.rel = 'preconnect'; p.href = href; p.crossOrigin = 'anonymous';
              frag.appendChild(p);
              const d = document.createElement('link');
              d.rel = 'dns-prefetch'; d.href = href;
              frag.appendChild(d);
            }
            head.appendChild(frag);
          }

          // 2. Persist preferred quality for Shorts WebView playback
          function persistQualityStorage(qRaw) {
            try {
              const qInfo = QUALITY_MAP[qRaw] || QUALITY_MAP['720p'];
              localStorage.setItem('yt-player-quality', JSON.stringify({
                data: JSON.stringify({ quality: qInfo.height, previousQuality: qInfo.height }),
                expiration: Date.now() + 30 * 24 * 3600 * 1000,
                creation: Date.now()
              }));
            } catch (e) {}
          }
          persistQualityStorage(window.__lumenConfig.preferredQuality);

          function applyWebQuality(qRaw) {
            const key = qRaw || window.__lumenConfig.preferredQuality || '720p';
            persistQualityStorage(key);
            if (window.__lumenConfig.nativePlayerActive && !window.__lumenConfig.isShorts) return;
            try {
              const mp = document.getElementById('movie_player') || document.querySelector('.html5-video-player');
              if (!mp) return;
              const token = (QUALITY_MAP[key] || QUALITY_MAP['720p']).token;
              if (typeof mp.setPlaybackQualityRange === 'function') mp.setPlaybackQualityRange(token, token);
              if (typeof mp.setPlaybackQuality === 'function') mp.setPlaybackQuality(token);
            } catch (e) {}
          }

          window.__lumenSetPreferredQuality = function(qRaw) {
            window.__lumenConfig.preferredQuality = qRaw || '720p';
            applyWebQuality(window.__lumenConfig.preferredQuality);
          };

          // 3. Background visibility protection
          try {
            const realHiddenDesc = Object.getOwnPropertyDescriptor(Document.prototype, 'hidden');
            const realVisDesc = Object.getOwnPropertyDescriptor(Document.prototype, 'visibilityState');
            Object.defineProperty(document, 'hidden', { configurable: true, get: () => {
              if (window.__lumenConfig.bgAudio || !realHiddenDesc || !realHiddenDesc.get) return false;
              return realHiddenDesc.get.call(document);
            } });
            Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => {
              if (window.__lumenConfig.bgAudio || !realVisDesc || !realVisDesc.get) return 'visible';
              return realVisDesc.get.call(document);
            } });
            document.addEventListener('visibilitychange', e => {
              if (window.__lumenConfig.bgAudio) e.stopImmediatePropagation();
            }, true);
            window.addEventListener('pagehide', e => {
              if (window.__lumenConfig.bgAudio) e.stopImmediatePropagation();
            }, true);
          } catch (e) {}

          // 4. Ad stripping & video/channel metadata extraction (feeds LumenLocalStore without Google OAuth!)
          function emitMetadataFromJSON(json) {
            try {
              if (!json || typeof json !== 'object') return;
              const vd = json.videoDetails;
              if (vd && vd.videoId) {
                send({
                  type: 'videoMetadata',
                  videoId: vd.videoId,
                  title: vd.title || '',
                  channelName: vd.author || '',
                  channelId: vd.channelId || '',
                  channelHandle: '',
                  avatarURL: ''
                });
              }
            } catch (e) {}
          }

          function stripAds(obj) {
            if (!obj || typeof obj !== 'object') return false;
            let mutated = false;
            for (const k of ['adPlacements', 'playerAds', 'adSlots', 'adBreakHeartbeatParams']) {
              if (k in obj) { delete obj[k]; mutated = true; }
            }
            return mutated;
          }

          const origFetch = window.fetch;
          window.fetch = async function(input, init) {
            const url = typeof input === 'string' ? input : (input && input.url ? input.url : '');
            const resp = await origFetch.apply(this, arguments);
            if (!url.includes('/youtubei/v1/player') && !url.includes('/youtubei/v1/reel/reel_item_watch')) return resp;
            try {
              const json = await resp.clone().json();
              const playerObj = (json && json.playerResponse && typeof json.playerResponse === 'object') ? json.playerResponse : json;
              emitMetadataFromJSON(playerObj);
              if (window.__lumenConfig.adBlock) {
                const mutatedPlayer = stripAds(playerObj);
                const mutatedRoot = (playerObj !== json) ? stripAds(json) : false;
                if (mutatedPlayer || mutatedRoot) {
                  const headers = new Headers(resp.headers);
                  headers.delete('content-length');
                  return new Response(JSON.stringify(json), { status: resp.status, statusText: resp.statusText, headers });
                }
              }
            } catch (e) {}
            return resp;
          };

          // Parses 90, 90s, 1m30s, 1h2m3s (YouTube timestamp formats). Returns null when invalid.
          function parseTimestamp(raw) {
            const s = String(raw || '').trim();
            if (!s) return null;
            if (/^\\d+$/.test(s)) return parseInt(s, 10);
            const m = s.match(/^(?:(\\d+)h)?(?:(\\d+)m)?(?:(\\d+)s?)?$/i);
            if (!m || (!m[1] && !m[2] && !m[3])) return null;
            return (parseInt(m[1] || '0', 10) * 3600) + (parseInt(m[2] || '0', 10) * 60) + parseInt(m[3] || '0', 10);
          }

          // Channel id fallback chain when the DOM link only exposes /@handle.
          function resolveChannelId() {
            try {
              const curVid = new URL(location.href).searchParams.get('v');
              const pr = window.ytInitialPlayerResponse;
              const vd = pr && pr.videoDetails;
              if (vd && vd.channelId && /^UC/.test(vd.channelId) && (!curVid || vd.videoId === curVid)) return vd.channelId;
              const idata = window.ytInitialData;
              const ext = idata && idata.metadata && idata.metadata.channelMetadataRenderer && idata.metadata.channelMetadataRenderer.externalId;
              if (ext && /^UC/.test(ext)) return ext;
              const mt = document.querySelector('meta[itemprop="channelId"], meta[itemprop="identifier"]');
              const mc = mt && mt.getAttribute('content');
              if (mc && /^UC[a-zA-Z0-9_-]+$/.test(mc)) return mc;
              const canon = document.querySelector('link[rel="canonical"]');
              const cm = canon && (canon.getAttribute('href') || '').match(/\\/channel\\/(UC[a-zA-Z0-9_-]+)/);
              if (cm) return cm[1];
            } catch (e) {}
            return '';
          }

          function extractWatchPageMetadata(vid) {
            try {
              if (window.ytInitialPlayerResponse && window.ytInitialPlayerResponse.videoDetails) {
                emitMetadataFromJSON(window.ytInitialPlayerResponse);
              }
              const titleEl = document.querySelector('h2.ytVideoMetadataViewModelTitle, ytm-slim-video-information-renderer h2, .slim-video-information-title');
              const ownerLink = document.querySelector('ytm-slim-owner-renderer a[href*="/channel/"], ytm-slim-owner-renderer a[href*="/@"], a[href^="/channel/UC"], a[href^="/@"]');
              const ownerNameEl = document.querySelector('ytm-slim-owner-renderer .slim-owner-channel-name, .ytChannelThumbnailViewModelHost + div, ytm-slim-owner-renderer h3');
              const avatarEl = document.querySelector('ytm-slim-owner-renderer img, .slim-owner-profile-icon img');

              let channelId = '';
              let channelHandle = '';
              if (ownerLink) {
                const href = ownerLink.getAttribute('href') || '';
                const cidMatch = href.match(/\\/channel\\/(UC[a-zA-Z0-9_-]+)/);
                if (cidMatch) channelId = cidMatch[1];
                const handleMatch = href.match(/\\/(@[a-zA-Z0-9._-]+)/);
                if (handleMatch) channelHandle = handleMatch[1];
              }
              if (!channelId) channelId = resolveChannelId();
              send({
                type: 'videoMetadata',
                videoId: vid,
                title: titleEl ? (titleEl.textContent || '').trim() : '',
                channelName: ownerNameEl ? (ownerNameEl.textContent || '').trim() : '',
                channelId: channelId,
                channelHandle: channelHandle,
                avatarURL: avatarEl ? (avatarEl.getAttribute('src') || '') : ''
              });
            } catch (e) {}
          }

          // 5. Clean Lumen Master CSS (Obsidian #08090E, Zero YouTube Branding, Full Comments, Non-Floating Filter Chips)
          function injectCSS() {
            if (document.getElementById('lumen-style')) return;
            const style = document.createElement('style');
            style.id = 'lumen-style';
            style.textContent = `
              :root {
                color-scheme: dark !important;
                --lumen-bg: #08090e;
                --lumen-surface: #0e1018;
                --lumen-safe-bottom: env(safe-area-inset-bottom, 0px);
                --lumen-dock-inset: 92px;
              }

              html, body, ytm-app, #app, .page-container {
                background-color: #08090e !important;
                color: #f4f6fb;
                -webkit-text-size-adjust: 100% !important;
                overflow-x: hidden !important;
              }

              /* Zero YouTube visual branding (replaced by native SwiftUI Lumen Liquid Glass UI) */
              ytm-mobile-topbar-renderer,
              #header-bar,
              .mobile-topbar-header,
              .mobile-topbar-header-background,
              ytm-home-logo,
              #home-icon,
              ytm-topbar-logo-renderer,
              ytm-pivot-bar-renderer,
              .pivot-bar-placeholder,
              .yt-spec-icon-shape svg[viewBox="0 0 90 20"],
              ytm-browse .search-bar-logo,
              ytm-browse [aria-label="YouTube"],
              ytm-browse [aria-label*="YouTube Premium"] {
                display: none !important;
                height: 0 !important;
                min-height: 0 !important;
                max-height: 0 !important;
                margin: 0 !important;
                padding: 0 !important;
                overflow: hidden !important;
                visibility: hidden !important;
                pointer-events: none !important;
              }

              ytm-app, ytm-app#app, .page-container, ytm-browse {
                padding-top: 0 !important;
                margin-top: 0 !important;
              }

              ytm-browse ytm-feed-filter-chip-bar-renderer,
              ytm-browse .feed-filter-chip-bar-renderer,
              ytm-browse .chip-bar-container {
                top: 0 !important;
                background: rgba(8, 9, 14, 0.97) !important;
              }

              /* Bottom clearance so feed cards never clip behind Liquid Glass Dock / Mini-player */
              html:not(.lumen-shorts-route):not(.lumen-native-active) ytm-browse,
              html:not(.lumen-shorts-route):not(.lumen-native-active) ytm-search,
              html:not(.lumen-shorts-route):not(.lumen-native-active) .page-container {
                padding-bottom: calc(var(--lumen-dock-inset, 92px) + 18px) !important;
                box-sizing: border-box !important;
              }

              .media-item-thumbnail-container,
              ytm-thumbnail-cover,
              .video-thumbnail-container-large {
                border-radius: 14px !important;
                overflow: hidden !important;
              }

              /* WatchPage: collapse web player completely when LumenPlayerView owns playback */
              html.lumen-native-active #player-container-id,
              html.lumen-native-active .player-container,
              html.lumen-native-active .player-size,
              html.lumen-native-active .player-placeholder,
              html.lumen-native-active ytm-player-microformat-renderer,
              html.lumen-watch-route.lumen-audio-blocking #player-container-id,
              html.lumen-watch-route.lumen-audio-blocking .player-placeholder {
                display: none !important;
                height: 0 !important;
                min-height: 0 !important;
                max-height: 0 !important;
                margin: 0 !important;
                padding: 0 !important;
              }

              html.lumen-native-active ytm-app,
              html.lumen-native-active #app,
              html.lumen-native-active .page-container,
              html.lumen-native-active ytm-watch,
              html.lumen-native-active .watch-below-the-player {
                padding-top: 0 !important;
                margin-top: 0 !important;
                top: 0 !important;
              }

              html.lumen-native-active ytm-watch {
                padding-bottom: calc(28px + var(--lumen-safe-bottom, 0px)) !important;
                box-sizing: border-box !important;
              }

              /* Full unclipped comments & engagement panels flush below inline 16:9 player */
              html.lumen-native-active ytm-engagement-panel,
              html.lumen-native-active panel-container > ytm-engagement-panel {
                position: fixed !important;
                inset: 0 !important;
                height: 100% !important;
                max-height: 100% !important;
                z-index: 80 !important;
                margin: 0 !important;
                transform: none !important;
              }

              html.lumen-native-active ytm-engagement-panel ytm-engagement-panel-section-list-renderer,
              html.lumen-native-active ytm-engagement-panel .engagement-panel-section-list-background,
              html.lumen-native-active ytm-engagement-panel .engagement-panel-container {
                height: 100% !important;
                max-height: 100% !important;
                display: flex !important;
                flex-direction: column !important;
                background-color: #0b0d14 !important;
                border-radius: 0 !important;
              }

              html.lumen-native-active ytm-engagement-panel .engagement-panel-section-list-header-wrapper {
                flex: 0 0 auto !important;
                background-color: #0b0d14 !important;
              }

              html.lumen-native-active ytm-engagement-panel .engagement-panel-content-wrapper {
                flex: 1 1 auto !important;
                min-height: 0 !important;
                height: auto !important;
                max-height: none !important;
                overflow-y: auto !important;
                -webkit-overflow-scrolling: touch !important;
                padding-bottom: calc(32px + var(--lumen-safe-bottom, 0px)) !important;
                box-sizing: border-box !important;
              }

              html.lumen-native-active ytm-engagement-panel ytw-scrim,
              html.lumen-native-active .ytWebScrimHostEngagementPanel {
                top: 0 !important;
                height: 100% !important;
              }

              /* Keep related category chips strictly in normal scroll flow (NEVER float over thumbnails!) */
              html.lumen-watch-route ytm-feed-filter-chip-bar-renderer,
              html.lumen-watch-route ytm-related-chip-cloud-renderer,
              html.lumen-watch-route ytm-chip-cloud-renderer,
              html.lumen-watch-route yt-chip-cloud-renderer,
              html.lumen-watch-route yt-chip-bar-view-model,
              html.lumen-watch-route chip-bar-view-model,
              html.lumen-watch-route ytm-sticky-header-renderer,
              html.lumen-watch-route .chip-bar,
              html.lumen-watch-route .chip-bar-container,
              html.lumen-watch-route .related-chips-slot-wrapper,
              html.lumen-watch-route .sticky-player-header,
              html.lumen-watch-route [class*="ChipBar"],
              html.lumen-watch-route [class*="chip-bar"],
              html.lumen-watch-route [class*="chipCloud"],
              html.lumen-watch-route [class*="StickyHeader"] {
                position: relative !important;
                top: auto !important;
                bottom: auto !important;
                left: auto !important;
                right: auto !important;
                transform: none !important;
                z-index: 1 !important;
                background-color: #08090e !important;
              }

              /* Clean 2-line video title & subtitle in Display Zoom + Standard */
              .ytVideoMetadataViewModelContent {
                white-space: normal !important;
                max-width: 100% !important;
                box-sizing: border-box !important;
                padding-top: 10px !important;
              }

              h2.ytVideoMetadataViewModelTitle,
              .ytVideoMetadataViewModelTitle,
              ytm-slim-video-information-renderer h2,
              .slim-video-information-title {
                display: -webkit-box !important;
                -webkit-line-clamp: 2 !important;
                -webkit-box-orient: vertical !important;
                overflow: hidden !important;
                text-overflow: ellipsis !important;
                white-space: normal !important;
                word-break: break-word !important;
                overflow-wrap: anywhere !important;
                -webkit-mask-image: none !important;
                mask-image: none !important;
                max-width: 100% !important;
                max-height: none !important;
                line-height: 1.28 !important;
              }

              .ytVideoMetadataViewModelTitle * {
                white-space: normal !important;
                word-break: break-word !important;
                overflow-wrap: anywhere !important;
              }

              /* Suppress muted autoplay previews when LumenPlaybackEngine owns audio */
              html.lumen-audio-blocking ytm-video-preview,
              html.lumen-audio-blocking .video-preview-container,
              html.lumen-audio-blocking #inline-preview-player,
              ytm-rich-item-renderer ytm-video-preview video,
              ytm-video-with-context-renderer ytm-video-preview video {
                display: none !important;
                visibility: hidden !important;
                opacity: 0 !important;
                pointer-events: none !important;
              }

              /* Shorts: Clean 3-layer stack lifted above Liquid Glass Dock */
              html.lumen-shorts-route div.layer.video-playback { z-index: 1 !important; }
              html.lumen-shorts-route div.layer.touch-controls,
              html.lumen-shorts-route ytm-reel-player-overlay-renderer,
              reel-player-overlay-renderer,
              .reel-player-overlay-main-content,
              .reel-player-overlay-actions,
              .reel-player-header-renderer,
              ytm-shorts-player-controls {
                z-index: 30 !important;
                opacity: 1 !important;
                visibility: visible !important;
              }
              html.lumen-shorts-route .overlay-layer { pointer-events: none !important; z-index: 25 !important; }
              html.lumen-shorts-route div.layer.touch-controls {
                pointer-events: auto !important;
                padding-bottom: calc(var(--lumen-dock-inset, 88px) + 8px) !important;
                box-sizing: border-box !important;
              }

              /* Ad, Premium upsell & YouTube promo removal */
              ytm-promoted-sparkles-web-renderer,
              ytm-promoted-video-renderer,
              ytm-companion-ad-renderer,
              ytm-mealbar-promo-renderer,
              ytm-statement-banner-renderer,
              ytm-app-banner,
              ytm-upsell-dialog-renderer,
              ytm-brand-video-singleton-renderer,
              ad-slot-renderer,
              .ad-showing .video-ads,
              .ytp-ad-overlay-container,
              .ytp-ad-message-container,
              .ytm-autonav-bar-upsell,
              .open-app-button,
              a[href*="youtube.com/premium"],
              ytm-compact-link-renderer a[href*="premium"] {
                display: none !important;
              }
            `;
            (document.head || document.documentElement).appendChild(style);
          }

          function onDOMReady() {
            injectResourceHints();
            injectCSS();
          }
          if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', onDOMReady, { once: true });
          } else {
            onDOMReady();
          }

          // 6. Strict WebView media silencing so Browse WebView NEVER plays dual audio
          function silenceAllWebMedia(forceUnloadPreviews) {
            document.querySelectorAll('video, audio').forEach(m => {
              try {
                if (!m.paused) m.pause();
                m.muted = true;
                if (forceUnloadPreviews && m.closest('ytm-video-preview, ytm-rich-item-renderer, ytm-video-with-context-renderer, #inline-preview-player')) {
                  m.removeAttribute('src');
                  m.load();
                }
              } catch (e) {}
            });
          }

          function manageShortsSlides() {
            if (!window.__lumenConfig.isShorts) return;
            try {
              // YouTube renames its Shorts renderers between releases, so try the known set and fall
              // back to whatever <video> is in the viewport instead of silently doing nothing.
              let slides = [...document.querySelectorAll('.ytShortsCarouselCarouselItem, ytm-reel-video-renderer, ytd-reel-video-renderer, ytm-reel-item-renderer, ytm-shorts-lockup-view-model')];
              // Nested renderers would duplicate slides: keep only the innermost ones.
              slides = slides.filter(function(s) { return !slides.some(function(o) { return o !== s && s.contains(o); }); });
              if (!slides.length) {
                slides = [...document.querySelectorAll('video')].map(function(v) {
                  return v.closest('ytm-reel-video-renderer, ytd-reel-video-renderer, ytm-reel-item-renderer, ytm-shorts-lockup-view-model') || v.parentElement || v;
                }).filter(Boolean);
              }
              if (!slides.length) return;
              const midY = window.innerHeight / 2;
              let activeIdx = 0;
              let bestDist = Infinity;
              slides.forEach((sl, idx) => {
                const r = sl.getBoundingClientRect();
                const dist = Math.abs((r.top + r.height / 2) - midY);
                if (dist < bestDist) { bestDist = dist; activeIdx = idx; }
              });
              slides.forEach((sl, idx) => {
                const vid = sl.querySelector ? sl.querySelector('video') : null;
                const delta = idx - activeIdx;
                if (!vid) return;
                if (idx === activeIdx) {
                  // The visible short must be playing: this is what makes the feed feel instant.
                  try {
                    vid.preload = 'auto';
                    if (vid.paused && document.visibilityState !== 'hidden') {
                      const p = vid.play();
                      if (p && typeof p.catch === 'function') p.catch(function() {});
                    }
                  } catch (e) {}
                } else if (Math.abs(delta) > 1) {
                  try {
                    if (!vid.paused) vid.pause();
                    vid.preload = 'none';
                  } catch (e) {}
                } else {
                  // Neighbour slides (delta +-1) must never sound: pause and only preload.
                  try {
                    if (!vid.paused) vid.pause();
                    vid.preload = delta === 1 ? 'auto' : 'metadata';
                  } catch (e) {}
                }
              });
            } catch (e) {}
          }

          // 7. Native Bridge Controls from Swift
          window.__lumenSetNativePlayerActive = function(active, audioBlocking) {
            const isActive = Boolean(active);
            const isBlocking = (typeof audioBlocking === 'boolean') ? audioBlocking : isActive;
            window.__lumenConfig.nativePlayerActive = isActive;
            window.__lumenConfig.nativeAudioBlocking = isBlocking;

            document.documentElement.classList.toggle('lumen-native-active', isActive && !window.__lumenConfig.isShorts);
            document.documentElement.classList.toggle('lumen-audio-blocking', isBlocking && !window.__lumenConfig.isShorts);

            if (isActive || (isBlocking && !window.__lumenConfig.isShorts)) {
              silenceAllWebMedia(true);
            }
          };

          window.__lumenUpdateMetrics = function(safeBottomPx, dockInsetPx) {
            const root = document.documentElement;
            if (typeof safeBottomPx === 'number' && safeBottomPx >= 0) {
              root.style.setProperty('--lumen-safe-bottom', Math.round(safeBottomPx) + 'px');
            }
            if (typeof dockInsetPx === 'number' && dockInsetPx >= 0) {
              root.style.setProperty('--lumen-dock-inset', Math.round(dockInsetPx) + 'px');
            }
          };

          window.__lumenPauseAllMedia = function() { silenceAllWebMedia(false); };

          try {
            const origMediaPlay = HTMLMediaElement.prototype.play;
            HTMLMediaElement.prototype.play = function() {
              if ((window.__lumenConfig.nativePlayerActive || window.__lumenConfig.nativeAudioBlocking) && !window.__lumenConfig.isShorts) {
                try { this.pause(); this.muted = true; this.preload = 'none'; } catch (e) {}
                return Promise.resolve();
              }
              return origMediaPlay.apply(this, arguments);
            };
          } catch (e) {}

          document.addEventListener('play', function(e) {
            const el = e.target;
            if (!el || (el.tagName !== 'VIDEO' && el.tagName !== 'AUDIO')) return;
            if ((window.__lumenConfig.nativePlayerActive || window.__lumenConfig.nativeAudioBlocking) && !window.__lumenConfig.isShorts) {
              try { el.pause(); el.muted = true; } catch (err) {}
            } else {
              applyWebQuality(window.__lumenConfig.preferredQuality);
            }
          }, true);

          // 8. Pure Event-Driven SPA Route Monitor
          let lastRouteKey = '';
          function classifyTab(path) {
            if (path.startsWith('/shorts')) return 'shorts';
            if (path.startsWith('/feed/subscriptions')) return 'subscriptions';
            if (path.startsWith('/feed/library') || path.startsWith('/feed/you')) return 'profile';
            if (path === '/' || path === '') return 'home';
            return '';
          }

          function unstickWatchChipAncestors() {
            if (!document.documentElement.classList.contains('lumen-watch-route')) return;
            try {
              const chips = document.querySelectorAll(
                'chip-shape, yt-chip-cloud-chip-renderer, ytm-chip-cloud-chip-renderer, ytm-related-chip-cloud-renderer, ytm-feed-filter-chip-bar-renderer, yt-chip-bar-view-model, chip-bar-view-model, [class*="chip-bar"], [class*="ChipBar"]'
              );
              const seen = new Set();
              chips.forEach(chip => {
                if (chip.closest('ytm-engagement-panel')) return;
                let p = chip;
                for (let d = 0; d < 7 && p && p !== document.body && p !== document.documentElement; d++) {
                  if (seen.has(p)) { p = p.parentElement; continue; }
                  seen.add(p);
                  if (p.tagName === 'YTM-ENGAGEMENT-PANEL') break;
                  const pos = getComputedStyle(p).position;
                  if (pos === 'fixed' || pos === 'sticky') {
                    p.style.setProperty('position', 'relative', 'important');
                    p.style.setProperty('top', 'auto', 'important');
                    p.style.setProperty('bottom', 'auto', 'important');
                    p.style.setProperty('transform', 'none', 'important');
                    p.style.setProperty('z-index', '1', 'important');
                  }
                  p = p.parentElement;
                }
              });
            } catch (e) {}
          }

          function checkRoute() {
            try {
              const u = new URL(location.href);
              const path = u.pathname;
              const vid = u.searchParams.get('v');
              const routeKey = path + '|' + (vid || '');
              const isShorts = path.startsWith('/shorts');
              const isWatch = (path === '/watch' && !!vid && /^[a-zA-Z0-9_-]{11}$/.test(vid));
              const tab = classifyTab(path);

              window.__lumenConfig.isShorts = isShorts;
              document.documentElement.classList.toggle('lumen-shorts-route', isShorts);
              document.documentElement.classList.toggle('lumen-watch-route', isWatch);
              if (isShorts) {
                document.documentElement.classList.remove('lumen-native-active');
                document.documentElement.classList.remove('lumen-audio-blocking');
              }

              if (routeKey !== lastRouteKey) {
                lastRouteKey = routeKey;
                send({ type: 'routeChanged', tab, isShorts, isWatch, path });

                if (isWatch) {
                  document.documentElement.classList.add('lumen-native-active');
                  silenceAllWebMedia(true);
                  send({ type: 'watchVideo', videoId: vid });
                  setTimeout(() => extractWatchPageMetadata(vid), 350);
                  setTimeout(() => extractWatchPageMetadata(vid), 1100);
                  setTimeout(unstickWatchChipAncestors, 450);
                  setTimeout(unstickWatchChipAncestors, 1200);
                } else if (isShorts) {
                  send({ type: 'enterShorts' });
                  setTimeout(manageShortsSlides, 260);
                  setTimeout(manageShortsSlides, 900);
                  setTimeout(() => applyWebQuality(window.__lumenConfig.preferredQuality), 450);
                } else {
                  send({ type: 'leaveWatch' });
                  if (window.__lumenConfig.nativeAudioBlocking) silenceAllWebMedia(true);
                }
              }
            } catch (e) {}
          }

          const origPush = history.pushState;
          history.pushState = function() {
            const r = origPush.apply(this, arguments);
            setTimeout(checkRoute, 0);
            return r;
          };
          const origReplace = history.replaceState;
          history.replaceState = function() {
            const r = origReplace.apply(this, arguments);
            setTimeout(checkRoute, 0);
            return r;
          };
          window.addEventListener('popstate', () => setTimeout(checkRoute, 0));
          window.addEventListener('hashchange', () => setTimeout(checkRoute, 0));
          window.addEventListener('yt-navigate-finish', () => setTimeout(checkRoute, 40));
          window.addEventListener('yt-page-data-updated', () => setTimeout(checkRoute, 80));

          window.addEventListener('scroll', () => {
            if (window.__lumenConfig.isShorts) {
              if (shortsRafId) return;
              shortsRafId = requestAnimationFrame(() => { shortsRafId = 0; manageShortsSlides(); });
            }
          }, { passive: true });

          setTimeout(checkRoute, 80);

          // 9. Intercept Subscribe clicks on Watch/Channel pages -> save locally in Lumen without Google OAuth wall!
          document.addEventListener('click', function(e) {
            const target = e.target;
            if (!target || !target.closest) return;

            // Timestamp links in comments/description seek LumenPlaybackEngine directly
            if (window.__lumenConfig.nativePlayerActive) {
              const link = target.closest('a[href*="t="]');
              if (link) {
                try {
                  const u = new URL(link.href, location.origin);
                  const tStr = u.searchParams.get('t');
                  const vId = u.searchParams.get('v');
                  const curVid = new URL(location.href).searchParams.get('v');
                  if (tStr && (!vId || vId === curVid)) {
                    const sec = parseTimestamp(tStr);
                    if (sec !== null) {
                      e.preventDefault();
                      e.stopPropagation();
                      send({ type: 'seek', seconds: sec });
                      return;
                    }
                  }
                } catch (err) {}
              }
            }

            // Local Subscribe fallback when tapping YouTube's Subscribe button
            const subBtn = target.closest('ytm-subscribe-button-renderer button, [aria-label*="Suscrib"], [aria-label*="Subscrib"]');
            if (subBtn) {
              const scope = subBtn.closest('ytm-slim-owner-renderer, ytm-c4-tabbed-header-renderer, ytm-page-header-renderer, ytm-slim-video-information-renderer');
              const pick = function(scoped, global) {
                return (scope && scope.querySelector(scoped)) || (global ? document.querySelector(global) : null);
              };
              const ownerLink = pick('a[href*="/channel/"], a[href*="/@"]', 'ytm-slim-owner-renderer a[href*="/channel/"], ytm-slim-owner-renderer a[href*="/@"]');
              const ownerNameEl = pick('.slim-owner-channel-name, h3, h1, .channel-header-title', 'ytm-slim-owner-renderer .slim-owner-channel-name, ytm-slim-owner-renderer h3, .channel-header-title');
              const avatarEl = pick('img', 'ytm-slim-owner-renderer img, .slim-owner-profile-icon img');
              let channelId = '';
              let channelHandle = '';
              if (ownerLink) {
                const href = ownerLink.getAttribute('href') || '';
                const cm = href.match(/\\/channel\\/(UC[a-zA-Z0-9_-]+)/);
                if (cm) channelId = cm[1];
                const hm = href.match(/\\/(@[a-zA-Z0-9._-]+)/);
                if (hm) channelHandle = hm[1];
              }
              if (!channelId) channelId = resolveChannelId();
              const channelName = ownerNameEl ? (ownerNameEl.textContent || '').trim() : '';
              if (channelName) {
                e.preventDefault();
                e.stopPropagation();
                send({
                  type: 'localSubscribe',
                  channelId: channelId,
                  channelName: channelName,
                  channelHandle: channelHandle,
                  avatarURL: avatarEl ? (avatarEl.getAttribute('src') || '') : ''
                });
              }
            }
          }, true);
        })();
        """
    }
}
