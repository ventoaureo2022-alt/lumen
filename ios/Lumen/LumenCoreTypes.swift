import Foundation
import CoreGraphics
import os

// MARK: - Lumen Quality Model (Mapped 1:1 to Official YouTube IFrame API Tokens)

enum LumenQuality: String, CaseIterable, Identifiable, Codable {
    case p1080 = "1080p"
    case p720  = "720p"
    case p480  = "480p"
    case p360  = "360p"

    var id: String { rawValue }

    var ytToken: String {
        switch self {
        case .p1080: return "hd1080"
        case .p720:  return "hd720"
        case .p480:  return "large"
        case .p360:  return "medium"
        }
    }

    var targetHeight: Int {
        switch self {
        case .p1080: return 1080
        case .p720:  return 720
        case .p480:  return 480
        case .p360:  return 360
        }
    }

    var shortBadge: String { rawValue }

    var displayName: String {
        switch self {
        case .p1080: return "1080p Full HD"
        case .p720:  return "720p HD (Recomendado)"
        case .p480:  return "480p Estándar"
        case .p360:  return "360p Ahorro"
        }
    }

    static func fromYTToken(_ token: String) -> LumenQuality? {
        switch token.lowercased() {
        case "hd2160", "highres", "hd1440", "hd1080", "1080p":
            return .p1080
        case "hd720", "720p":
            return .p720
        case "large", "480p":
            return .p480
        case "medium", "small", "tiny", "360p":
            return .p360
        default:
            return nil
        }
    }

    static func fromVideoHeight(_ height: Int) -> LumenQuality? {
        if height >= 900 { return .p1080 }
        if height >= 600 { return .p720 }
        if height >= 420 { return .p480 }
        if height >= 200 { return .p360 }
        return nil
    }
}

/// Verified quality report coming from the embed. Never the requested token.
struct LumenQualityReport {
    var requestedToken: String
    var reportedToken: String
    var availableTokens: [String]
    var videoHeight: Int
    var streamKind: String
    var isHonoured: Bool
}

// MARK: - Unified Player State Machine

enum LumenPlayerMode: String, Equatable {
    case hidden
    case mini
    case expanded
    case fullscreen
    case pip
}

// MARK: - Official YouTube IFrame Player State Codes

enum LumenEmbedState: Int, Equatable {
    case unstarted = -1
    case ended     = 0
    case playing   = 1
    case paused    = 2
    case buffering = 3
    case cued      = 5
}

// MARK: - Embed Configuration, Content Blocker Rules & Direct Embed Bridge Script

enum LumenEmbedConfig {
    static let embedHost = "https://www.youtube-nocookie.com"
    static let embedReferer = "https://lumen-video.onrender.com/"
    static let watchdogBufferingThreshold: TimeInterval = 2.5

    static func sanitizeVideoId(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars.filter { allowed.contains($0) }.map(String.init).joined()
        return String(cleaned.prefix(16))
    }

    /// Official clean privacy-enhanced YouTube embed URL loaded directly via URLRequest with real HTTPS Referer.
    static func makeEmbedRequest(
        videoId: String,
        startSeconds: Double = 0,
        muted: Bool = false,
        useStandardHostFallback: Bool = false
    ) -> URLRequest? {
        let safeId = sanitizeVideoId(videoId)
        guard !safeId.isEmpty else { return nil }
        let host = useStandardHostFallback ? "https://www.youtube.com" : embedHost
        var urlStr = "\(host)/embed/\(safeId)?enablejsapi=1&playsinline=1&controls=0&rel=0&iv_load_policy=3&modestbranding=1&fs=0&autoplay=1&disablekb=1&cc_load_policy=0"
        if muted {
            urlStr += "&mute=1"
        }
        let startInt = max(0, Int(startSeconds.rounded(.down)))
        if startInt > 0 {
            urlStr += "&start=\(startInt)"
        }
        guard let url = URL(string: urlStr) else { return nil }
        var req = URLRequest(url: url)
        req.setValue(embedReferer, forHTTPHeaderField: "Referer")
        return req
    }

    /// WebKit-native WKContentRuleList JSON blocking 100% of YouTube ads & trackers
    /// inside the isolated LumenEmbedEngine without blocking playback or attestation.
    static let embedContentBlockerJSON: String = """
    [
      { "trigger": { "url-filter": ".*doubleclick\\\\.net.*" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": ".*googlesyndication\\\\.com.*" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": ".*googleadservices\\\\.com.*" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": ".*adservice\\\\.google\\\\..*" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": ".*google-analytics\\\\.com.*" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": ".*googletagmanager\\\\.com.*" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": ".*youtube(-nocookie)?\\\\.com/pagead/.*" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": ".*youtube(-nocookie)?\\\\.com/api/stats/ads.*" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": ".*youtube(-nocookie)?\\\\.com/get_midroll_.*" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": ".*youtube(-nocookie)?\\\\.com/pcs/activeview.*" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": ".*youtube(-nocookie)?\\\\.com/youtubei/v1/log_event.*" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": ".*play\\\\.google\\\\.com/log.*" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": ".*static\\\\.doubleclick\\\\.net.*" }, "action": { "type": "block" } }
    ]
    """

