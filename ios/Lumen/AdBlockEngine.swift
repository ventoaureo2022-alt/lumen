import Foundation

enum AdBlockEngine {
    /// Compiled natively by Apple WebKit (C++ speed, zero JS overhead) to block YouTube ads & telemetry.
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

    /// High-performance, event-driven script:
    /// - Zero heavy browse JSON cloning (keeps 120Hz ProMotion scrolling silky fast)
    /// - Strips player ads from /youtubei/v1/player + ytInitialPlayerResponse
    /// - Liquid Glass Obsidian CSS theme + hides "Open App" & Premium banners
    /// - Automatic native iOS PiP when leaving the app + Lock Screen background audio
    /// - Lightweight event-driven SponsorBlock
    static func buildInjectionScript(
        adBlockEnabled: Bool,
        backgroundAudioEnabled: Bool,
        autoPiPEnabled: Bool,
        sponsorBlockEnabled: Bool,
        playbackRate: Double
    ) -> String {
        let adFlag = adBlockEnabled ? "true" : "false"
        let bgFlag = backgroundAudioEnabled ? "true" : "false"
        let pipFlag = autoPiPEnabled ? "true" : "false"
        let sbFlag = sponsorBlockEnabled ? "true" : "false"
        let rateStr = String(format: "%.2f", playbackRate)

        return """
        (function() {
          if (window.__lumenInjected) {
            Object.assign(window.__lumenConfig, {
              adBlock: \(adFlag),
              bgAudio: \(bgFlag),
              autoPiP: \(pipFlag),
              sponsorBlock: \(sbFlag),
              rate: \(rateStr)
            });
            return;
          }
          window.__lumenInjected = true;
          window.__lumenConfig = {
            adBlock: \(adFlag),
            bgAudio: \(bgFlag),
            autoPiP: \(pipFlag),
            sponsorBlock: \(sbFlag),
            rate: \(rateStr)
          };

          function postToast(msg) {
            try {
              window.webkit.messageHandlers.lumenBridge.postMessage({ type: 'toast', message: String(msg) });
            } catch (e) {}
          }

          // 1. Keep playback alive in background & screen lock (never pauses when minimizing)
          try {
            const origHidden = Object.getOwnPropertyDescriptor(Document.prototype, 'hidden');
            const origVis = Object.getOwnPropertyDescriptor(Document.prototype, 'visibilityState');
            Object.defineProperty(document, 'hidden', {
              configurable: true,
              get: function() {
                if (window.__lumenConfig.bgAudio) return false;
                return origHidden && origHidden.get ? origHidden.get.call(document) : false;
              }
            });
            Object.defineProperty(document, 'visibilityState', {
              configurable: true,
              get: function() {
                if (window.__lumenConfig.bgAudio) return 'visible';
                return origVis && origVis.get ? origVis.get.call(document) : 'visible';
              }
            });
            document.addEventListener('visibilitychange', function(e) {
              if (window.__lumenConfig.bgAudio) e.stopImmediatePropagation();
            }, true);
            window.addEventListener('pagehide', function(e) {
              if (window.__lumenConfig.bgAudio) e.stopImmediatePropagation();
            }, true);
          } catch (e) {}

          // 2. Fast surgical ad stripping ONLY on player/reel JSON (keeps browsing 120fps)
          function stripPlayerAds(obj) {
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
                const clone = resp.clone();
                const json = await clone.json();
                stripPlayerAds(json);
                return new Response(JSON.stringify(json), {
                  status: resp.status,
                  statusText: resp.statusText,
                  headers: resp.headers
                });
              } catch (e) {
                return resp;
              }
            }
            return resp;
          };

          try {
            let _ytInit;
            Object.defineProperty(window, 'ytInitialPlayerResponse', {
              configurable: true,
              get: function() { return _ytInit; },
              set: function(v) {
                _ytInit = window.__lumenConfig.adBlock ? stripPlayerAds(v) : v;
              }
            });
          } catch (e) {}

          // 3. Lumen Obsidian Liquid Glass Theme + Hide ALL Ads, "Open App" & Premium Popups
          function injectLumenTheme() {
            if (document.getElementById('lumen-style')) return;
            const style = document.createElement('style');
            style.id = 'lumen-style';
            style.textContent = `
              :root {
                --lumen-bg: #08090e;
                --lumen-coral: #ff3b5c;
              }
              html, body, ytm-app, .page-container {
                background-color: #08090e !important;
                -webkit-text-size-adjust: 100% !important;
              }
              /* Frosted Liquid Glass header & bottom bar */
              ytm-mobile-topbar-renderer,
              .mobile-topbar-header,
              ytm-pivot-bar-renderer {
                background: rgba(14, 15, 22, 0.78) !important;
                backdrop-filter: blur(24px) saturate(180%) !important;
                -webkit-backdrop-filter: blur(24px) saturate(180%) !important;
                border-color: rgba(255, 255, 255, 0.08) !important;
              }
              /* Crisp rounded cards & coral progress bar */
              .media-item-thumbnail-container,
              ytm-thumbnail-cover,
              .video-thumbnail-container-large {
                border-radius: 14px !important;
                overflow: hidden !important;
              }
              .ytp-play-progress,
              .progress-bar-played,
              .ytm-progress-bar-played {
                background: linear-gradient(90deg, #ff5e3a, #ff2a68) !important;
              }
              /* Hide ALL ad slots, Premium upsells & "Open in YouTube App" nags */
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
              .open-app-button,
              a[href*="intent://"],
              ytm-mobile-topbar-renderer .topbar-menu-button-avatar-button + * {
                display: none !important;
              }
            `;
            (document.head || document.documentElement).appendChild(style);
          }

          if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', injectLumenTheme, { once: true });
          } else {
            injectLumenTheme();
          }

          // 4. Event-Driven Video Engine (Fast PiP prep, Ad Safety Net, Speed & SponsorBlock)
          const sbCache = new Map();
          const sbSkipped = new Set();
          const boundVideos = new WeakSet();

          function getVideoId() {
            try {
              const u = new URL(location.href);
              if (u.searchParams.get('v')) return u.searchParams.get('v');
              const m = u.pathname.match(/\\/shorts\\/([a-zA-Z0-9_-]{11})/);
              return m ? m[1] : null;
            } catch (e) { return null; }
          }

          async function fetchSB(vid) {
            if (!vid || sbCache.has(vid)) return;
            sbCache.set(vid, []);
            try {
              const cats = encodeURIComponent(JSON.stringify(['sponsor', 'selfpromo', 'intro', 'outro']));
              const r = await origFetch('https://sponsor.ajay.app/api/skipSegments?videoID=' + vid + '&categories=' + cats);
              if (!r.ok) return;
              const arr = await r.json();
              if (Array.isArray(arr)) {
                sbCache.set(vid, arr.map(s => ({ id: s.UUID, start: s.segment[0], end: s.segment[1] })));
              }
            } catch (e) {}
          }

          function activeVideo() {
            const vids = Array.from(document.querySelectorAll('video'));
            return vids.find(v => !v.paused && v.readyState >= 2) ||
                   document.querySelector('video.html5-main-video') ||
                   vids[0] || null;
          }

          function bindVideo(video) {
            if (!video || boundVideos.has(video)) return;
            boundVideos.add(video);

            // Ensure iOS native PiP & AirPlay are ALWAYS unlocked on every video
            video.disablePictureInPicture = false;
            video.setAttribute('playsinline', '');
            video.setAttribute('webkit-playsinline', '');
            video.setAttribute('x-webkit-airplay', 'allow');

            video.addEventListener('playing', function() {
              video.disablePictureInPicture = false;
              if (window.__lumenConfig.rate && !location.pathname.startsWith('/shorts/')) {
                if (Math.abs(video.playbackRate - window.__lumenConfig.rate) > 0.01) {
                  video.playbackRate = window.__lumenConfig.rate;
                }
              }
              if (window.__lumenConfig.sponsorBlock) {
                const vid = getVideoId();
                if (vid) fetchSB(vid);
              }
            });

            video.addEventListener('timeupdate', function() {
              // Fast ad safety net if an ad ever slips through
              if (window.__lumenConfig.adBlock) {
                const player = document.querySelector('.html5-video-player');
                if (player && player.classList.contains('ad-showing')) {
                  video.muted = true;
                  if (isFinite(video.duration) && video.duration > 0) video.currentTime = video.duration;
                  const skip = document.querySelector('.ytp-ad-skip-button, .ytp-ad-skip-button-modern, .ytp-skip-ad-button');
                  if (skip) skip.click();
                  return;
                }
              }
              // Event-driven SponsorBlock
              if (window.__lumenConfig.sponsorBlock) {
                const vid = getVideoId();
                const segs = vid ? (sbCache.get(vid) || []) : [];
                const t = video.currentTime;
                for (let i = 0; i < segs.length; i++) {
                  const s = segs[i];
                  if (sbSkipped.has(s.id)) continue;
                  if (t >= s.start && t < s.end - 0.4) {
                    sbSkipped.add(s.id);
                    video.currentTime = s.end;
                    postToast('Sponsor saltado (+' + Math.round(s.end - t) + 's)');
                    break;
                  }
                }
              }
            });
          }

          // Lightweight MutationObserver ONLY to bind newly created <video> tags
          const mo = new MutationObserver(function() {
            const v = activeVideo();
            if (v) bindVideo(v);
          });
          mo.observe(document.documentElement, { childList: true, subtree: true });

          // 5. Instant Automatic PiP when swiping Home / leaving Lumen!
          window.__lumenAutoPiPOnLeave = function() {
            if (!window.__lumenConfig.autoPiP) return;
            const v = activeVideo();
            if (!v || v.paused || v.ended || v.readyState < 2) return;
            v.disablePictureInPicture = false;
            try {
              if (typeof v.webkitSetPresentationMode === 'function') {
                if (v.webkitPresentationMode !== 'picture-in-picture') {
                  v.webkitSetPresentationMode('picture-in-picture');
                }
              } else if (typeof v.requestPictureInPicture === 'function' && !document.pictureInPictureElement) {
                v.requestPictureInPicture().catch(function(){});
              }
            } catch (e) {}
          };

          window.__lumenReturnFromPiP = function() {
            const v = activeVideo();
            if (!v) return;
            try {
              if (typeof v.webkitSetPresentationMode === 'function' && v.webkitPresentationMode === 'picture-in-picture') {
                v.webkitSetPresentationMode('inline');
              }
            } catch (e) {}
          };

          window.__lumenTogglePiP = function() {
            const v = activeVideo();
            if (!v) {
              postToast('Reproduce un vídeo primero');
              return;
            }
            v.disablePictureInPicture = false;
            if (v.paused) v.play().catch(function(){});
            try {
              if (typeof v.webkitSetPresentationMode === 'function') {
                const next = v.webkitPresentationMode === 'picture-in-picture' ? 'inline' : 'picture-in-picture';
                v.webkitSetPresentationMode(next);
              } else if (typeof v.requestPictureInPicture === 'function') {
                if (document.pictureInPictureElement) document.exitPictureInPicture();
                else v.requestPictureInPicture();
              }
            } catch (e) {
              postToast('Inicia el vídeo para activar PiP');
            }
          };

          window.__lumenPauseAll = function() {
            document.querySelectorAll('video, audio').forEach(function(m) {
              try { m.pause(); } catch (e) {}
            });
          };
        })();
        """
    }
}
