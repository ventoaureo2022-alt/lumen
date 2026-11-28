import Foundation

enum AdBlockEngine {
    /// WebKit-native content blocker rules (zero JS overhead, blocks ads & trackers before network load).
    /// NOTE: /ptracking, /api/stats/playback, and /api/stats/watchtime remain allowed
    /// so YouTube watch history synchronizes in real time to the "Perfil" tab.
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
        "trigger": { "url-filter": ".*adservice\\\\.google\\\\..*" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": ".*google-analytics\\\\.com.*" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": ".*googletagmanager\\\\.com.*" },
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
        "trigger": { "url-filter": ".*youtube\\\\.com/api/stats/atr.*" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": ".*youtube\\\\.com/get_midroll_.*" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": ".*youtube\\\\.com/pcs/activeview.*" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": ".*youtube\\\\.com/youtubei/v1/log_event.*" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": ".*play\\\\.google\\\\.com/log.*" },
        "action": { "type": "block" }
      }
    ]
    """

    static func buildInjectionScript(
        adBlockEnabled: Bool,
        backgroundAudioEnabled: Bool,
        preferredQuality: VideoQuality = .p720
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
            '1080p': { token: 'hd1080',  height: 1080 },
            'auto':  { token: 'default', height: 720 }
          };

          const TOKEN_TO_BADGE = {
            'tiny': '144p',
            'small': '240p',
            'medium': '360p',
            'large': '480p',
            'hd720': '720p',
            'hd1080': '1080p',
            'hd1440': '1440p',
            'hd2160': '2160p',
            'highres': '2160p'
          };

          window.__lumenConfig = {
            adBlock: \(adFlag),
            bgAudio: \(bgFlag),
            preferredQuality: '\(qRaw)',
            nativePlayerActive: false,
            nativeAudioBlocking: false,
            isShorts: false
          };

          const trackingMap = new Map();
          const RECENT_HISTORY_KEY = '__lumen_recent_history_v1';
          let historyDirtyForProfileTab = false;
          let shortsRafId = 0;

          function send(payload) {
            try {
              window.webkit.messageHandlers.lumenBridge.postMessage(payload);
            } catch (e) {}
          }

          // 1. Preconnect / DNS-prefetch critical origins for instant video & thumbnail startup
          function injectResourceHints() {
            const head = document.head || document.documentElement;
            if (!head || document.getElementById('lumen-hints')) return;
            const frag = document.createDocumentFragment();
            const marker = document.createElement('meta');
            marker.id = 'lumen-hints';
            frag.appendChild(marker);
            const origins = [
              'https://i.ytimg.com',
              'https://manifest.googlevideo.com',
              'https://www.youtube.com',
              'https://sponsor.ajay.app'
            ];
            for (const href of origins) {
              const p = document.createElement('link');
              p.rel = 'preconnect';
              p.href = href;
              p.crossOrigin = 'anonymous';
              frag.appendChild(p);
              const d = document.createElement('link');
              d.rel = 'dns-prefetch';
              d.href = href;
              frag.appendChild(d);
            }
            head.appendChild(frag);
          }

          // 2. Persist preferred quality & prefer hardware H.264/HEVC over software VP9/AV1
          function persistQualityStorage(qRaw) {
            try {
              const qInfo = QUALITY_MAP[qRaw] || QUALITY_MAP['720p'];
              const exp = Date.now() + 30 * 24 * 3600 * 1000;
              localStorage.setItem('yt-player-quality', JSON.stringify({
                data: JSON.stringify({ quality: qInfo.height, previousQuality: qInfo.height }),
                expiration: exp,
                creation: Date.now()
              }));
            } catch (e) {}
          }
          persistQualityStorage(window.__lumenConfig.preferredQuality);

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

          // 3. movie_player API interception (setPlaybackQualityRange & setPlaybackQuality)
          // Forces chosen quality on start & hot-switches without ever getting stuck at 360p
          function resolveTargetToken(mp, qRaw) {
            const desired = (QUALITY_MAP[qRaw] || QUALITY_MAP['720p']).token;
            if (desired === 'default') return 'default';
            if (!mp || typeof mp.getAvailableQualityLevels !== 'function') return desired;
            const avail = mp.getAvailableQualityLevels() || [];
            if (!avail.length) return desired;
            if (avail.includes(desired)) return desired;
            const order = ['hd2160', 'hd1440', 'hd1080', 'hd720', 'large', 'medium', 'small', 'tiny'];
            const idx = order.indexOf(desired);
            if (idx >= 0) {
              for (let i = idx; i < order.length; i++) {
                if (avail.includes(order[i])) return order[i];
              }
              for (let i = idx - 1; i >= 0; i--) {
                if (avail.includes(order[i])) return order[i];
              }
            }
            return avail[0];
          }

          function reportActualWebQuality(mp) {
            try {
              let label = '';
              let height = 0;
              const v = document.querySelector('video');
              if (v && v.videoHeight > 60) {
                height = v.videoHeight;
                if (height < 200) label = '144p';
                else if (height < 300) label = '240p';
                else if (height < 420) label = '360p';
                else if (height < 600) label = '480p';
                else if (height < 900) label = '720p';
                else if (height < 1260) label = '1080p';
                else if (height < 1800) label = '1440p';
                else label = '2160p';
              } else if (mp && typeof mp.getPlaybackQuality === 'function') {
                const cur = mp.getPlaybackQuality();
                if (cur && TOKEN_TO_BADGE[cur]) label = TOKEN_TO_BADGE[cur];
              }
              if (label) {
                send({ type: 'webActualQuality', label, height });
              }
            } catch (e) {}
          }

          function applyMoviePlayerQuality(qRaw) {
            const qualityKey = qRaw || window.__lumenConfig.preferredQuality || '720p';
            persistQualityStorage(qualityKey);
            try {
              const mp = document.getElementById('movie_player') || document.querySelector('.html5-video-player');
              if (!mp) return;
              const target = resolveTargetToken(mp, qualityKey);
              if (typeof mp.setPlaybackQualityRange === 'function') {
                if (target === 'default') {
                  mp.setPlaybackQualityRange('hd720', 'hd1080');
                } else {
                  mp.setPlaybackQualityRange(target, target);
                }
              }
              if (typeof mp.setPlaybackQuality === 'function' && target !== 'default') {
                mp.setPlaybackQuality(target);
              }
              if (!mp.__lumenQualityHooked && typeof mp.addEventListener === 'function') {
                mp.__lumenQualityHooked = true;
                const enforce = () => {
                  const pref = window.__lumenConfig.preferredQuality || '720p';
                  const t = resolveTargetToken(mp, pref);
                  const cur = typeof mp.getPlaybackQuality === 'function' ? mp.getPlaybackQuality() : '';
                  if (t !== 'default' && cur && cur !== t) {
                    try {
                      if (typeof mp.setPlaybackQualityRange === 'function') mp.setPlaybackQualityRange(t, t);
                      if (typeof mp.setPlaybackQuality === 'function') mp.setPlaybackQuality(t);
                    } catch (err) {}
                  }
                  reportActualWebQuality(mp);
                };
                mp.addEventListener('onStateChange', function(state) {
                  if (state === 1 || state === 3) {
                    setTimeout(enforce, 150);
                  }
                });
                mp.addEventListener('onPlaybackQualityChange', function() {
                  setTimeout(enforce, 200);
                });
              }
              reportActualWebQuality(mp);
            } catch (e) {}
          }

          window.__lumenSetPreferredQuality = function(qRaw) {
            window.__lumenConfig.preferredQuality = qRaw || '720p';
            applyMoviePlayerQuality(window.__lumenConfig.preferredQuality);
          };

          // 4. Background playback visibility protection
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

          // 5. Ad stripping + capture playbackTracking URLs for real-time watch history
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

          function inspectInitialPlayer() {
            try {
              if (window.ytInitialPlayerResponse) {
                captureTracking(window.ytInitialPlayerResponse);
              }
            } catch (e) {}
          }

          // 6. Master CSS Layer:
          //    - Zero YouTube visual branding (hides YouTube/Premium topbar & classic pivot bar)
          //    - WatchPage + Comments panel flush under native player (zero black gap, full bottom scroll)
          //    - Display Zoom & Safe Area responsive spacing via --lumen-safe-bottom / --lumen-dock-inset
          //    - 3-layer Shorts stack lifted cleanly above Liquid Glass floating dock
          function injectCSS() {
            if (document.getElementById('lumen-style')) return;
            const style = document.createElement('style');
            style.id = 'lumen-style';
            style.textContent = `
              :root {
                color-scheme: dark !important;
                --lumen-bg: #08090e;
                --lumen-safe-bottom: env(safe-area-inset-bottom, 0px);
                --lumen-dock-inset: 92px;
              }

              html, body, ytm-app, #app, .page-container {
                background-color: #08090e !important;
                color: #f4f6fb;
                -webkit-text-size-adjust: 100% !important;
                overflow-x: hidden !important;
              }

              /* ==============================================================
                 ZERO YOUTUBE VISUAL IDENTITY
                 Hide YouTube/Premium top header, logos, and classic bottom bar
                 (Replaced by Lumen Native SwiftUI Liquid Glass TopBar & Dock)
                 ============================================================== */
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

              /* Remove YouTube's hardcoded 48px header offset & 48px pivot bar offset */
              ytm-app,
              ytm-app#app,
              .page-container,
              ytm-browse {
                padding-top: 0 !important;
                margin-top: 0 !important;
              }

              /* Ensure sticky filter chips on Home / Subscriptions sit cleanly at top=0 */
              ytm-browse ytm-feed-filter-chip-bar-renderer,
              ytm-browse .feed-filter-chip-bar-renderer,
              ytm-browse .chip-bar-container {
                top: 0 !important;
                background: rgba(8, 9, 14, 0.92) !important;
                backdrop-filter: blur(18px) !important;
                -webkit-backdrop-filter: blur(18px) !important;
              }

              /* Bottom clearance so feed cards never hide behind Liquid Glass Dock / Mini-player */
              html:not(.lumen-shorts-route):not(.lumen-native-active) ytm-browse,
              html:not(.lumen-shorts-route):not(.lumen-native-active) ytm-search,
              html:not(.lumen-shorts-route):not(.lumen-native-active) .page-container {
                padding-bottom: calc(var(--lumen-dock-inset, 92px) + 18px) !important;
                box-sizing: border-box !important;
              }

              /* Rounded Liquid Glass card thumbnails */
              .media-item-thumbnail-container,
              ytm-thumbnail-cover,
              .video-thumbnail-container-large {
                border-radius: 14px !important;
                overflow: hidden !important;
              }

              /* ==============================================================
                 WATCH PAGE: Eliminate dead black gap under Native Player
                 ============================================================== */
              html.lumen-native-active #player-container-id,
              html.lumen-native-active .player-container,
              html.lumen-native-active .player-size,
              html.lumen-native-active .player-placeholder,
              html.lumen-native-active ytm-player-microformat-renderer {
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
                padding-bottom: calc(24px + var(--lumen-safe-bottom, 0px)) !important;
                box-sizing: border-box !important;
              }

              html.lumen-watch-route.lumen-audio-blocking #player-container-id,
              html.lumen-watch-route.lumen-audio-blocking .player-placeholder {
                display: none !important;
                height: 0 !important;
              }

              /* ==============================================================
                 COMMENTS & ENGAGEMENT PANELS FIX (Standard + Display Zoom):
                 WebView starts strictly below the native 16:9 player, so
                 ytm-engagement-panel MUST anchor at top: 0 -> bottom: 0
                 (eliminates YouTube's hardcoded 296px top black gap & bottom clip)
                 ============================================================== */
              html.lumen-native-active ytm-engagement-panel,
              html.lumen-native-active panel-container > ytm-engagement-panel {
                position: fixed !important;
                top: 0 !important;
                bottom: 0 !important;
                left: 0 !important;
                right: 0 !important;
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

              /* Anchor ALL WatchPage filter/category chips strictly in normal scroll flow (never float over cards!) */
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
              html.lumen-watch-route .chip-bar-contents,
              html.lumen-watch-route .sticky-player-header,
              html.lumen-watch-route [class*="ChipBar"],
              html.lumen-watch-route [class*="chip-bar"],
              html.lumen-watch-route [class*="chipCloud"],
              html.lumen-watch-route [class*="ChipCloud"],
              html.lumen-watch-route [class*="FilterChip"],
              html.lumen-watch-route [class*="stickyHeader"],
              html.lumen-watch-route [class*="StickyHeader"],
              ytm-watch ytm-feed-filter-chip-bar-renderer,
              ytm-watch ytm-related-chip-cloud-renderer,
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
                bottom: auto !important;
                left: auto !important;
                right: auto !important;
                transform: none !important;
                z-index: 1 !important;
                background-color: #08090e !important;
              }

              /* WatchPage 2-line title + clean views/...más row (Standard & Display Zoom) */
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

              /* Home feed: suppress autoplay inline previews when native audio is active */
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
                 SHORTS: Strict 3-layer stack lifted cleanly above Liquid Glass Dock
                 ============================================================== */
              body.page-shorts div.layer.video-playback,
              html.lumen-shorts-route div.layer.video-playback {
                z-index: 1 !important;
              }

              body.page-shorts div.layer.video-playback::after,
              html.lumen-shorts-route div.layer.video-playback::after {
                content: "" !important;
                position: absolute !important;
                left: 0 !important;
                right: 0 !important;
                bottom: 0 !important;
                height: 240px !important;
                background: linear-gradient(
                  to top,
                  rgba(8, 9, 14, 0.84) 0%,
                  rgba(8, 9, 14, 0.34) 55%,
                  rgba(8, 9, 14, 0) 100%
                ) !important;
                pointer-events: none !important;
                z-index: 10 !important;
              }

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

              body.page-shorts .overlay-layer,
              html.lumen-shorts-route .overlay-layer {
                pointer-events: none !important;
                z-index: 25 !important;
              }

              body.page-shorts div.layer.touch-controls,
              html.lumen-shorts-route div.layer.touch-controls {
                pointer-events: auto !important;
                padding-bottom: calc(var(--lumen-dock-inset, 84px) + 8px) !important;
                box-sizing: border-box !important;
              }

              body.page-shorts .ytp-caption-window-container,
              html.lumen-shorts-route .ytp-caption-window-container,
              body.page-shorts .caption-window {
                bottom: calc(var(--lumen-dock-inset, 84px) + 148px) !important;
                top: auto !important;
                z-index: 35 !important;
                pointer-events: none !important;
              }

              html.lumen-shorts-route ytm-engagement-panel-section-list-renderer {
                z-index: 80 !important;
                background-color: rgba(14, 15, 22, 0.96) !important;
              }

              /* ==============================================================
                 AD, PREMIUM UPSELL & YOUTUBE PROMO BLOCKING
                 ============================================================== */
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

              /* Instant synced history card styling in "Perfil" tab */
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

          function onDOMReady() {
            injectResourceHints();
            injectCSS();
          }

          if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', onDOMReady, { once: true });
          } else {
            onDOMReady();
          }

          // 7. Strict WebView media silencing & feed thumbnail integrity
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
              document.querySelectorAll('ytm-video-preview video, #inline-preview-player video').forEach(v => {
                try {
                  v.pause();
                  v.muted = true;
                  v.removeAttribute('src');
                  v.load();
                } catch (e) {}
              });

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

          // 8. Shorts Memory Cleanup, Next-Short Preload & Recovery (RAF-throttled)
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
                  if (vid) {
                    try { vid.preload = 'auto'; } catch (e) {}
                  }
                } else if (delta === 0) {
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

          // 9. Real-Time Watch History Sync (authenticated beacons + Trusted-Types-safe Perfil shelf)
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
              historyDirtyForProfileTab = true;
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
            const author = info.author || fallbackAuthor || 'Lumen';
            const progress = duration > 0 ? Math.min(1, Math.max(0.05, currentTime / duration)) : 0.15;

            saveRecentHistory({ videoId, title, author, progress, watchedAt: Date.now() });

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

          function syncProfileHistoryShelf() {
            const path = location.pathname;
            if (!path.startsWith('/feed/library') && !path.startsWith('/feed/you')) return;
            const recent = readRecentHistory();
            if (!recent.length) return;

            const shelves = [...document.querySelectorAll('ytm-shelf-renderer, ytm-horizontal-card-list-renderer, ytm-item-section-renderer')];
            const historyShelf = shelves.find(s => /historial|history/i.test((s.querySelector('h2, .shelf-title, .section-title, span')?.textContent || '')));
            if (!historyShelf) return;

            const scroller = historyShelf.querySelector('.horizontal-list, ytm-horizontal-list-renderer, .items, [role="list"]');
            if (!scroller) return;

            const existingHrefs = new Set(
              [...scroller.querySelectorAll('a[href*="/watch?v="]')].map(a => {
                try { return new URL(a.href, location.origin).searchParams.get('v'); } catch { return ''; }
              })
            );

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
            historyDirtyForProfileTab = false;
          }

          // 10. Native Bridge Controls from Swift
          window.__lumenSetNativePlayerActive = function(active, audioBlocking) {
            const isActive = Boolean(active);
            const isBlocking = (typeof audioBlocking === 'boolean') ? audioBlocking : isActive;
            window.__lumenConfig.nativePlayerActive = isActive;
            window.__lumenConfig.nativeAudioBlocking = isBlocking;

            document.documentElement.classList.toggle('lumen-native-active', isActive && !window.__lumenConfig.isShorts);
            document.documentElement.classList.toggle('lumen-audio-blocking', isBlocking && !window.__lumenConfig.isShorts);

            if (isActive || (isBlocking && !window.__lumenConfig.isShorts)) {
              silenceAllWebMedia(true);
            } else {
              setTimeout(syncFeedThumbnails, 120);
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

          window.__lumenPauseAllMedia = function() {
            silenceAllWebMedia(false);
          };

          // Single deduplicated capture listener preventing dual audio + enforcing quality on WebView playback
          document.addEventListener('play', function(e) {
            const el = e.target;
            if (!el || (el.tagName !== 'VIDEO' && el.tagName !== 'AUDIO')) return;
            if ((window.__lumenConfig.nativePlayerActive || window.__lumenConfig.nativeAudioBlocking) && !window.__lumenConfig.isShorts) {
              try {
                el.pause();
                el.muted = true;
              } catch (err) {}
            } else {
              applyMoviePlayerQuality(window.__lumenConfig.preferredQuality);
            }
          }, true);

          // 11. Event-Driven SPA Route Monitor (zero high-frequency layout thrashing)
          let lastRouteKey = '';
          function classifyTab(path) {
            if (path.startsWith('/shorts')) return 'shorts';
            if (path.startsWith('/feed/subscriptions')) return 'subscriptions';
            if (path.startsWith('/feed/library') || path.startsWith('/feed/you')) return 'profile';
            if (path === '/' || path === '') return 'home';
            return '';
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
                inspectInitialPlayer();
                send({ type: 'routeChanged', tab, isShorts, isWatch, path });

                if (isWatch) {
                  send({ type: 'watchVideo', videoId: vid });
                  setTimeout(() => applyMoviePlayerQuality(window.__lumenConfig.preferredQuality), 400);
                  setTimeout(unstickWatchChipAncestors, 450);
                  setTimeout(unstickWatchChipAncestors, 1300);
                } else if (isShorts) {
                  send({ type: 'enterShorts' });
                  setTimeout(manageShortsSlides, 280);
                  setTimeout(() => applyMoviePlayerQuality(window.__lumenConfig.preferredQuality), 500);
                } else {
                  send({ type: 'leaveWatch' });
                  if (window.__lumenConfig.nativeAudioBlocking) {
                    silenceAllWebMedia(true);
                  }
                  setTimeout(syncFeedThumbnails, 180);
                  if (tab === 'profile') {
                    setTimeout(syncProfileHistoryShelf, 350);
                    setTimeout(syncProfileHistoryShelf, 1100);
                  }
                }
              } else if (historyDirtyForProfileTab && tab === 'profile') {
                syncProfileHistoryShelf();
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
          window.addEventListener('yt-navigate-finish', () => setTimeout(checkRoute, 40));
          // Lightweight RAF-throttled un-sticker for WatchPage category chips ("Todos", "Rockstar", etc.)
          // Searches the entire watch document (NOT restricted to ytm-watch!) excluding engagement panels.
          let watchChipsRafId = 0;
          function unstickWatchChipAncestors() {
            if (!document.documentElement.classList.contains('lumen-watch-route')) return;
            try {
              const sampleChips = document.querySelectorAll(
                'chip-shape, yt-chip-cloud-chip-renderer, ytm-chip-cloud-chip-renderer, ytm-related-chip-cloud-renderer, ytm-feed-filter-chip-bar-renderer, yt-chip-bar-view-model, chip-bar-view-model, [class*="chip-bar"], [class*="ChipBar"], [role="tab"]'
              );
              const seen = new Set();
              sampleChips.forEach(chip => {
                if (chip.closest('ytm-engagement-panel')) return;
                let p = chip;
                for (let depth = 0; depth < 8 && p && p !== document.body && p !== document.documentElement; depth++) {
                  if (seen.has(p)) { p = p.parentElement; continue; }
                  seen.add(p);
                  if (p.tagName === 'YTM-ENGAGEMENT-PANEL') break;
                  const cs = getComputedStyle(p);
                  if (cs.position === 'fixed' || cs.position === 'sticky') {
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

          window.addEventListener('scroll', () => {
            if (window.__lumenConfig.isShorts) {
              if (shortsRafId) return;
              shortsRafId = requestAnimationFrame(() => {
                shortsRafId = 0;
                manageShortsSlides();
              });
            } else if (document.documentElement.classList.contains('lumen-watch-route')) {
              if (watchChipsRafId) return;
              watchChipsRafId = requestAnimationFrame(() => {
                watchChipsRafId = 0;
                unstickWatchChipAncestors();
              });
            }
          }, { passive: true });

          // Low-frequency fallback only (1200ms) for SPA edge cases
          setInterval(checkRoute, 1200);
          setTimeout(checkRoute, 80);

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