    /// Injected at documentStart directly into the isolated youtube-nocookie.com/embed/{videoId} document:
    /// - Enforces pointer-events: none & strips 100% of YouTube chrome, watermarks, pause overlays, endscreens, and ads
    /// - Preserves background/lock-screen audio playback
    /// - Connects bidirectional native bridge directly to #movie_player & <video> (zero double-iframe latency!)
    static func buildEmbedBridgeScript(
        initialQuality: LumenQuality = .p720,
        initialRate: Double = 1.0,
        initialMuted: Bool = false
    ) -> String {
        let qToken = initialQuality.ytToken
        let qHeight = initialQuality.targetHeight
        let rateStr = String(format: "%.2f", min(2.0, max(0.25, initialRate)))

        return """
        (function() {
          var host = (location.hostname || '').toLowerCase();
          if (host.indexOf('consent.') === 0) return;
          if (host === 'accounts.google.com' || host === 'accounts.youtube.com') return;
          if (window.__lumenEmbedBridgeInstalled) return;
          window.__lumenEmbedBridgeInstalled = true;

          let desiredQualityToken = '\(qToken)';
          let desiredQualityHeight = \(qHeight);
          let desiredRate = \(rateStr);
          let desiredMuted = \(initialMuted ? "true" : "false");
          let activeVideoId = '';
          let pendingVideoId = '';
          let playerBound = false;
          let boundVideo = null;
          let qualityNudgeTimer = null;
          let lastDiag = '';
          let lastPiPMode = '';

          function post(payload) {
            try {
              if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.lumenEmbedBridge) {
                window.webkit.messageHandlers.lumenEmbedBridge.postMessage(payload);
              }
            } catch (e) {}
          }

          function emitPiPState(mode, paused) {
            const normalized = mode || 'inline';
            if (normalized === lastPiPMode) return;
            lastPiPMode = normalized;
            post({ type: 'pipState', mode: normalized, paused: Boolean(paused) });
          }

          function persistQualityPref(height) {
            try {
              localStorage.setItem('yt-player-quality', JSON.stringify({
                data: JSON.stringify({ quality: height, previousQuality: height }),
                expiration: Date.now() + 30 * 24 * 3600 * 1000,
                creation: Date.now()
              }));
            } catch (e) {}
          }
          persistQualityPref(desiredQualityHeight);

          // 1. Protect playback on iPhone lock screen & background transitions
          try {
            Object.defineProperty(document, 'hidden', { configurable: true, get: () => false });
            Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => 'visible' });
            document.addEventListener('visibilitychange', function(e) { e.stopImmediatePropagation(); }, true);
            window.addEventListener('pagehide', function(e) { e.stopImmediatePropagation(); }, true);
            window.addEventListener('blur', function(e) { e.stopImmediatePropagation(); }, true);
          } catch (e) {}

          // 2. Strip ad payloads from InnerTube player responses & report non-OK playability diagnostics
          try {
            const origFetch = window.fetch;
            if (typeof origFetch === 'function') {
              window.fetch = async function(input, init) {
                const url = typeof input === 'string' ? input : (input && input.url ? input.url : '');
                const resp = await origFetch.apply(this, arguments);
                if (!url.includes('/youtubei/v1/player')) return resp;
                try {
                  const json = await resp.clone().json();
                  if (json && json.playabilityStatus && json.playabilityStatus.status !== 'OK') {
                    post({
                      type: 'playabilityBlocked',
                      status: json.playabilityStatus.status || '',
                      reason: json.playabilityStatus.reason || ''
                    });
                    post({ type: 'debug', msg: 'playability=' + json.playabilityStatus.status + ' reason=' + (json.playabilityStatus.reason || '') });
                  }
                  let mutated = false;
                  for (const k of ['adPlacements', 'playerAds', 'adSlots', 'adBreakHeartbeatParams']) {
                    if (k in json) { delete json[k]; mutated = true; }
                  }
                  if (mutated) {
                    const headers = new Headers(resp.headers);
                    headers.delete('content-length');
                    return new Response(JSON.stringify(json), { status: resp.status, statusText: resp.statusText, headers });
                  }
                } catch (e) {}
                return resp;
              };
            }
          } catch (e) {}

          // 3. Pure OLED full-bleed <video> CSS — ZERO YouTube watermarks, menus, overlays, or pointer-events
          function injectCleanCSS() {
            if (document.getElementById('lumen-embed-clean-css')) return;
            const st = document.createElement('style');
            st.id = 'lumen-embed-clean-css';
            st.textContent = `
              html, body, #player, .html5-video-player, .html5-video-container {
                margin: 0 !important;
                padding: 0 !important;
                width: 100% !important;
                height: 100% !important;
                background: #000 !important;
                overflow: hidden !important;
                pointer-events: none !important;
                user-select: none !important;
                -webkit-user-select: none !important;
                -webkit-touch-callout: none !important;
              }
              video.html5-main-video, video {
                position: fixed !important;
                inset: 0 !important;
                top: 0 !important;
                left: 0 !important;
                width: 100% !important;
                height: 100% !important;
                max-width: 100% !important;
                max-height: 100% !important;
                object-fit: contain !important;
                background: #000 !important;
                pointer-events: none !important;
                opacity: 1 !important;
                visibility: visible !important;
              }
              html.lumen-aspect-fill video.html5-main-video,
              html.lumen-aspect-fill video {
                object-fit: cover !important;
              }
              .ytp-chrome-top,
              .ytp-chrome-bottom,
              .ytp-gradient-top,
              .ytp-gradient-bottom,
              .ytp-watermark,
              .ytp-youtube-button,
              .ytp-pause-overlay,
              .ytp-pause-overlay-container,
              .ytp-endscreen-content,
              .ytp-ce-element,
              .ytp-cards-teaser,
              .ytp-title,
              .ytp-title-channel,
              .ytp-share-button,
              .ytp-watch-later-button,
              .ytp-large-play-button,
              .ytp-cued-thumbnail-overlay,
              .ytp-suggested-action,
              .ytp-ad-overlay-container,
              .ytp-ad-module,
              .ytp-ad-player-overlay,
              .ytp-paid-content-overlay,
              .ytp-impression-link,
              .ytp-spinner,
              .ytp-bezel-text-wrapper,
              .ytp-bezel,
              .ytp-contextmenu,
              .ytm-mobile-topbar-renderer,
              ytm-mobile-topbar-renderer,
              ytm-watch-below-the-player,
              .watch-below-the-player,
              .ytp-title-link,
              .ytp-title-text,
              .ytp-title-channel-logo,
              .ytp-title-channel-name,
              .ytp-chrome-top-buttons,
              .ytp-sb,
              .ytp-sb-subscribe,
              .ytp-sb-unsubscribe,
              .ytp-settings-menu,
              .ytp-panel,
              .ytp-popup,
              .ytp-tooltip,
              .ytp-tooltip-bg,
              .ytp-cards-button,
              .ytp-sharing-button,
              .ytp-embed-watermark,
              .ytp-autonav-endscreen,
              .ytp-endscreen,
              .ytp-overlay,
              .ytp-player-content {
                display: none !important;
                opacity: 0 !important;
                visibility: hidden !important;
                pointer-events: none !important;
              }
              /* Sweep: every remaining YouTube player overlay div (titles, avatars, subscribe,
                 gradients, buttons) is hidden so only the <video> can ever paint. */
              #movie_player div[class^="ytp-"],
              #movie_player div[class*=" ytp-"] {
                display: none !important;
                opacity: 0 !important;
                visibility: hidden !important;
                pointer-events: none !important;
              }
            `;
            (document.head || document.documentElement).appendChild(st);
          }

          if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', injectCleanCSS, { once: true });
          } else {
            injectCleanCSS();
          }

          function getPlayer() {
            return document.getElementById('movie_player') || document.querySelector('.html5-video-player');
          }

          function getMainVideo() {
            return document.querySelector('video.html5-main-video') || document.querySelector('video');
          }

          function normalizeQualityToken(q) {
            const t = (q || '').toString().toLowerCase();
            if (!t || t === 'unknown' || t === 'auto' || t === 'default') return '';
            return t;
          }

          function qualityTokenFromHeight(h) {
            const height = Number(h) || 0;
            if (height >= 2000) return 'hd2160';
            if (height >= 1400) return 'hd1440';
            if (height >= 1000) return 'hd1080';
            if (height >= 700) return 'hd720';
            if (height >= 440) return 'large';
            if (height >= 320) return 'medium';
            if (height >= 200) return 'small';
            if (height > 0) return 'tiny';
            return '';
          }

          function detectStreamKind(v) {
            try {
              const src = (v && v.currentSrc) ? String(v.currentSrc) : '';
              if (!src) return 'unknown';
              if (src.indexOf('.m3u8') >= 0) return 'hls';
              if (src.indexOf('blob:') === 0) return 'mse';
              if (src.indexOf('videoplayback') >= 0) return 'progressive';
              return 'other';
            } catch (e) { return 'unknown'; }
          }

          // Real observed quality only: NEVER falls back to the requested token.
          function readObservedQuality() {
            const mp = getPlayer();
            const v = getMainVideo();
            const height = v ? (Number(v.videoHeight) || 0) : 0;
            let token = '';
            try {
              if (mp && typeof mp.getPlaybackQuality === 'function') {
                token = normalizeQualityToken(mp.getPlaybackQuality());
              }
            } catch (e) { token = ''; }
            if (!token && height > 0) token = qualityTokenFromHeight(height);
            return {
              token: token,
              height: height,
              streamKind: detectStreamKind(v),
              requested: desiredQualityToken,
              honoured: Boolean(token && token === desiredQualityToken)
            };
          }

          function emitQualitySnapshot() {
            if (window.__lumenStopped) return;
            const mp = getPlayer();
            if (!mp) return;
            try {
              const obs = readObservedQuality();
              const avail = typeof mp.getAvailableQualityLevels === 'function' ? (mp.getAvailableQualityLevels() || []) : [];
              post({
                type: 'qualityChange',
                quality: obs.token,
                requestedQuality: obs.requested,
                availableQualities: avail,
                videoHeight: obs.height,
                streamKind: obs.streamKind,
                honoured: obs.honoured
              });
            } catch (e) {}
          }

          function applyQualityInternal(token, height, allowNudge) {
            desiredQualityToken = normalizeQualityToken(token) || 'hd720';
            desiredQualityHeight = Number(height) || 720;
            persistQualityPref(desiredQualityHeight);

            const mp = getPlayer();
            if (mp) {
              try {
                if (typeof mp.setPlaybackQualityRange === 'function') {
                  mp.setPlaybackQualityRange(desiredQualityToken, desiredQualityToken);
                }
                if (typeof mp.setPlaybackQuality === 'function') {
                  mp.setPlaybackQuality(desiredQualityToken);
                }
              } catch (e) {}
            }

            if (qualityNudgeTimer) {
              clearTimeout(qualityNudgeTimer);
              qualityNudgeTimer = null;
            }

            // Only re-read the REAL quality later. Never seek here: the old seek nudge broke HLS continuity.
            if (allowNudge) {
              qualityNudgeTimer = setTimeout(function() {
                qualityNudgeTimer = null;
                emitQualitySnapshot();
              }, 900);
            }
          }

          window.__lumenQualityProbe = function() {
            const obs = readObservedQuality();
            return { token: obs.token, height: obs.height, streamKind: obs.streamKind,
                     requested: obs.requested, honoured: obs.honoured };
          };

          function bindVideoEvents(v) {
            if (!v || v === boundVideo) return;
            boundVideo = v;
            try {
              v.setAttribute('playsinline', '');
              v.setAttribute('webkit-playsinline', '');
              v.playsInline = true;
              v.controls = false;
              if (desiredMuted) v.muted = true;
            } catch (e) {}

            v.addEventListener('webkitpresentationmodechanged', function() {
              try {
                // Grace window: while WebKit moves the decoded frames between the inline layer and the
                // floating window the element legitimately stops painting inline. Every recovery
                // heuristic (black frame, watchdog) must stand down for a moment or it fights the
                // transition itself and produces the pause-resume the user sees.
                window.__lumenPipGraceUntil = performance.now() + 3000;
                const mode = v.webkitPresentationMode || 'inline';
                emitPiPState(mode, v.paused);
              } catch (e) {}
            });
            v.addEventListener('enterpictureinpicture', function() {
              emitPiPState('picture-in-picture', v.paused);
            });
            v.addEventListener('leavepictureinpicture', function() {
              emitPiPState('inline', v.paused);
            });
            v.addEventListener('resize', function() {
              if (v.videoHeight > 0) {
                post({ type: 'videoDimensions', width: v.videoWidth || 0, height: v.videoHeight || 0 });
              }
            });

            // Frame pump: instrument real frame delivery so native can spot a black/starved layer.
            if (typeof v.requestVideoFrameCallback === 'function' && !v.__lumenFrameProbe) {
              v.__lumenFrameProbe = true;
              var onFrame = function() {
                v.__lumenFrames = (v.__lumenFrames || 0) + 1;
                v.__lumenLastFrameAt = performance.now();
                v.requestVideoFrameCallback(onFrame);
              };
              v.requestVideoFrameCallback(onFrame);
            }
          }

          function emitTelemetry() {
            if (window.__lumenStopped) return;
            const mp = getPlayer();
            const v = getMainVideo();
            if (v) bindVideoEvents(v);
            if (!mp || typeof mp.getCurrentTime !== 'function') return;

            try {
              // Fast-skip any unblocked ad state
              if (mp.classList && mp.classList.contains('ad-showing') && v) {
                if (isFinite(v.duration) && v.duration > 0) v.currentTime = v.duration;
                const skip = document.querySelector('.ytp-ad-skip-button, .ytp-ad-skip-button-modern, .ytp-skip-ad-button');
                if (skip) skip.click();
              }

              const t = mp.getCurrentTime();
              const d = typeof mp.getDuration === 'function' ? mp.getDuration() : (v && isFinite(v.duration) ? v.duration : 0);
              const frac = typeof mp.getVideoLoadedFraction === 'function' ? mp.getVideoLoadedFraction() : 0;
              const st = typeof mp.getPlayerState === 'function' ? mp.getPlayerState() : -1;
              const obs = readObservedQuality();
              const avail = typeof mp.getAvailableQualityLevels === 'function' ? (mp.getAvailableQualityLevels() || []) : [];
              const data = typeof mp.getVideoData === 'function' ? (mp.getVideoData() || {}) : {};
              if (pendingVideoId) {
                if (data.video_id === pendingVideoId) {
                  activeVideoId = data.video_id;
                  pendingVideoId = '';
                } else if (data.video_id && data.video_id !== pendingVideoId) {
                  // Do not revert activeVideoId to the outgoing video while loadVideoById transitions.
                  return;
                }
              } else if (data.video_id) {
                activeVideoId = data.video_id;
              }

              // Black-frame instrument: frames stopped arriving although the element claims to play.
              // While the video is in Picture-in-Picture it legitimately stops painting inline, so
              // that state must never be reported as a black frame.
              const pipNow = (v && v.webkitPresentationMode === 'picture-in-picture');
              const pipGrace = Boolean(window.__lumenPipGraceUntil && performance.now() < window.__lumenPipGraceUntil);
              // Debounce: once reported, stay latched while the same frozen frame persists; only a
              // new frame (timestamp changed) or a legitimately idle video re-arms the report.
              if (v && !pipNow && !pipGrace && !v.paused && v.readyState >= 2 && v.__lumenLastFrameAt &&
                  performance.now() - v.__lumenLastFrameAt > 1500) {
                if (!window.__lumenBlack) {
                  window.__lumenBlack = true;
                  window.__lumenBlackAt = v.__lumenLastFrameAt;
                  post({ type: 'blackFrame', msg: 'rs=' + v.readyState + ' vh=' + (v.videoHeight || 0) +
                    ' t=' + v.currentTime.toFixed(2) + ' pm=' + (v.webkitPresentationMode || 'inline') });
                }
              } else if (window.__lumenBlack && (!v || v.__lumenLastFrameAt !== window.__lumenBlackAt || v.paused)) {
                window.__lumenBlack = false;
              }

              post({
                type: 'timeUpdate',
                currentTime: isFinite(t) ? t : 0,
                duration: isFinite(d) ? d : 0,
                bufferedFraction: isFinite(frac) ? frac : 0,
                state: st,
                quality: obs.token || 'auto',
                availableQualities: avail,
                title: data.title || '',
                author: data.author || '',
                videoId: data.video_id || activeVideoId
              });

              const errEl = document.querySelector('.ytp-error-content-wrap-reason, .ytp-error-content-wrap-subreason');
              const diag = 'st=' + st + ' rs=' + (v ? v.readyState : -1) + ' ns=' + (v ? v.networkState : -1) + ' err=' + (errEl ? (errEl.textContent || '').trim().slice(0, 70) : '');
              if (diag !== lastDiag) {
                lastDiag = diag;
                post({ type: 'debug', msg: diag });
              }
            } catch (e) {}
          }

          function tryBindPlayer() {
            if (playerBound) return;
            const mp = getPlayer();
            if (!mp || typeof mp.playVideo !== 'function') return;
            playerBound = true;

            try {
              installGestureShield();
              if (typeof mp.addEventListener === 'function') {
                mp.addEventListener('onStateChange', function(st) {
                  if (window.__lumenStopped) return;
                  if (st === 1) {
                    applyQualityInternal(desiredQualityToken, desiredQualityHeight, false);
                    emitQualitySnapshot();
                  }
                  const stData = typeof mp.getVideoData === 'function' ? (mp.getVideoData() || {}) : {};
                  const reportedVid = (stData && stData.video_id) ? stData.video_id : activeVideoId;
                  if (pendingVideoId && reportedVid === pendingVideoId) {
                    activeVideoId = reportedVid;
                    pendingVideoId = '';
                  }
                  post({ type: 'stateChange', state: st, videoId: reportedVid });
                  emitTelemetry();
                });
                mp.addEventListener('onPlaybackQualityChange', function() {
                  emitQualitySnapshot();
                });
                mp.addEventListener('onError', function(code) {
                  post({ type: 'error', code: code || -1, videoId: activeVideoId });
                });
              }

              window.__lumenStopped = false;
              if (desiredMuted && typeof mp.mute === 'function') mp.mute();
              if (typeof mp.setPlaybackRate === 'function') mp.setPlaybackRate(desiredRate);
              applyQualityInternal(desiredQualityToken, desiredQualityHeight, false);
              mp.playVideo();

              const data = typeof mp.getVideoData === 'function' ? (mp.getVideoData() || {}) : {};
              if (data.video_id && !pendingVideoId) activeVideoId = data.video_id;
              post({ type: 'ready', videoId: activeVideoId });
              emitTelemetry();
            } catch (e) {}
          }

          setInterval(function() {
            if (window.__lumenStopped) return;
            if (!playerBound) tryBindPlayer();
            emitTelemetry();
          }, 250);

          // Retry the gesture shield on its own cadence: <body> may not exist when the bridge is injected.
          // It clears itself as soon as the shield exists so the page keeps no permanent timer alive.
          var shieldRetryTimer = setInterval(function() {
            installGestureShield();
            if (document.getElementById('lumen-gesture-shield') && shieldRetryTimer) {
              clearInterval(shieldRetryTimer);
              shieldRetryTimer = null;
            }
          }, 500);

          // --- Deterministic Native -> Direct Embed Player Commands ---
          window.__lumenLoadVideo = function(vid, startSec, qToken, qHeight, rate) {
            window.__lumenStopped = false;
            window.__lumenBlack = false;
            window.__lumenBlackAt = 0;
            pendingVideoId = vid;
            activeVideoId = vid;
            desiredQualityToken = qToken || 'hd720';
            desiredQualityHeight = qHeight || 720;
            desiredRate = rate || 1.0;
            persistQualityPref(desiredQualityHeight);
            const mp = getPlayer();
            if (!mp) return;
            try {
              if (typeof mp.loadVideoById === 'function') {
                mp.loadVideoById({
                  videoId: vid,
                  startSeconds: Math.max(0, Number(startSec) || 0),
                  suggestedQuality: desiredQualityToken
                });
              }
              if (typeof mp.setPlaybackRate === 'function') mp.setPlaybackRate(desiredRate);
              applyQualityInternal(desiredQualityToken, desiredQualityHeight, false);
            } catch (e) {}
          };

          window.__lumenPlay = function() {
            const mp = getPlayer();
            const v = getMainVideo();
            try {
              if (mp && typeof mp.playVideo === 'function') mp.playVideo();
              else if (v) v.play().catch(function() {});
            } catch (e) {}
          };

          window.__lumenPause = function() {
            const mp = getPlayer();
            try {
              if (mp && typeof mp.pauseVideo === 'function') mp.pauseVideo();
              document.querySelectorAll('video, audio').forEach(function(m) {
                try { m.pause(); } catch (e) {}
              });
            } catch (e) {}
          };

          window.__lumenSeekTo = function(sec, allowAhead) {
            const mp = getPlayer();
            if (mp && typeof mp.seekTo === 'function') {
              try { mp.seekTo(Math.max(0, Number(sec) || 0), allowAhead !== false); } catch (e) {}
            }
          };

          // Non-destructive recovery: never rewinds a video that is already advancing.
          // Returns 'unreachable' | 'already-playing' | 'resumed' | 'reloaded-seek' | 'buffering' | 'error'.
          window.__lumenRecoverBuffering = function(fallbackSec) {
            var mp = getPlayer(); var v = getMainVideo();
            if (!mp && !v) return 'unreachable';
            try {
              var cur = (mp && typeof mp.getCurrentTime === 'function')
                ? Number(mp.getCurrentTime()) : (v ? Number(v.currentTime) : 0);
              var st = (mp && typeof mp.getPlayerState === 'function') ? mp.getPlayerState() : -1;
              var paused = (v && v.paused) || st === 2;
              var buffering = st === 3;
              var fresh = !isFinite(cur) || cur < 1.0;
              var target = fresh ? Math.max(0, Number(fallbackSec) || 0) : cur;
              if (fresh && mp && typeof mp.seekTo === 'function') mp.seekTo(target, true);
              if (paused) {
                if (mp && typeof mp.playVideo === 'function') mp.playVideo();
                else if (v) v.play().catch(function() {});
              }
              if (buffering) return 'buffering';
              return paused ? (fresh ? 'reloaded-seek' : 'resumed') : 'already-playing';
            } catch (e) { return 'error'; }
          };

          // Force the decoder to re-engage at the current position. Used ONLY when a stall is already
          // detected (watchdog / black-frame), so it always seeks + plays: a frozen "playing" state
          // (state=1 but time not advancing) is nudged instead of falsely reported as fine.
          window.__lumenNudgePlayback = function(sec) {
            var mp = getPlayer(); var v = getMainVideo();
            if (!mp && !v) return 'unreachable';
            try {
              var target = Math.max(0, Number(sec) || 0);
              if (mp && typeof mp.seekTo === 'function') mp.seekTo(target, true);
              else if (v) { try { v.currentTime = target; } catch (e) {} }
              if (mp && typeof mp.playVideo === 'function') mp.playVideo();
              else if (v) v.play().catch(function() {});
              return 'nudged';
            } catch (e) { return 'error'; }
          };

          window.__lumenSetQuality = function(qToken, qHeight) {
            applyQualityInternal(qToken, qHeight, true);
            emitQualitySnapshot();
          };

          window.__lumenSetPlaybackRate = function(rate) {
            desiredRate = Math.min(2.0, Math.max(0.25, Number(rate) || 1.0));
            const mp = getPlayer();
            if (mp && typeof mp.setPlaybackRate === 'function') {
              try { mp.setPlaybackRate(desiredRate); } catch (e) {}
            }
          };

          window.__lumenSetAspectFill = function(fill) {
            document.documentElement.classList.toggle('lumen-aspect-fill', Boolean(fill));
          };

          function pipTargetVideo() {
            const v = getMainVideo();
            if (!v) return null;
            try {
              v.setAttribute('playsinline', '');
              v.playsInline = true;
              v.removeAttribute('disablepictureinpicture');
              v.disablePictureInPicture = false;
            } catch (e) {}
            return v;
          }
          function pipSupported(v) {
            try { return !!(v && typeof v.webkitSupportsPresentationMode === 'function' &&
                            v.webkitSupportsPresentationMode('picture-in-picture')); } catch (e) { return false; }
          }
          function pipMode(v) {
            try { return v ? (v.webkitPresentationMode || 'inline') : 'none'; } catch (e) { return 'none'; }
          }
          function performPiP() {
            const v = pipTargetVideo();
            if (!v) { post({ type: 'pipFailed', reason: 'no-video' }); return; }
            const nowMs = Date.now();
            // Guard against a second request while one is in flight: WebKit throws/asserts on a
            // duplicate presentation-mode change and that surfaces as an app crash, not a JS error.
            if (window.__lumenPiPRequestAt && (nowMs - window.__lumenPiPRequestAt) < 1500) {
              post({ type: 'pipFailed', reason: 'already-requested' });
              return;
            }
            if (pipMode(v) === 'picture-in-picture') {
              emitPiPState('picture-in-picture', v.paused);
              return;
            }
            if (!pipSupported(v)) { post({ type: 'pipFailed', reason: 'unsupported' }); return; }
            if (v.paused || v.readyState < 2 || !v.videoWidth) {
              post({ type: 'pipFailed', reason: 'not-playing' });
              return;
            }
            if (document.pictureInPictureElement) {
              emitPiPState('picture-in-picture', v.paused);
              return;
            }
            window.__lumenPiPRequestAt = nowMs;
            try {
              window.__lumenHoldPiP = true;
              v.webkitSetPresentationMode('picture-in-picture');
              const after = pipMode(v);
              // A refusal normally arrives as no change at all (WebKit does not always throw), and a
              // stuck hold flag would block the page from restoring its own inline presentation.
              if (after !== 'picture-in-picture') {
                setTimeout(function() {
                  if (pipMode(v) !== 'picture-in-picture') { window.__lumenHoldPiP = false; }
                }, 1500);
              }
              emitPiPState(after, v.paused);
            }
            catch (e) {
              window.__lumenHoldPiP = false;
              post({ type: 'pipFailed', reason: 'exception:' + (e && e.name ? e.name : 'unknown') });
            }
          }
          window.__lumenHoldPiP = false;
          // ANTI-HIJACK: YouTube's web player reacts to `webkitpresentationmodechanged` and forces the
          // video back inline, which makes PiP flash and disappear. Report the change ourselves from a
          // window-capture listener (registered FIRST), then freeze the event so no page handler sees it,
          // and ignore page-initiated switches back to 'inline' while Lumen owns PiP.
          try {
            const reportPresentation = function(ev) {
              try {
                const target = ev && ev.target ? ev.target : null;
                const mode = target ? (target.webkitPresentationMode || 'inline') : 'inline';
                window.__lumenLastPresentationMode = mode;
                window.__lumenPipGraceUntil = performance.now() + 3000;
                if (mode === 'inline') { window.__lumenHoldPiP = false; }
                emitPiPState(mode, target ? target.paused : false);
              } catch (e) {}
            };
            window.addEventListener('webkitpresentationmodechanged', reportPresentation, true);
            window.addEventListener('webkitpresentationmodechanged', function(ev) {
              // Freeze ONLY the entry transition: YouTube's player reacts to it by forcing the video
              // back inline, which made PiP flash and vanish. The exit-to-inline transition must reach
              // the page, otherwise the player keeps its own state and the video looks paused until
              // native forces play() again a second later.
              try {
                if (window.__lumenLastPresentationMode === 'picture-in-picture') {
                  ev.stopImmediatePropagation();
                }
              } catch (e) {}
            }, true);
            const videoProto = window.HTMLVideoElement && HTMLVideoElement.prototype;
            const nativeSetMode = videoProto ? videoProto.webkitSetPresentationMode : null;
            if (videoProto && typeof nativeSetMode === 'function') {
              videoProto.webkitSetPresentationMode = function(mode) {
                if (mode === 'inline' && window.__lumenHoldPiP) return;
                return nativeSetMode.apply(this, arguments);
              };
            }
          } catch (e) {}
          // evaluateJavaScript carries no user activation: the real PiP triggers are the in-page
          // swipe-down gesture (gesture shield) and iOS automatic PiP on background.
          window.__lumenEnterPiP = function() { performPiP(); };
          // Called natively the instant the app leaves the foreground. WebKit only honours it when iOS
          // automatic PiP takes the video over; the verdict is logged in Diagnostics, never toasted.
          window.__lumenTryBackgroundPiP = function() {
            const current = getMainVideo();
            if (pipMode(current) === 'picture-in-picture') return 'already';
            performPiP();
            return 'requested';
          };
          window.__lumenPiPDiagnostics = function() {
            const v = getMainVideo();
            return JSON.stringify({
              hasVideo: !!v, supported: pipSupported(v), mode: pipMode(v),
              hasBeenActive: navigator.userActivation ? !!navigator.userActivation.hasBeenActive : false
            });
          };

          // In-page gesture shield: a transparent layer that turns raw touches into native gestures.
          // It no longer enters PiP (that is the system's job when the app is left): down = mini,
          // up = fullscreen, tap = controls, double tap = +/-10 s, hold = 2x while held.
          function installGestureShield() {
            try {
              if (document.getElementById('lumen-gesture-shield')) return;
              const el = document.createElement('div');
              el.id = 'lumen-gesture-shield';
              el.style.cssText = 'position:fixed !important;left:0 !important;top:0 !important;width:100% !important;height:100% !important;'
                + 'background:transparent !important;border:0 !important;outline:0 !important;'
                + 'z-index:2147483600 !important;pointer-events:auto !important;'
                + 'touch-action:none !important;-webkit-tap-highlight-color:transparent !important;'
                + '-webkit-user-select:none !important;user-select:none !important;';
              let active = false, startX = 0, startY = 0, startAt = 0, moved = false;
              let panActive = false, panOrient = 0, lastTapAt = 0, lastTapX = 0;
              let pendingTapTimer = null;
              let holdSpeedTimer = null, holdSpeedActive = false;
              // Long press = 2x while the finger stays down (Premium gesture map). Releasing always
              // restores the chosen rate, so the boost can never be left on by accident.
              function clearHoldSpeed() {
                if (holdSpeedTimer) { clearTimeout(holdSpeedTimer); holdSpeedTimer = null; }
                if (holdSpeedActive) {
                  holdSpeedActive = false;
                  post({ type: 'gesture', action: 'speedBoost', value: 1.0 });
                }
              }
              const W = function() { return Math.max(1, window.innerWidth || 375); };

              el.addEventListener('touchstart', function(e) {
                clearHoldSpeed();
                if (e.touches.length !== 1) { active = false; return; }
                active = true; moved = false; panActive = false; panOrient = 0;
                startX = e.touches[0].clientX; startY = e.touches[0].clientY; startAt = Date.now();
                holdSpeedTimer = setTimeout(function() {
                  holdSpeedTimer = null;
                  if (!active || panActive || moved) return;
                  holdSpeedActive = true;
                  post({ type: 'gesture', action: 'speedBoost', value: 2.0 });
                }, 600);
              }, { passive: true });

              el.addEventListener('touchmove', function(e) {
                if (!active || e.touches.length !== 1) return;
                const dx = e.touches[0].clientX - startX;
                const dy = e.touches[0].clientY - startY;
                if (!panActive && (Math.abs(dx) > 14 || Math.abs(dy) > 14)) {
                  panActive = true;
                  panOrient = (Math.abs(dx) > Math.abs(dy)) ? 1 : -1;
                  clearHoldSpeed();
                }
                if (panActive) {
                  moved = true;
                }
              }, { passive: true });

              el.addEventListener('touchcancel', function() {
                active = false; moved = false; panActive = false;
                clearHoldSpeed();
              }, { passive: true });

              el.addEventListener('touchend', function(e) {
                if (!active) return;
                active = false;
                const t = (e.changedTouches && e.changedTouches[0]) || null;
                const dy = t ? (t.clientY - startY) : 0;
                const dt = Date.now() - startAt;
                const wasHeld = holdSpeedActive;
                clearHoldSpeed();
                if (wasHeld) {
                  // The long press already did its job (2x while held); never also count it as a tap.
                  return;
                }
                if (!panActive && !moved) {
                  const now = Date.now();
                  if (now - lastTapAt < 300 && pendingTapTimer) {
                    clearTimeout(pendingTapTimer);
                    pendingTapTimer = null;
                    lastTapAt = 0;
                    post({ type: 'gesture', action: (lastTapX < W() * 0.5) ? 'doubleTapLeft' : 'doubleTapRight', value: 0 });
                    return;
                  }
                  lastTapAt = now;
                  lastTapX = t ? t.clientX : 0;
                  // Debounce the single tap so a double tap never toggles the HUD twice.
                  pendingTapTimer = setTimeout(function() {
                    pendingTapTimer = null;
                    post({ type: 'gesture', action: 'tap', value: 0 });
                  }, 230);
                  return;
                }
                if (panOrient === -1 && dt < 800) {
                  if (dy > 70) {
                    // Swipe down = PiP. Notify native before performPiP() so gesture ordering precedes
                    // any synchronous pipState/pipFailed message, while keeping user activation intact.
                    post({ type: 'gesture', action: 'swipeDown', value: 0 });
                    performPiP();
                    return;
                  }
                  if (dy < -70) {
                    post({ type: 'gesture', action: 'swipeUp', value: 0 });
                    return;
                  }
                }
              }, { passive: false });

              (document.body || document.documentElement).appendChild(el);
            } catch (e) {}
          }

          window.__lumenExitPiP = function() {
            const v = getMainVideo();
            if (!v) return;
            window.__lumenHoldPiP = false;
            try {
              if (typeof v.webkitSetPresentationMode === 'function' && v.webkitPresentationMode === 'picture-in-picture') {
                v.webkitSetPresentationMode('inline');
              } else if (document.pictureInPictureElement && typeof document.exitPictureInPicture === 'function') {
                document.exitPictureInPicture().catch(function() {});
              }
            } catch (e) {}
          };
        })();
        """
    }
}

