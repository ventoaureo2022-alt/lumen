import Foundation

enum AdBlockEngine {
    /// WebKit-native content blocker rules (zero JS overhead).
    /// NOTE: /ptracking, /api/stats/playback, and /api/stats/watchtime are intentionally NOT blocked
    /// so YouTube watch history synchronizes in real time to the "Tú" tab.
    static let contentBlockerJSON: String = """
    [
      {
        "trigger": { "url-filter": ".*doubleclick\\\\.net.*" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": ".*googlesyndication\\\\.com.*" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": ".*googleadservices\\\\.com.*" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": ".*youtube\\\\.com/pagead/.*" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": ".*youtube\\\\.com/api/stats/ads.*" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": ".*youtube\\\\.com/get_midroll_.*" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": ".*youtube\\\\.com/youtubei/v1/log_event.*" },
        "action": { "type": "block" }
      }
    ]
    """

    static func buildInjectionScript(
        adBlockEnabled: Bool,
        backgroundAudioEnabled: Bool
    ) -> String {
        let adFlag = adBlockEnabled ? "true" : "false"
        let bgFlag = backgroundAudioEnabled ? "true" : "false"

        return """
        (function() {
          if (window.__lumenInjected) return;
          const host = (location.hostname || '').toLowerCase();
          if (!/(^|\\.)youtube\\.com$/.test(host) || host.startsWith('consent.')) return;
          window.__lumenInjected = true;
          window.__lumenConfig = {
            adBlock: \(adFlag),
            bgAudio: \(bgFlag),
            nativePlayerActive: false,
            nativeAudioBlocking: false,
            isShorts: false
          };

          const trackingMap = new Map();
          const RECENT_HISTORY_KEY = '__lumen_recent_history_v1';
          let historyDirtyForYouTab = false;

          function send(payload) {
            try {
              window.webkit.messageHandlers.lumenBridge.postMessage(payload);
            } catch (e) {}
          }

          // 1. Default Web/Shorts player to 720p & prefer hardware H.264/HEVC over software VP9/AV1
          try {
            const exp = Date.now() + 30 * 24 * 3600 * 1000;
            const qPayload = JSON.stringify({
              data: JSON.stringify({ quality: 720, previousQuality: 720 }),
              expiration: exp,
              creation: Date.now()
            });
            localStorage.setItem('yt-player-quality', qPayload);
          } catch (e) {}

          try {
            if (window.MediaSource && typeof window.MediaSource.isTypeSupported === 'function') {
              const origIsSupported = window.MediaSource.isTypeSupported.bind(window.MediaSource);
              window.MediaSource.isTypeSupported = function(mime) {
                if (typeof mime === 'string') {
                  const lower = mime.toLowerCase();
                  if (lower.includes('av01') || lower.includes('vp09') || lower.includes('vp9')) {
                    return false;
                  }
                }
                return origIsSupported(mime);
              };
            }
          } catch (e) {}

          // 2. Background playback visibility protection
          try {
            Object.defineProperty(document, 'hidden', { configurable: true, get: () => false });
            Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => 'visible' });
            document.addEventListener('visibilitychange', e => {
              if (window.__lumenConfig.bgAudio) e.stopImmediatePropagation();
            }, true);
            window.addEventListener('pagehide', e => {
              if (window.__lumenConfig.bgAudio) e.stopImmediatePropagation();
            }, true);
          } catch (e) {}

          // 3. Ad stripping + capture playbackTracking URLs for real-time YouTube watch history
          function captureTracking(json) {
            try {
              if (!json || typeof json !== 'object') return;
              const vid = json.videoDetails && json.videoDetails.videoId;
              const pt = json.playbackTracking;
              if (vid && pt) {
                trackingMap.set(vid, {
                  playbackUrl: pt.videostatsPlaybackUrl && pt.videostatsPlaybackUrl.baseUrl,
                  watchtimeUrl: pt.videostatsWatchtimeUrl && pt.videostatsWatchtimeUrl.baseUrl,
                  title: (json.videoDetails && json.videoDetails.title) || '',
                  author: (json.videoDetails && json.videoDetails.author) || '',
                  lengthSeconds: Number((json.videoDetails && json.videoDetails.lengthSeconds) || 0)
                });
              }
            } catch (e) {}
          }

          function stripAds(obj) {
            if (!obj || typeof obj !== 'object') return false;
            let mutated = false;
            const adKeys = ['adPlacements', 'playerAds', 'adSlots', 'adBreakHeartbeatParams'];
            for (const k of adKeys) {
              if (k in obj) {
                delete obj[k];
                mutated = true;
              }
            }
            return mutated;
          }

          const origFetch = window.fetch;
          window.fetch = async function(input, init) {
            const url = typeof input === 'string' ? input : (input && input.url ? input.url : '');
            const resp = await origFetch.apply(this, arguments);
            const isPlayerEndpoint = url.includes('/youtubei/v1/player') || url.includes('/youtubei/v1/reel/reel_item_watch');
            if (!isPlayerEndpoint) return resp;
            try {
              const json = await resp.clone().json();
              captureTracking(json);
              if (window.__lumenConfig.adBlock && stripAds(json)) {
                const headers = new Headers(resp.headers);
                headers.delete('content-length');
                return new Response(JSON.stringify(json), {
                  status: resp.status,
                  statusText: resp.statusText,
                  headers
                });
              }
            } catch (e) {}
            return resp;
          };

          // Also inspect SSR ytInitialPlayerResponse once available
          function inspectInitialPlayer() {
            try {
              if (window.ytInitialPlayerResponse) {
                captureTracking(window.ytInitialPlayerResponse);
              }
            } catch (e) {}
          }

          // 4. Master CSS Layer (Safe Areas, WatchPage layout, 2-line title, clean ...más, Shorts overlay, AdBlock)
          function injectCSS() {
            if (document.getElementById('lumen-style')) return;
            const style = document.createElement('style');
            style.id = 'lumen-style';
            style.textContent = `
              :root {
                --lumen-bg: #08090e;
                --lumen-safe-bottom: env(safe-area-inset-bottom, 0px);
              }

              html, body, ytm-app, .page-container {
                background-color: #08090e !important;
                -webkit-text-size-adjust: 100% !important;
                overflow-x: hidden !important;
              }

              /* Liquid Glass top & bottom bars */
              ytm-mobile-topbar-renderer,
              .mobile-topbar-header,
              ytm-pivot-bar-renderer {
                background: rgba(14, 15, 22, 0.84) !important;
                backdrop-filter: blur(24px) saturate(180%) !important;
                -webkit-backdrop-filter: blur(24px) saturate(180%) !important;
                border-color: rgba(255, 255, 255, 0.08) !important;
              }

              ytm-pivot-bar-renderer {
                padding-bottom: var(--lumen-safe-bottom) !important;
                box-sizing: content-box !important;
                z-index: 60 !important;
              }

              /* Hide "Abrir app" / "Open app" pill in topbar so header stays clean */
              ytm-mobile-topbar-renderer a[href*="apps.apple.com"],
              ytm-mobile-topbar-renderer a[href*="intent:"],
              ytm-mobile-topbar-renderer .open-app-button,
              .ytm-open-app-button,
              ytm-mobile-topbar-renderer a.ytSpecButtonShapeNextOutline {
                display: none !important;
              }

              /* Non-floating native-looking Lumen Settings gear inside YouTube topbar */
              #lumen-topbar-settings-btn {
                display: inline-flex !important;
                align-items: center;
                justify-content: center;
                width: 36px;
                height: 36px;
                border-radius: 50%;
                border: none;
                background: rgba(255, 255, 255, 0.08);
                color: rgba(255, 255, 255, 0.92);
                margin-right: 4px;
                padding: 0;
                cursor: pointer;
                flex-shrink: 0;
                -webkit-tap-highlight-color: transparent;
              }
              #lumen-topbar-settings-btn:active {
                transform: scale(0.92);
                background: rgba(255, 94, 58, 0.25);
              }
              body.page-shorts #lumen-topbar-settings-btn,
              html.lumen-shorts-route #lumen-topbar-settings-btn,
              html.lumen-native-active #lumen-topbar-settings-btn {
                display: none !important;
              }

              /* Rounded Liquid Glass thumbnails */
              .media-item-thumbnail-container,
              ytm-thumbnail-cover,
              .video-thumbnail-container-large {
                border-radius: 14px !important;
                overflow: hidden !important;
              }

              /* ==============================================================
                 WATCH PAGE: Eliminate dead black gap when Native Player is active
                 ============================================================== */
              html.lumen-native-active #player-container-id,
              html.lumen-native-active .player-container,
              html.lumen-native-active .player-size,
              html.lumen-native-active .player-placeholder,
              html.lumen-native-active ytm-player-microformat-renderer,
              html.lumen-native-active ytm-mobile-topbar-renderer,
              html.lumen-native-active #header-bar,
              html.lumen-native-active .mobile-topbar-header-background {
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

              /* Also suppress ghost black placeholder while transitioning out of /watch */
              html.lumen-watch-route.lumen-audio-blocking #player-container-id,
              html.lumen-watch-route.lumen-audio-blocking .player-placeholder {
                display: none !important;
                height: 0 !important;
              }

              /* ==============================================================
                 WATCH PAGE: Fix floating filter chips ("Todos", channel, etc.)
                 Anchor them cleanly inside the scrollable watch column
                 ============================================================== */
              ytm-watch ytm-feed-filter-chip-bar-renderer,
              ytm-watch ytm-chip-cloud-renderer,
              ytm-watch yt-chip-bar-view-model,
              ytm-watch chip-bar-view-model,
              ytm-watch .chip-bar,
              ytm-watch .chip-bar-container,
              ytm-watch .related-chips-slot-wrapper,
              ytm-watch .chip-bar-contents,
              ytm-watch [class*="ChipBar"],
              ytm-watch [class*="chip-bar"],
              ytm-watch [class*="chipCloud"],
              ytm-watch [class*="FilterChipBar"] {
                position: relative !important;
                top: auto !important;
                left: auto !important;
                right: auto !important;
                transform: none !important;
                z-index: 1 !important;
                background-color: #08090e !important;
              }

              /* ==============================================================
                 WATCH PAGE: Fix 2-line Title wrapping + "...más" gradient mask
                 (Verified against 2026 yt-video-metadata-view-model DOM)
                 ============================================================== */
              .ytVideoMetadataViewModelContent {
                white-space: normal !important;
                max-width: 100% !important;
                box-sizing: border-box !important;
                padding-top: 10px !important;
              }

              h2.ytVideoMetadataViewModelTitle,
              .ytVideoMetadataViewModelTitle,
              .ytVideoMetadataViewModelTitleOverflow,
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

              h2.ytVideoMetadataViewModelTitle *,
              .ytVideoMetadataViewModelTitle *,
              .ytVideoMetadataViewModelTitle .ytAttributedStringWhiteSpaceNoWrap {
                white-space: normal !important;
                word-break: break-word !important;
                overflow-wrap: anywhere !important;
              }

              /* Clean views/date + "...más" row without eating preceding letters */
              yt-video-subtitle-view-model,
              .ytVideoSubtitleViewModelHost,
              .ytVideoSubtitleViewModelSubtitleContainer {
                display: flex !important;
                align-items: baseline !important;
                gap: 6px !important;
                max-width: 100% !important;
                overflow: hidden !important;
              }

              .ytVideoSubtitleViewModelSubtitleContent,
              .ytVideoSubtitleViewModelSubtitleContentOverflow {
                -webkit-mask-image: none !important;
                mask-image: none !important;
                background-image: none !important;
                flex: 1 1 auto !important;
                min-width: 0 !important;
                overflow: hidden !important;
                text-overflow: ellipsis !important;
                white-space: nowrap !important;
                padding-right: 2px !important;
              }

              .ytVideoSubtitleViewModelShowMore,
              .slim-video-information-show-more {
                flex: 0 0 auto !important;
                position: static !important;
                background: none !important;
                background-image: none !important;
                -webkit-mask-image: none !important;
                mask-image: none !important;
                padding-left: 4px !important;
              }

              /* ==============================================================
                 HOME FEED: Suppress mismatched inline autoplay video previews
                 ============================================================== */
              html.lumen-audio-blocking ytm-video-preview,
              html.lumen-audio-blocking .video-preview-container,
              html.lumen-audio-blocking #inline-preview-player,
              html.lumen-audio-blocking .inline-preview-player,
              ytm-rich-item-renderer ytm-video-preview video,
              ytm-video-with-context-renderer ytm-video-preview video {
                display: none !important;
                visibility: hidden !important;
                opacity: 0 !important;
                pointer-events: none !important;
              }

              /* ==============================================================
                 SHORTS: Exact 3-layer stack verified on 2026 Shorts DOM:
                   Layer 1 (z=1):  div.layer.video-playback (<video>)
                   Layer 2 (z=10): div.layer.video-playback::after (subtle bottom scrim)
                   Layer 3 (z=30): div.layer.touch-controls & ytm-reel-player-overlay-renderer (100% crisp UI!)
                 ============================================================== */
              body.page-shorts div.layer.video-playback,
              html.lumen-shorts-route div.layer.video-playback {
                z-index: 1 !important;
              }

              /* Subtle bottom readability gradient strictly BETWEEN video and UI overlay */
              body.page-shorts div.layer.video-playback::after,
              html.lumen-shorts-route div.layer.video-playback::after {
                content: "" !important;
                position: absolute !important;
                left: 0 !important;
                right: 0 !important;
                bottom: 0 !important;
                height: 210px !important;
                background: linear-gradient(
                  to top,
                  rgba(8, 9, 14, 0.78) 0%,
                  rgba(8, 9, 14, 0.32) 55%,
                  rgba(8, 9, 14, 0) 100%
                ) !important;
                pointer-events: none !important;
                z-index: 10 !important;
              }

              /* Persistent GPU-promoted Shorts UI strictly ABOVE video & scrim */
              body.page-shorts div.layer.touch-controls,
              html.lumen-shorts-route div.layer.touch-controls,
              body.page-shorts ytm-reel-player-overlay-renderer,
              html.lumen-shorts-route ytm-reel-player-overlay-renderer,
              reel-player-overlay-renderer,
              .reel-player-overlay-main-content,
              .reel-player-overlay-actions,
              .reel-player-header-renderer,
              ytm-shorts-player-controls {
                z-index: 30 !important;
                opacity: 1 !important;
                visibility: visible !important;
                transform: translate3d(0, 0, 1px) !important;
                -webkit-transform: translate3d(0, 0, 1px) !important;
              }

              /* Empty gesture overlays must never swallow swipes or paint over UI */
              body.page-shorts .overlay-layer,
              html.lumen-shorts-route .overlay-layer {
                pointer-events: none !important;
                z-index: 25 !important;
              }

              body.page-shorts div.layer.touch-controls,
              html.lumen-shorts-route div.layer.touch-controls {
                pointer-events: auto !important;
                padding-bottom: calc(14px + var(--lumen-safe-bottom)) !important;
                box-sizing: border-box !important;
              }

              /* Keep Shorts topbar transparent & full-bleed (no opaque black bar above Short) */
              body.page-shorts ytm-mobile-topbar-renderer,
              html.lumen-shorts-route ytm-mobile-topbar-renderer,
              body.page-shorts .mobile-topbar-header,
              html.lumen-shorts-route .mobile-topbar-header {
                background: linear-gradient(to bottom, rgba(8, 9, 14, 0.52), transparent) !important;
                backdrop-filter: none !important;
                -webkit-backdrop-filter: none !important;
                border-color: transparent !important;
              }

              body.page-shorts ytm-app,
              html.lumen-shorts-route ytm-app {
                padding-top: 0 !important;
              }

              /* Lift captions/subtitles cleanly above Shorts title & channel row */
              body.page-shorts .ytp-caption-window-container,
              html.lumen-shorts-route .ytp-caption-window-container,
              body.page-shorts .caption-window {
                bottom: calc(165px + var(--lumen-safe-bottom)) !important;
                top: auto !important;
                z-index: 35 !important;
                pointer-events: none !important;
              }

              /* Keep Shorts description sheet smoothly above player without blacking out video */
              ytm-engagement-panel-section-list-renderer {
                z-index: 80 !important;
                background-color: rgba(14, 15, 22, 0.96) !important;
              }

              /* ==============================================================
                 AD & UPSELL BLOCKING
                 ============================================================== */
              ytm-promoted-sparkles-web-renderer,
              ytm-promoted-video-renderer,
              ytm-companion-ad-renderer,
              ytm-mealbar-promo-renderer,
              ytm-statement-banner-renderer,
              ytm-app-banner,
              ytm-upsell-dialog-renderer,
              ad-slot-renderer,
              .ad-showing .video-ads,
              .ytp-ad-overlay-container,
              .ytp-ad-message-container,
              .ytm-autonav-bar-upsell,
              .open-app-button {
                display: none !important;
              }

              /* Instant synced history card styling in "Tú" tab */
              .lumen-live-history-card {
                display: flex;
                flex-direction: column;
                width: 148px;
                min-width: 148px;
                margin-right: 10px;
                text-decoration: none;
                color: #fff;
                flex-shrink: 0;
              }
              .lumen-live-history-thumb-wrap {
                position: relative;
                width: 148px;
                height: 83px;
                border-radius: 10px;
                overflow: hidden;
                background: #141620;
              }
              .lumen-live-history-thumb {
                width: 100%;
                height: 100%;
                object-fit: cover;
                display: block;
              }
              .lumen-live-history-progress {
                position: absolute;
                left: 0;
                bottom: 0;
                height: 3px;
                background: linear-gradient(90deg, #ff5e3a, #ff2a68);
              }
              .lumen-live-history-title {
                margin-top: 6px;
                font-size: 12px;
                font-weight: 600;
                line-height: 1.25;
                display: -webkit-box;
                -webkit-line-clamp: 2;
                -webkit-box-orient: vertical;
                overflow: hidden;
                color: #f4f6fb;
              }
              .lumen-live-history-author {
                margin-top: 2px;
                font-size: 11px;
                color: rgba(255, 255, 255, 0.62);
                white-space: nowrap;
                overflow: hidden;
                text-overflow: ellipsis;
              }
            `;
            (document.head || document.documentElement).appendChild(style);
          }

          if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', injectCSS, { once: true });
          } else {
            injectCSS();
          }

          // 5. Inject non-floating topbar settings gear (Trusted Types CSP-safe, replaces removed red FAB)
          function ensureTopbarSettingsButton() {
            if (window.__lumenConfig.isShorts || window.__lumenConfig.nativePlayerActive) return;
            const topbar = document.querySelector('ytm-mobile-topbar-renderer');
            if (!topbar) return;
            if (document.getElementById('lumen-topbar-settings-btn')) return;
            const targetRow = topbar.querySelector('.mobile-topbar-header-content, header.mobile-topbar-header, header') || topbar;
            const btn = document.createElement('button');
            btn.id = 'lumen-topbar-settings-btn';
            btn.type = 'button';
            btn.setAttribute('aria-label', 'Ajustes de Lumen');

            const ns = 'http://www.w3.org/2000/svg';
            const svg = document.createElementNS(ns, 'svg');
            svg.setAttribute('width', '18');
            svg.setAttribute('height', '18');
            svg.setAttribute('viewBox', '0 0 24 24');
            svg.setAttribute('fill', 'none');
            svg.setAttribute('stroke', 'currentColor');
            svg.setAttribute('stroke-width', '2');
            svg.setAttribute('stroke-linecap', 'round');
            svg.setAttribute('stroke-linejoin', 'round');

            // Distinct Lumen sliders icon (never duplicates YouTube's gear icon on "Tú" tab)
            const lines = [
              ['4', '6', '20', '6'],
              ['4', '12', '20', '12'],
              ['4', '18', '20', '18']
            ];
            lines.forEach(([x1, y1, x2, y2]) => {
              const ln = document.createElementNS(ns, 'line');
              ln.setAttribute('x1', x1); ln.setAttribute('y1', y1);
              ln.setAttribute('x2', x2); ln.setAttribute('y2', y2);
              svg.appendChild(ln);
            });
            const knobs = [['9', '6'], ['15', '12'], ['11', '18']];
            knobs.forEach(([cx, cy]) => {
              const c = document.createElementNS(ns, 'circle');
              c.setAttribute('cx', cx); c.setAttribute('cy', cy); c.setAttribute('r', '2');
              c.setAttribute('fill', '#ff5e3a');
              c.setAttribute('stroke', '#ff5e3a');
              svg.appendChild(c);
            });
            btn.appendChild(svg);

            btn.addEventListener('click', function(ev) {
              ev.preventDefault();
              ev.stopPropagation();
              send({ type: 'openSettings' });
            });
            targetRow.appendChild(btn);
          }

          // 6. Strict WebView media silencing & feed preview cleanup (zero dual audio + thumbnail sync)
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

          function syncFeedThumbnails() {
            if (window.__lumenConfig.isShorts) return;
            try {
              // Remove any lingering recycled inline preview players in Home feed
              document.querySelectorAll('ytm-video-preview video, #inline-preview-player video').forEach(v => {
                try {
                  v.pause();
                  v.muted = true;
                  v.removeAttribute('src');
                  v.load();
                } catch (e) {}
              });

              // Enforce strict videoId <-> thumbnail img binding on feed cards
              const cards = document.querySelectorAll('ytm-video-with-context-renderer, ytm-rich-item-renderer, ytm-compact-video-renderer');
              cards.forEach(card => {
                const link = card.querySelector('a[href*="/watch?v="]');
                const img = card.querySelector('img[src*="ytimg.com/vi/"], img[src*="ytimg.com/vi_webp/"]');
                if (!link || !img) return;
                try {
                  const u = new URL(link.getAttribute('href'), location.origin);
                  const expectedVid = u.searchParams.get('v');
                  if (!expectedVid || !/^[a-zA-Z0-9_-]{11}$/.test(expectedVid)) return;
                  const src = img.getAttribute('src') || '';
                  const m = src.match(/\\/vi(?:_webp)?\\/([a-zA-Z0-9_-]{11})\\//);
                  if (m && m[1] !== expectedVid) {
                    img.setAttribute('src', 'https://i.ytimg.com/vi/' + expectedVid + '/hqdefault.jpg');
                  }
                } catch (e) {}
              });
            } catch (e) {}
          }

          // Fix any dynamically sticky WatchPage chip bars that YouTube positions at hardcoded top offsets
          function anchorWatchFilterChips() {
            const watch = document.querySelector('ytm-watch');
            if (!watch) return;
            watch.querySelectorAll('*').forEach(el => {
              const name = (el.tagName + ' ' + String(el.className || '')).toLowerCase();
              if (!name.includes('chip') && !name.includes('filter')) return;
              const cs = getComputedStyle(el);
              if (cs.position === 'fixed' || cs.position === 'sticky') {
                el.style.setProperty('position', 'relative', 'important');
                el.style.setProperty('top', 'auto', 'important');
                el.style.setProperty('z-index', '1', 'important');
              }
            });
          }

          // 7. Shorts Memory Cleanup, Next-Short Preload, and Description/Spinner Recovery
          function manageShortsSlides() {
            if (!window.__lumenConfig.isShorts) return;
            try {
              const slides = [...document.querySelectorAll('.ytShortsCarouselCarouselItem, ytm-reel-video-renderer')];
              if (!slides.length) return;
              const midY = window.innerHeight / 2;
              let activeIdx = 0;
              let bestDist = Infinity;
              slides.forEach((sl, idx) => {
                const r = sl.getBoundingClientRect();
                const dist = Math.abs((r.top + r.height / 2) - midY);
                if (dist < bestDist) {
                  bestDist = dist;
                  activeIdx = idx;
                }
              });

              slides.forEach((sl, idx) => {
                const vid = sl.querySelector('video');
                const delta = idx - activeIdx;
                if (Math.abs(delta) > 1) {
                  // Release offscreen Shorts decoders immediately to prevent black spinner / memory pressure
                  if (vid) {
                    try {
                      if (!vid.paused) vid.pause();
                      vid.preload = 'none';
                      if (vid.src && !vid.src.startsWith('blob:')) {
                        vid.removeAttribute('src');
                        vid.load();
                      }
                    } catch (e) {}
                  }
                } else if (delta === 1) {
                  // Preload the very next Short so swipe is instant
                  if (vid) {
                    try { vid.preload = 'auto'; } catch (e) {}
                  }
                } else if (delta === 0) {
                  // Ensure active Short overlay stays visible and video recovers cleanly after description toggle
                  const overlay = document.querySelector('div.layer.touch-controls, ytm-reel-player-overlay-renderer');
                  if (overlay) {
                    overlay.style.setProperty('opacity', '1', 'important');
                    overlay.style.setProperty('visibility', 'visible', 'important');
                    overlay.style.setProperty('z-index', '30', 'important');
                  }
                  if (vid && vid.readyState < 2 && !vid.dataset.lumenRecovering) {
                    vid.dataset.lumenRecovering = '1';
                    setTimeout(() => {
                      delete vid.dataset.lumenRecovering;
                      if (window.__lumenConfig.isShorts && vid.isConnected && vid.readyState < 2) {
                        vid.play().catch(() => {});
                      }
                    }, 1400);
                  }
                }
              });
            } catch (e) {}
          }

          // 8. Real-Time Watch History Sync (Google account beacons + instant "Tú" shelf update)
          function readRecentHistory() {
            try {
              const raw = sessionStorage.getItem(RECENT_HISTORY_KEY);
              const parsed = raw ? JSON.parse(raw) : [];
              return Array.isArray(parsed) ? parsed : [];
            } catch (e) {
              return [];
            }
          }

          function saveRecentHistory(entry) {
            try {
              const list = readRecentHistory().filter(x => x.videoId !== entry.videoId);
              list.unshift(entry);
              sessionStorage.setItem(RECENT_HISTORY_KEY, JSON.stringify(list.slice(0, 15)));
              historyDirtyForYouTab = true;
            } catch (e) {}
          }

          function makeCpn() {
            const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
            let out = '';
            for (let i = 0; i < 16; i++) out += chars[Math.floor(Math.random() * chars.length)];
            return out;
          }

          window.__lumenReportHistory = function(videoId, currentTime, duration, isInitial, fallbackTitle, fallbackAuthor) {
            if (!videoId) return;
            inspectInitialPlayer();
            const info = trackingMap.get(videoId) || {};
            const title = info.title || fallbackTitle || 'Vídeo';
            const author = info.author || fallbackAuthor || 'YouTube';
            const progress = duration > 0 ? Math.min(1, Math.max(0.05, currentTime / duration)) : 0.15;

            saveRecentHistory({
              videoId,
              title,
              author,
              progress,
              watchedAt: Date.now()
            });

            // Fire real authenticated YouTube playback/watchtime beacon using WKWebView's Google cookies
            try {
              const cpn = makeCpn();
              const base = isInitial ? (info.playbackUrl || info.watchtimeUrl) : info.watchtimeUrl;
              if (base) {
                const u = new URL(base);
                u.searchParams.set('cpn', cpn);
                u.searchParams.set('ver', '2');
                u.searchParams.set('ns', 'yt');
                u.searchParams.set('el', 'detailpage');
                u.searchParams.set('cmt', String(Math.max(0, currentTime).toFixed(3)));
                if (!isInitial) {
                  u.searchParams.set('st', String(Math.max(0, currentTime - 10).toFixed(3)));
                  u.searchParams.set('et', String(Math.max(0, currentTime).toFixed(3)));
                  u.searchParams.set('state', 'playing');
                }
                origFetch(u.toString(), { credentials: 'include', mode: 'no-cors' }).catch(() => {});
              }
            } catch (e) {}
          };

          function syncYouTabHistoryShelf() {
            const path = location.pathname;
            if (!path.startsWith('/feed/library') && !path.startsWith('/feed/you')) return;
            const recent = readRecentHistory();
            if (!recent.length) return;

            // Find the History horizontal shelf in the "Tú" tab
            const shelves = [...document.querySelectorAll('ytm-shelf-renderer, ytm-horizontal-card-list-renderer, ytm-item-section-renderer')];
            const historyShelf = shelves.find(s => /historial|history/i.test((s.querySelector('h2, .shelf-title, .section-title, span')?.textContent || '')));
            if (!historyShelf) return;

            const scroller = historyShelf.querySelector('.horizontal-list, ytm-horizontal-list-renderer, .items, [role="list"]');
            if (!scroller) return;

            // Inject any recent items not yet returned by YouTube's cached SPA shelf
            const existingHrefs = new Set(
              [...scroller.querySelectorAll('a[href*="/watch?v="]')].map(a => {
                try { return new URL(a.href, location.origin).searchParams.get('v'); } catch { return ''; }
              })
            );

            // Insert newest first cleanly at the beginning of the History shelf
            for (let i = Math.min(recent.length, 3) - 1; i >= 0; i--) {
              const item = recent[i];
              if (existingHrefs.has(item.videoId)) continue;
              if (scroller.querySelector('[data-lumen-hist="' + item.videoId + '"]')) continue;

              const a = document.createElement('a');
              a.className = 'lumen-live-history-card';
              a.setAttribute('data-lumen-hist', item.videoId);
              a.href = '/watch?v=' + encodeURIComponent(item.videoId);
              const pct = Math.round((item.progress || 0.15) * 100);

              const thumbWrap = document.createElement('div');
              thumbWrap.className = 'lumen-live-history-thumb-wrap';
              const img = document.createElement('img');
              img.className = 'lumen-live-history-thumb';
              img.src = 'https://i.ytimg.com/vi/' + item.videoId + '/hqdefault.jpg';
              img.alt = '';
              const prog = document.createElement('div');
              prog.className = 'lumen-live-history-progress';
              prog.style.width = pct + '%';
              thumbWrap.appendChild(img);
              thumbWrap.appendChild(prog);

              const titleDiv = document.createElement('div');
              titleDiv.className = 'lumen-live-history-title';
              titleDiv.textContent = item.title;

              const authorDiv = document.createElement('div');
              authorDiv.className = 'lumen-live-history-author';
              authorDiv.textContent = item.author;

              a.appendChild(thumbWrap);
              a.appendChild(titleDiv);
              a.appendChild(authorDiv);
              scroller.insertBefore(a, scroller.firstChild);
            }
            historyDirtyForYouTab = false;
          }

          // 9. Native bridge controls from Swift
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
            if (!isActive) {
              setTimeout(syncFeedThumbnails, 120);
              setTimeout(ensureTopbarSettingsButton, 150);
            } else {
              setTimeout(anchorWatchFilterChips, 250);
            }
          };

          // Capture ALL play attempts in WebView when native player (expanded, mini, or PiP) owns audio
          document.addEventListener('play', function(e) {
            if (!e.target || (e.target.tagName !== 'VIDEO' && e.target.tagName !== 'AUDIO')) return;
            if ((window.__lumenConfig.nativePlayerActive || window.__lumenConfig.nativeAudioBlocking) && !window.__lumenConfig.isShorts) {
              try {
                e.target.pause();
                e.target.muted = true;
              } catch (err) {}
            }
          }, true);

          document.addEventListener('playing', function(e) {
            if (!e.target || (e.target.tagName !== 'VIDEO' && e.target.tagName !== 'AUDIO')) return;
            if ((window.__lumenConfig.nativePlayerActive || window.__lumenConfig.nativeAudioBlocking) && !window.__lumenConfig.isShorts) {
              try {
                e.target.pause();
                e.target.muted = true;
              } catch (err) {}
            }
          }, true);

          // 10. SPA Route Monitor
          let lastRouteKey = '';
          function checkRoute() {
            try {
              const u = new URL(location.href);
              const path = u.pathname;
              const vid = u.searchParams.get('v');
              const routeKey = path + '|' + (vid || '');
              const isShorts = path.startsWith('/shorts');
              const isWatch = (path === '/watch' && !!vid && /^[a-zA-Z0-9_-]{11}$/.test(vid));

              window.__lumenConfig.isShorts = isShorts;
              document.documentElement.classList.toggle('lumen-shorts-route', isShorts);
              document.documentElement.classList.toggle('lumen-watch-route', isWatch);
              if (isShorts) {
                document.documentElement.classList.remove('lumen-native-active');
                document.documentElement.classList.remove('lumen-audio-blocking');
              }

              if (routeKey !== lastRouteKey) {
                lastRouteKey = routeKey;
                inspectInitialPlayer();

                if (isWatch) {
                  send({ type: 'watchVideo', videoId: vid });
                  setTimeout(anchorWatchFilterChips, 350);
                  setTimeout(anchorWatchFilterChips, 1200);
                } else if (isShorts) {
                  send({ type: 'enterShorts' });
                  setTimeout(manageShortsSlides, 300);
                } else {
                  send({ type: 'leaveWatch' });
                  if (window.__lumenConfig.nativeAudioBlocking) {
                    silenceAllWebMedia(true);
                  }
                  setTimeout(syncFeedThumbnails, 200);
                  setTimeout(ensureTopbarSettingsButton, 200);
                  if (path.startsWith('/feed/library') || path.startsWith('/feed/you')) {
                    setTimeout(syncYouTabHistoryShelf, 350);
                    setTimeout(syncYouTabHistoryShelf, 1100);
                  }
                }
              } else {
                if (isShorts) manageShortsSlides();
                else if (isWatch) anchorWatchFilterChips();
                else {
                  ensureTopbarSettingsButton();
                  if (window.__lumenConfig.nativeAudioBlocking) silenceAllWebMedia(false);
                  if (historyDirtyForYouTab && (path.startsWith('/feed/library') || path.startsWith('/feed/you'))) {
                    syncYouTabHistoryShelf();
                  }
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
          window.addEventListener('scroll', () => {
            if (window.__lumenConfig.isShorts) manageShortsSlides();
          }, { passive: true });

          setInterval(checkRoute, 450);
          setTimeout(checkRoute, 100);
          setTimeout(ensureTopbarSettingsButton, 500);

          // Timestamp links in comments/description seek the native player directly
          document.addEventListener('click', function(e) {
            if (!window.__lumenConfig.nativePlayerActive) return;
            const link = e.target && e.target.closest ? e.target.closest('a[href*="t="]') : null;
            if (link) {
              try {
                const u = new URL(link.href, location.origin);
                const tStr = u.searchParams.get('t');
                const vId = u.searchParams.get('v');
                const curVid = new URL(location.href).searchParams.get('v');
                if (tStr && (!vId || vId === curVid)) {
                  const sec = parseInt(tStr.replace(/s$/i, ''), 10);
                  if (!isNaN(sec)) {
                    e.preventDefault();
                    e.stopPropagation();
                    send({ type: 'seek', seconds: sec });
                  }
                }
              } catch (err) {}
            }
          }, true);
        })();
        """
    }
}
