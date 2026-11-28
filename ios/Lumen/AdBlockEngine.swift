import Foundation

enum AdBlockEngine {
    /// Compiled natively by Apple WebKit (WKContentRuleList) to drop YouTube ad & tracking requests before they load.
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

    /// Injected at document start: strips ads from YouTube's player/browse JSON, enables background playback,
    /// cleans promoted DOM slots, and integrates SponsorBlock.
    static func buildInjectionScript(
        adBlockEnabled: Bool,
        backgroundAudioEnabled: Bool,
        sponsorBlockEnabled: Bool,
        playbackRate: Double
    ) -> String {
        let adFlag = adBlockEnabled ? "true" : "false"
        let bgFlag = backgroundAudioEnabled ? "true" : "false"
        let sbFlag = sponsorBlockEnabled ? "true" : "false"
        let rateStr = String(format: "%.2f", playbackRate)

        return """
        (function() {
          if (window.__lumenInjected) {
            window.__lumenConfig.adBlock = \(adFlag);
            window.__lumenConfig.bgAudio = \(bgFlag);
            window.__lumenConfig.sponsorBlock = \(sbFlag);
            window.__lumenConfig.rate = \(rateStr);
            return;
          }
          window.__lumenInjected = true;
          window.__lumenConfig = {
            adBlock: \(adFlag),
            bgAudio: \(bgFlag),
            sponsorBlock: \(sbFlag),
            rate: \(rateStr)
          };

          function postToast(msg) {
            try {
              window.webkit.messageHandlers.lumenBridge.postMessage({ type: 'toast', message: String(msg) });
            } catch (e) {}
          }

          // 1. Background Audio Playback Unlock (prevents YouTube pausing on screen lock / app switch)
          try {
            const origHiddenDesc = Object.getOwnPropertyDescriptor(Document.prototype, 'hidden');
            const origVisDesc = Object.getOwnPropertyDescriptor(Document.prototype, 'visibilityState');
            Object.defineProperty(document, 'hidden', {
              configurable: true,
              get: function() {
                if (window.__lumenConfig.bgAudio) return false;
                return origHiddenDesc && origHiddenDesc.get ? origHiddenDesc.get.call(document) : false;
              }
            });
            Object.defineProperty(document, 'visibilityState', {
              configurable: true,
              get: function() {
                if (window.__lumenConfig.bgAudio) return 'visible';
                return origVisDesc && origVisDesc.get ? origVisDesc.get.call(document) : 'visible';
              }
            });
            document.addEventListener('visibilitychange', function(e) {
              if (window.__lumenConfig.bgAudio) {
                e.stopImmediatePropagation();
              }
            }, true);
            window.addEventListener('pagehide', function(e) {
              if (window.__lumenConfig.bgAudio) {
                e.stopImmediatePropagation();
              }
            }, true);
          } catch (e) {}

          // 2. Strip Ads from YouTube Innertube JSON responses (fetch interception)
          function stripAdsFromObject(obj) {
            if (!obj || typeof obj !== 'object') return obj;
            if (Array.isArray(obj)) {
              for (let i = obj.length - 1; i >= 0; i--) {
                const item = obj[i];
                if (item && typeof item === 'object' && (
                  item.adSlotRenderer ||
                  item.inFeedAdLayoutRenderer ||
                  item.promotedSparklesWebRenderer ||
                  item.promotedVideoRenderer ||
                  item.compactPromotedVideoRenderer ||
                  item.statementBannerRenderer ||
                  (item.richItemRenderer && item.richItemRenderer.content && item.richItemRenderer.content.adSlotRenderer)
                )) {
                  obj.splice(i, 1);
                } else {
                  stripAdsFromObject(item);
                }
              }
              return obj;
            }
            delete obj.adPlacements;
            delete obj.playerAds;
            delete obj.adSlots;
            delete obj.adBreakHeartbeatParams;
            for (const key of Object.keys(obj)) {
              const val = obj[key];
              if (val && typeof val === 'object') stripAdsFromObject(val);
            }
            return obj;
          }

          const origFetch = window.fetch;
          window.fetch = async function(input, init) {
            const url = typeof input === 'string' ? input : (input && input.url ? input.url : '');
            const resp = await origFetch.apply(this, arguments);
            if (!window.__lumenConfig.adBlock) return resp;
            if (url.includes('/youtubei/v1/player') || url.includes('/youtubei/v1/next') || url.includes('/youtubei/v1/browse') || url.includes('/youtubei/v1/reel/')) {
              try {
                const clone = resp.clone();
                const json = await clone.json();
                stripAdsFromObject(json);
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

          // Also clean initial SSR YouTube player response if present
          try {
            let _ytInitialPlayerResponse;
            Object.defineProperty(window, 'ytInitialPlayerResponse', {
              configurable: true,
              get: function() { return _ytInitialPlayerResponse; },
              set: function(val) {
                _ytInitialPlayerResponse = window.__lumenConfig.adBlock ? stripAdsFromObject(val) : val;
              }
            });
          } catch (e) {}

          // 3. Clean CSS: Hide promoted banners, YouTube Premium nags, and ad containers
          function injectCleanCSS() {
            if (document.getElementById('lumen-clean-css')) return;
            const style = document.createElement('style');
            style.id = 'lumen-clean-css';
            style.textContent = `
              ytm-promoted-sparkles-web-renderer,
              ytm-promoted-video-renderer,
              ytm-companion-ad-renderer,
              ytm-mealbar-promo-renderer,
              ytm-statement-banner-renderer,
              ad-slot-renderer,
              .ad-showing .video-ads,
              .ytp-ad-overlay-container,
              .ytp-ad-message-container,
              ytm-upsell-dialog-renderer,
              .ytm-autonav-bar-upsell {
                display: none !important;
              }
            `;
            (document.head || document.documentElement).appendChild(style);
          }

          // 4. SponsorBlock + Ad Safety Net + Playback Rate Enforcement
          const sbCache = new Map();
          const sbSkipped = new Set();

          function currentVideoId() {
            try {
              const u = new URL(location.href);
              if (u.searchParams.get('v')) return u.searchParams.get('v');
              const m = u.pathname.match(/\\/shorts\\/([a-zA-Z0-9_-]{11})/);
              return m ? m[1] : null;
            } catch (e) { return null; }
          }

          async function loadSponsorSegments(vid) {
            if (!vid || sbCache.has(vid)) return;
            sbCache.set(vid, []);
            try {
              const cats = encodeURIComponent(JSON.stringify(['sponsor', 'selfpromo', 'intro', 'outro']));
              const r = await origFetch('https://sponsor.ajay.app/api/skipSegments?videoID=' + vid + '&categories=' + cats);
              if (!r.ok) return;
              const arr = await r.json();
              if (Array.isArray(arr)) {
                sbCache.set(vid, arr.map(s => ({ id: s.UUID, start: s.segment[0], end: s.segment[1], cat: s.category })));
              }
            } catch (e) {}
          }

          setInterval(function() {
            injectCleanCSS();

            const video = document.querySelector('video.html5-main-video') || document.querySelector('video');
            if (!video) return;

            // Ad safety net: if an ad ever slips through, fast-forward and click skip immediately
            if (window.__lumenConfig.adBlock) {
              const playerEl = document.querySelector('.html5-video-player');
              if (playerEl && playerEl.classList.contains('ad-showing')) {
                video.muted = true;
                if (isFinite(video.duration) && video.duration > 0) {
                  video.currentTime = video.duration;
                }
                const skipBtn = document.querySelector('.ytp-ad-skip-button, .ytp-ad-skip-button-modern, .ytp-skip-ad-button');
                if (skipBtn) skipBtn.click();
                return;
              }
            }

            // Enforce user selected speed when watching normal video
            if (window.__lumenConfig.rate && Math.abs(video.playbackRate - window.__lumenConfig.rate) > 0.01) {
              if (!location.pathname.startsWith('/shorts/')) {
                video.playbackRate = window.__lumenConfig.rate;
              }
            }

            // SponsorBlock auto-skip
            if (window.__lumenConfig.sponsorBlock) {
              const vid = currentVideoId();
              if (vid) {
                if (!sbCache.has(vid)) loadSponsorSegments(vid);
                const segs = sbCache.get(vid) || [];
                const t = video.currentTime;
                for (const seg of segs) {
                  if (sbSkipped.has(seg.id)) continue;
                  if (t >= seg.start && t < seg.end - 0.5) {
                    sbSkipped.add(seg.id);
                    video.currentTime = seg.end;
                    postToast('Sponsor saltado (+' + Math.round(seg.end - t) + 's)');
                    break;
                  }
                }
              }
            }
          }, 600);

          // Helper for native Swift PiP button
          window.__lumenTogglePiP = function() {
            const video = document.querySelector('video.html5-main-video') || document.querySelector('video');
            if (!video) {
              postToast('Abre y reproduce un vídeo primero para activar PiP');
              return;
            }
            if (video.paused) {
              video.play().catch(function(){});
            }
            if (typeof video.webkitSetPresentationMode === 'function') {
              const next = video.webkitPresentationMode === 'picture-in-picture' ? 'inline' : 'picture-in-picture';
              video.webkitSetPresentationMode(next);
            } else if (typeof video.requestPictureInPicture === 'function') {
              if (document.pictureInPictureElement) document.exitPictureInPicture();
              else video.requestPictureInPicture();
            } else {
              postToast('Toca pantalla completa en el vídeo para activar PiP');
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