// MARK: - In-Memory Diagnostic Ring Buffer (copyable from Settings)

/// Tiny in-memory diagnostic ring buffer, copyable from Settings.
enum LumenDiag {
    private static let logger = Logger(subsystem: "com.lumen.video", category: "playback")
    private static let lock = NSLock()
    private static var buffer: [String] = []
    private static let capacity = 200
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static func log(_ message: String) {
        let line = "\(formatter.string(from: Date())) \(message)"
        logger.debug("\(line, privacy: .public)")
        lock.lock()
        buffer.append(line)
        if buffer.count > capacity { buffer.removeFirst(buffer.count - capacity) }
        lock.unlock()
    }

    static func snapshot() -> String {
        lock.lock()
        let copy = buffer.suffix(120)
        lock.unlock()
        return copy.joined(separator: "\n")
    }

    static func clear() {
        lock.lock(); buffer.removeAll(); lock.unlock()
    }
}

// MARK: - Pure Watchdog Logic (2.5s Buffering / Stall Recovery)

struct LumenWatchdogEvaluator {
    let stallThresholdSeconds: TimeInterval

    init(stallThresholdSeconds: TimeInterval = LumenEmbedConfig.watchdogBufferingThreshold) {
        self.stallThresholdSeconds = stallThresholdSeconds
    }

