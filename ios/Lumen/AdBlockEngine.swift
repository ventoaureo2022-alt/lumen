import Foundation

enum AdBlockEngine {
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
        "trigger": { "url-filter": ".*youtube\\\\.com/ptracking.*" },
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

    /// High-performance script for YouTube mobile WebView:
    /// - Notifies native Swift AVPlayer immediately whenever a /watch?v= video opens or closes
    /// - Silences/hides YouTube's web video player while native Apple AVPlayer handles video + Automatic PiP + Background Audio
    /// - Forwards chapter/timestamp clicks directly to native AVPlayer
    /// - Strips ads from Shorts & feed with Liquid Glass Obsidian theme
    static func buildInjectionScript(
        adBlockEnabled: Bool,
        backgroundAudioEnabled: Bool
    ) -> String {
        let adFlag = adBlockEnabled ? "true" : "false"
        let bgFlag = backgroundAudioEnabled ? "true" : "false"

        return """
        (function() {
          if (window.__lumenInjected) return;
          window.__lumenInjected = true;
          window.__lumenConfig = {
            adBlock: \(adFlag),
            bgAudio: \(bgFlag),
            nativePlayerActive: false
          };

          function send(payload) {
            try {
              window.webkit.messageHandlers.lumenBridge.postMessage(payload);
            } catch (e) {}
          }

          // 1. Keep WebView media alive in background (for Shorts / fallback)
          try {
            Object.defineProperty(document, 'hidden', { configurable: true, get: () => false });
            Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => 'visible' });
            document.addEventListener('visibilitychange', e => { if (window.__lumenConfig.bgAudio) e.stopImmediatePropagation(); }, true);
            window.addEventListener('pagehide', e => { if (window.__lumenConfig.bgAudio) e.stopImmediatePropagation(); }, true);
          } catch (e) {}

          // 2. Strip ads from player / Shorts JSON responses
          function stripAds(obj) {
            if (!obj || typeof obj !== 'object') return obj;
            delete obj.adPlacements;
            delete obj.playerAds;
            delete obj.adSlots;
            delete obj.adBreakHeartbeatParams;
            return obj;
          }

          const origFetch = window.fetch;
          window.fetch = async function(input, init) {
            const url = typeof input === 'string' ? input : (input && input.url ? input.url : '');
            const resp = await origFetch.apply(this, arguments);
            if (!window.__lumenConfig.adBlock) return resp;
            if (url.includes('/youtubei/v1/player') || url.includes('/youtubei/v1/reel/reel_item_watch')) {
              try {
                const json = await resp.clone().json();
                stripAds(json);
                return new Response(JSON.stringify(json), { status: resp.status, statusText: resp.statusText, headers: resp.headers });
              } catch (e) { return resp; }
            }
            return resp;
          };

          // 3. Lumen Obsidian Liquid Glass Theme + Hide YouTube's web player when Native AVPlayer is active
          function injectCSS() {
            if (document.getElementById('lumen-style')) return;
            const style = document.createElement('style');
            style.id = 'lumen-style';
            style.textContent = `
              html, body, ytm-app, .page-container {
                background-color: #08090e !important;
                -webkit-text-size-adjust: 100% !important;
              }
              ytm-mobile-topbar-renderer,
              .mobile-topbar-header,
              ytm-pivot-bar-renderer {
                background: rgba(14, 15, 22, 0.80) !important;
                backdrop-filter: blur(24px) saturate(180%) !important;
                -webkit-backdrop-filter: blur(24px) saturate(180%) !important;
                border-color: rgba(255, 255, 255, 0.08) !important;
              }
              .media-item-thumbnail-container,
              ytm-thumbnail-cover,
              .video-thumbnail-container-large {
                border-radius: 14px !important;
                overflow: hidden !important;
              }
              /* When Native Apple AVPlayer is docked on top, collapse YouTube's duplicate web player smoothly */
              html.lumen-native-active #player-container-id,
              html.lumen-native-active .player-container,
              html.lumen-native-active ytm-player-microformat-renderer {
                display: none !important;
                height: 0 !important;
                min-height: 0 !important;
              }
              html.lumen-native-active ytm-watch {
                padding-top: 0 !important;
                margin-top: 0 !important;
              }
              /* Hide ALL ads, Premium upsells & Open App banners */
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
            `;
            (document.head || document.documentElement).appendChild(style);
          }

          if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', injectCSS, { once: true });
          else injectCSS();

          // Silence web <video> whenever native AVPlayer owns the current /watch video
          window.__lumenSetNativePlayerActive = function(active) {
            window.__lumenConfig.nativePlayerActive = Boolean(active);
            document.documentElement.classList.toggle('lumen-native-active', Boolean(active));
            if (active) {
              document.querySelectorAll('video').forEach(v => {
                try { v.pause(); v.muted = true; } catch (e) {}
              });
            }
          };

          // Prevent YouTube's hidden web video from playing audio behind native AVPlayer
          document.addEventListener('play', function(e) {
            if (window.__lumenConfig.nativePlayerActive && e.target && e.target.tagName === 'VIDEO') {
              try { e.target.pause(); e.target.muted = true; } catch (err) {}
            }
          }, true);

          // 4. Route detector (SPA navigation on m.youtube.com -> triggers Native AVPlayer instantly!)
          let lastRouteKey = '';
          function checkRoute() {
            try {
              const u = new URL(location.href);
              const path = u.pathname;
              const vid = u.searchParams.get('v');
              const routeKey = path + '|' + (vid || '');
              if (routeKey === lastRouteKey) return;
              lastRouteKey = routeKey;

              if (path === '/watch' && vid && /^[a-zA-Z0-9_-]{11}$/.test(vid)) {
                send({ type: 'watchVideo', videoId: vid });
              } else if (path.startsWith('/shorts')) {
                send({ type: 'enterShorts' });
              } else {
                send({ type: 'leaveWatch' });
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
          setInterval(checkRoute, 450);
          setTimeout(checkRoute, 100);

          // 5. Forward chapter / description timestamp clicks (e.g. ?t=125s or "02:05") directly to Native AVPlayer!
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