    func shouldTriggerRecovery(
        shouldBePlaying: Bool,
        embedState: LumenEmbedState,
        lastProgressAt: Date,
        bufferingSince: Date?,
        isInBackground: Bool = false,
        foregroundGraceUntil: Date = .distantPast,
        isPlayerReady: Bool = true,
        now: Date = Date()
    ) -> Bool {
        guard shouldBePlaying, !isInBackground, isPlayerReady, now >= foregroundGraceUntil else { return false }
        if embedState == .paused || embedState == .ended { return false }
        if embedState == .buffering, let since = bufferingSince {
            return now.timeIntervalSince(since) >= stallThresholdSeconds
        }
        if embedState == .playing || embedState == .unstarted || embedState == .cued {
            return now.timeIntervalSince(lastProgressAt) >= stallThresholdSeconds + 0.5
        }
        return false
    }
}

// MARK: - Safe Area & Touch Target Geometry Validator (iPhone 18 Pro Max Standard + Display Zoom)

struct LumenDeviceGeometryCheck {
    let deviceName: String
    let screenWidth: CGFloat
    let screenHeight: CGFloat
    let safeTop: CGFloat
    let safeBottom: CGFloat
    let landscapeSideSafe: CGFloat

    static let iPhone18ProMaxStandard = LumenDeviceGeometryCheck(
        deviceName: "iPhone 18 Pro Max Standard (440x956)",
        screenWidth: 440,
        screenHeight: 956,
        safeTop: 62,
        safeBottom: 34,
        landscapeSideSafe: 62
    )

    static let iPhone18ProMaxDisplayZoom = LumenDeviceGeometryCheck(
        deviceName: "iPhone 18 Pro Max Display Zoom (375x812)",
        screenWidth: 375,
        screenHeight: 812,
        safeTop: 54,
        safeBottom: 34,
        landscapeSideSafe: 54
    )

    func validateExpandedLayout() -> (passed: Bool, playerTopY: CGFloat, qualityPillY: CGFloat, qualityPillRightInset: CGFloat) {
        let safeH = screenHeight - safeTop - safeBottom
        let playerTopY = safeTop
        let inlineH = min((screenWidth * 9.0 / 16.0).rounded(), (safeH * 0.42).rounded())
        let qualityPillY = playerTopY + inlineH - 42.0
        let qualityPillRightInset: CGFloat = 54.0

        let noTopOverlap = playerTopY >= safeTop && playerTopY >= 54.0
        let qualityAwayFromControlCenter = qualityPillY > safeTop + 120.0 && qualityPillRightInset >= 24.0
        return (noTopOverlap && qualityAwayFromControlCenter, playerTopY, qualityPillY, qualityPillRightInset)
    }
}

// MARK: - Non-Blocking SponsorBlock Client (2s Timeout)

struct LumenSponsorSegment: Equatable {
    let start: Double
    let end: Double
    let category: String
}

enum LumenSponsorBlockClient {
    static func fetchSegments(videoId: String) async -> [LumenSponsorSegment] {
        guard let url = URL(string: "https://sponsor.ajay.app/api/skipSegments?videoID=\(videoId)&categories=%5B%22sponsor%22,%22selfpromo%22,%22interaction%22%5D") else {
            return []
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2.0
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let arr = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                return []
            }
            return arr.compactMap { item in
                guard let seg = item["segment"] as? [Double], seg.count == 2 else { return nil }
                return LumenSponsorSegment(
                    start: seg[0],
                    end: seg[1],
                    category: (item["category"] as? String) ?? "sponsor"
                )
            }
        } catch {
            return []
        }
    }
}

// MARK: - Best-Effort YouTube Chapters (Creator Timeline Segments)

struct LumenChapter: Equatable {
    let start: Double
    let title: String
}

enum LumenChapterClient {
    /// Fetches the creator-defined chapter markers by reading the watch page's
    /// `ytInitialData`. No API key and no login are needed; when YouTube refuses
    /// (consent wall, rate limit) this returns an empty list and the UI simply shows no chapters.
    static func fetchChapters(videoId: String) async -> [LumenChapter] {
        guard let url = URL(string: "https://www.youtube.com/watch?v=\(videoId)") else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5.0
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        req.setValue("CONSENT=YES+cb; SOCS=CAI", forHTTPHeaderField: "Cookie")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let html = String(data: data, encoding: .utf8) else { return [] }
            return parseChapters(from: html)
        } catch {
            return []
        }
    }

    private static func parseChapters(from html: String) -> [LumenChapter] {
        guard let json = extractInitialData(from: html) else { return [] }
        return chapters(from: json)
    }

    /// Finds the `ytInitialData` assignment. Earlier occurrences of the marker (inside strings,
    /// comments or other scripts) are skipped: only `marker ["']? \s* = \s* {` that parses is used.
    private static func extractInitialData(from html: String) -> [String: Any]? {
        var searchFrom = html.startIndex
        while searchFrom < html.endIndex,
              let marker = html.range(of: "ytInitialData", range: searchFrom..<html.endIndex) {
            searchFrom = marker.upperBound
            var idx = marker.upperBound
            while idx < html.endIndex, html[idx] == "\"" || html[idx] == "'" || html[idx] == "]" || html[idx] == " " {
                idx = html.index(after: idx)
            }
            guard idx < html.endIndex, html[idx] == "=" else { continue }
            idx = html.index(after: idx)
            while idx < html.endIndex, html[idx] == " " || html[idx] == "\n" || html[idx] == "\t" || html[idx] == "\r" {
                idx = html.index(after: idx)
            }
            guard idx < html.endIndex, html[idx] == "{" else { continue }
            guard let data = extractBalancedJSON(html, from: idx),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  !obj.isEmpty else { continue }
            return obj
        }
        return nil
    }

    private static func collectChapterRenderers(in json: Any, into out: inout [[String: Any]]) {
        if let dict = json as? [String: Any] {
            if let renderer = dict["chapterRenderer"] as? [String: Any] { out.append(renderer) }
            for (_, value) in dict { collectChapterRenderers(in: value, into: &out) }
        } else if let arr = json as? [Any] {
            for value in arr { collectChapterRenderers(in: value, into: &out) }
        }
    }

    private static func extractBalancedJSON(_ s: String, from start: String.Index) -> Data? {
        var depth = 0
        var inString = false
        var escaped = false
        var idx = start
        while idx < s.endIndex {
            let ch = s[idx]
            if inString {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inString = false }
            } else {
                switch ch {
                case "\"": inString = true
                case "{", "[": depth += 1
                case "}", "]":
                    depth -= 1
                    if depth == 0 {
                        let end = s.index(after: idx)
                        return s[start..<end].data(using: .utf8)
                    }
                default: break
                }
            }
            idx = s.index(after: idx)
        }
        return nil
    }

    private static func chapters(from json: [String: Any]) -> [LumenChapter] {
        // Chapters live under ytInitialData.playerOverlays...markersMap[].value.chapters[].chapterRenderer.
        guard let overlays = json["playerOverlays"] else { return [] }
        var chapterArr: [[String: Any]] = []
        collectChapterRenderers(in: overlays, into: &chapterArr)

        var result: [LumenChapter] = []
        var seenStarts: Set<Int> = []
        for renderer in chapterArr {
            guard let titleObj = renderer["title"] as? [String: Any] else { continue }
            var title = titleObj["simpleText"] as? String ?? ""
            if title.isEmpty, let runs = titleObj["runs"] as? [[String: Any]], let firstRun = runs.first {
                title = firstRun["text"] as? String ?? ""
            }
            guard !title.isEmpty else { continue }
            let startMs: Double
            if let ms = renderer["timeRangeStartMillis"] as? NSNumber {
                startMs = ms.doubleValue
            } else if let msStr = renderer["timeRangeStartMillis"] as? String, let parsed = Double(msStr) {
                startMs = parsed
            } else {
                continue
            }
            let key = Int(startMs.rounded())
            if seenStarts.insert(key).inserted {
                result.append(LumenChapter(start: startMs / 1000.0, title: title))
            }
        }
        result.sort { $0.start < $1.start }
        return result
    }
}

// MARK: - Best-Effort "Play Next" (related video from the watch page, no key/login)

struct LumenNextVideo: Equatable {
    let videoId: String
    let title: String
}

enum LumenNextVideoClient {
    /// Fetches the first related video for `videoId` from the watch page's `ytInitialData`.
    /// No API key and no login; returns nil when YouTube refuses or there is nothing suitable.
    static func fetchNext(videoId: String, excluding: Set<String> = []) async -> LumenNextVideo? {
        guard let url = URL(string: "https://www.youtube.com/watch?v=\(videoId)") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5.0
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        req.setValue("CONSENT=YES+cb; SOCS=CAI", forHTTPHeaderField: "Cookie")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let html = String(data: data, encoding: .utf8) else { return nil }
            return parseNext(videoId: videoId, html: html, excluding: excluding)
        } catch {
            return nil
        }
    }

    private static func parseNext(videoId: String, html: String, excluding: Set<String>) -> LumenNextVideo? {
        guard let json = extractJSON(html, marker: "ytInitialData") else { return nil }
        return findRelated(in: json, current: videoId, excluding: excluding)
    }

    /// Recursively walks the JSON so the result does not depend on YouTube's exact layout path.
    private static func findRelated(in json: Any, current: String, excluding: Set<String>) -> LumenNextVideo? {
        if let dict = json as? [String: Any] {
            if let renderer = dict["compactVideoRenderer"] as? [String: Any],
               let vid = renderer["videoId"] as? String,
               !vid.isEmpty, vid != current, !excluding.contains(vid) {
                var title = ""
                if let t = renderer["title"] as? [String: Any] {
                    title = t["simpleText"] as? String ?? ""
                    if title.isEmpty, let runs = t["runs"] as? [[String: Any]], let f = runs.first {
                        title = f["text"] as? String ?? ""
                    }
                }
                return LumenNextVideo(videoId: vid, title: title)
            }
            for (_, value) in dict {
                if let found = findRelated(in: value, current: current, excluding: excluding) { return found }
            }
        } else if let arr = json as? [Any] {
            for value in arr {
                if let found = findRelated(in: value, current: current, excluding: excluding) { return found }
            }
        }
        return nil
    }

    private static func extractJSON(_ html: String, marker: String) -> [String: Any]? {
        var searchFrom = html.startIndex
        while searchFrom < html.endIndex,
              let range = html.range(of: marker, range: searchFrom..<html.endIndex) {
            searchFrom = range.upperBound
            var idx = range.upperBound
            while idx < html.endIndex, html[idx] == "\"" || html[idx] == "'" || html[idx] == "]" || html[idx] == " " {
                idx = html.index(after: idx)
            }
            guard idx < html.endIndex, html[idx] == "=" else { continue }
            idx = html.index(after: idx)
            while idx < html.endIndex, html[idx] == " " || html[idx] == "\n" || html[idx] == "\t" || html[idx] == "\r" {
                idx = html.index(after: idx)
            }
            guard idx < html.endIndex, html[idx] == "{" else { continue }
            guard let data = extractBalancedJSON(html, from: idx),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  !obj.isEmpty else { continue }
            return obj
        }
        return nil
    }

    private static func extractBalancedJSON(_ s: String, from start: String.Index) -> Data? {
        var depth = 0
        var inString = false
        var escaped = false
        var idx = start
        while idx < s.endIndex {
            let ch = s[idx]
            if inString {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inString = false }
            } else {
                switch ch {
                case "\"": inString = true
                case "{", "[": depth += 1
                case "}", "]":
                    depth -= 1
                    if depth == 0 {
                        let end = s.index(after: idx)
                        return s[start..<end].data(using: .utf8)
                    }
                default: break
                }
            }
            idx = s.index(after: idx)
        }
        return nil
    }
}
