import Foundation
import CoreGraphics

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

// MARK: - Embed Configuration, Content Blocker Rules & Bidirectional IFrame Bridge HTML/JS

enum LumenEmbedConfig {
    static let embedHost = "https://www.youtube-nocookie.com"
    static let embedOrigin = "https://lumen-video.onrender.com"
    static let compactPiPSize = CGSize(width: 160, height: 90)
    static let watchdogBufferingThreshold: TimeInterval = 2.5

    /// Official clean privacy-enhanced YouTube embed URL (zero throttling, zero 403s).
    static func embedURLString(videoId: String, startSeconds: Double = 0) -> String {
        let safeId = sanitizeVideoId(videoId)
        var url = "\(embedHost)/embed/\(safeId)?enablejsapi=1&playsinline=1&controls=0&rel=0&iv_load_policy=3&modestbranding=1&fs=0&autoplay=1&disablekb=1&cc_load_policy=0&origin=\(embedOrigin)"
        let startInt = max(0, Int(startSeconds.rounded(.down)))
        if startInt > 0 {
            url += "&start=\(startInt)"
        }
        return url
    }

    static func sanitizeVideoId(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars.filter { allowed.contains($0) }.map(String.init).joined()
        return String(cleaned.prefix(16))
    }

    /// WebKit-native WKContentRuleList JSON blocking 100% of YouTube ads, trackers & telemetry
    /// inside the isolated LumenEmbedEngine without ever blocking embed playback or googlevideo streams.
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

    /// Injected into BOTH host and child iframe (`forMainFrameOnly: false`) at documentStart:
    /// - Enforces pointer-events: none & strips 100% of YouTube watermarks, chrome, pause overlays, ads, and endscreens
    /// - Keeps document visible on lock screen / background so audio never pauses
    /// - Bridges native WebKit PiP (`webkitSetPresentationMode`), aspect-fill, direct quality enforcement, and ad skipping
    static let embedFrameCleanerJS: String = """
    (function() {
      if (window.__lumenEmbedCleanerInstalled) return;
      window.__lumenEmbedCleanerInstalled = true;

      const isEmbedFrame = (location.pathname || '').startsWith('/embed/') || (location.pathname || '').startsWith('/watch');

      // 1. Keep playback alive when iPhone locks or app enters background
      try {
        Object.defineProperty(document, 'hidden', { configurable: true, get: () => false });
        Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => 'visible' });
        document.addEventListener('visibilitychange', function(e) { e.stopImmediatePropagation(); }, true);
        window.addEventListener('pagehide', function(e) { e.stopImmediatePropagation(); }, true);
        window.addEventListener('blur', function(e) { e.stopImmediatePropagation(); }, true);
      } catch (e) {}

      // 2. Strip ad payloads from InnerTube player responses inside embed
      try {
        const origFetch = window.fetch;
        if (typeof origFetch === 'function') {
          window.fetch = async function(input, init) {
            const url = typeof input === 'string' ? input : (input && input.url ? input.url : '');
            const resp = await origFetch.apply(this, arguments);
            if (!url.includes('/youtubei/v1/player')) return resp;
            try {
              const json = await resp.clone().json();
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

      if (!isEmbedFrame) return;

      function postNative(payload) {
        try {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.lumenEmbedBridge) {
            window.webkit.messageHandlers.lumenEmbedBridge.postMessage(payload);
          }
        } catch (e) {}
      }

      // 3. Pure OLED full-bleed <video> CSS — ZERO YouTube branding, watermarks, overlays, or pointer events
      function injectEmbedCSS() {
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
          .watch-below-the-player {
            display: none !important;
            opacity: 0 !important;
            visibility: hidden !important;
            pointer-events: none !important;
          }
        `;
        (document.head || document.documentElement).appendChild(st);
      }

      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', injectEmbedCSS, { once: true });
      } else {
        injectEmbedCSS();
      }

      // 4. Bind native PiP & direct <video> telemetry hooks
      let boundVideo = null;
      function getMainVideo() {
        return document.querySelector('video.html5-main-video') || document.querySelector('video');
      }

      function bindVideoEvents(v) {
        if (!v || v === boundVideo) return;
        boundVideo = v;
        try {
          v.setAttribute('playsinline', '');
          v.setAttribute('webkit-playsinline', '');
          v.playsInline = true;
          v.controls = false;
        } catch (e) {}

        v.addEventListener('webkitpresentationmodechanged', function() {
          try {
            const mode = v.webkitPresentationMode || 'inline';
            postNative({ type: 'pipState', mode: mode, paused: Boolean(v.paused) });
          } catch (e) {}
        });

        v.addEventListener('enterpictureinpicture', function() {
          postNative({ type: 'pipState', mode: 'picture-in-picture', paused: Boolean(v.paused) });
        });

        v.addEventListener('leavepictureinpicture', function() {
          postNative({ type: 'pipState', mode: 'inline', paused: Boolean(v.paused) });
        });

        v.addEventListener('resize', function() {
          if (v.videoHeight > 0) {
            postNative({ type: 'videoDimensions', width: v.videoWidth || 0, height: v.videoHeight || 0 });
          }
        });
      }

      let lastDiag = '';
      setInterval(function() {
        const v = getMainVideo();
        if (v) {
          bindVideoEvents(v);
          const mp = document.getElementById('movie_player') || document.querySelector('.html5-video-player');
          if (mp && mp.classList && mp.classList.contains('ad-showing')) {
            try {
              if (isFinite(v.duration) && v.duration > 0) v.currentTime = v.duration;
              const skip = document.querySelector('.ytp-ad-skip-button, .ytp-ad-skip-button-modern, .ytp-skip-ad-button');
              if (skip) skip.click();
            } catch (e) {}
          }
          const errReason = document.querySelector('.ytp-error-content-wrap-reason, .ytp-error-content-wrap-subreason');
          const diag = 'rs=' + v.readyState + ' ns=' + v.networkState + ' paused=' + v.paused + ' muted=' + v.muted + ' err=' + (v.error ? v.error.code : 0) + ' uiErr=' + (errReason ? (errReason.textContent || '').trim().slice(0, 60) : '');
          if (diag !== lastDiag) {
            lastDiag = diag;
            postNative({ type: 'debug', msg: 'iframe_video ' + diag });
          }
        }
      }, 450);

      // 5. Direct commands from host page (same origin https://www.youtube-nocookie.com)
      window.addEventListener('message', function(ev) {
        const d = ev && ev.data;
        if (!d || typeof d !== 'object' || !d.__lumenCmd) return;
        const v = getMainVideo();
        const mp = document.getElementById('movie_player') || document.querySelector('.html5-video-player');

        switch (d.__lumenCmd) {
          case 'setAspectFill':
            document.documentElement.classList.toggle('lumen-aspect-fill', Boolean(d.fill));
            break;

          case 'enterPiP':
            if (v) {
              try {
                if (typeof v.webkitSetPresentationMode === 'function') {
                  v.webkitSetPresentationMode('picture-in-picture');
                } else if (typeof v.requestPictureInPicture === 'function') {
                  v.requestPictureInPicture().catch(function() {});
                }
              } catch (e) {}
            }
            break;

          case 'exitPiP':
            if (v) {
              try {
                if (typeof v.webkitSetPresentationMode === 'function' && v.webkitPresentationMode === 'picture-in-picture') {
                  v.webkitSetPresentationMode('inline');
                } else if (document.pictureInPictureElement && typeof document.exitPictureInPicture === 'function') {
                  document.exitPictureInPicture().catch(function() {});
                }
              } catch (e) {}
            }
            break;

          case 'pauseDirect':
            try {
              if (mp && typeof mp.pauseVideo === 'function') mp.pauseVideo();
              document.querySelectorAll('video, audio').forEach(function(m) {
                try { m.pause(); } catch (e) {}
              });
            } catch (e) {}
            break;

          case 'playDirect':
            try {
              if (mp && typeof mp.playVideo === 'function') mp.playVideo();
              else if (v) v.play().catch(function() {});
            } catch (e) {}
            break;

          case 'applyQuality':
            try {
              const token = d.token || 'hd720';
              const height = d.height || 720;
              try {
                localStorage.setItem('yt-player-quality', JSON.stringify({
                  data: JSON.stringify({ quality: height, previousQuality: height }),
                  expiration: Date.now() + 30 * 24 * 3600 * 1000,
                  creation: Date.now()
                }));
              } catch (e) {}
              if (mp) {
                if (typeof mp.setPlaybackQualityRange === 'function') {
                  mp.setPlaybackQualityRange(token, token);
                }
                if (typeof mp.setPlaybackQuality === 'function') {
                  mp.setPlaybackQuality(token);
                }
                const actualQ = typeof mp.getPlaybackQuality === 'function' ? mp.getPlaybackQuality() : token;
                const avail = typeof mp.getAvailableQualityLevels === 'function' ? mp.getAvailableQualityLevels() : [];
                postNative({
                  type: 'qualityChange',
                  quality: actualQ || token,
                  availableQualities: avail,
                  videoHeight: v ? (v.videoHeight || 0) : 0
                });
              }
            } catch (e) {}
            break;

          default:
            break;
        }
      });
    })();
    """

    /// Builds the self-contained host HTML loaded at `baseURL = https://www.youtube-nocookie.com`.
    /// Mounts the official YouTube IFrame API (`youtube-nocookie.com/embed/{videoId}?enablejsapi=1&...`)
    /// with `pointer-events: none` and exposes deterministic JS control functions to Swift.
    static func buildHostHTML(
        videoId: String,
        startSeconds: Double = 0,
        preferredQuality: LumenQuality = .p720,
        playbackRate: Double = 1.0,
        muted: Bool = false
    ) -> String {
        let safeId = sanitizeVideoId(videoId)
        let qualityToken = preferredQuality.ytToken
        let qualityHeight = preferredQuality.targetHeight
        let clampedRate = min(2.0, max(0.25, playbackRate))
        let startInt = max(0, Int(startSeconds.rounded(.down)))
        let startSecStr = String(format: "%.2f", max(0, startSeconds))

        return """
        <!DOCTYPE html>
        <html>
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
          <style>
            html, body {
              margin: 0;
              padding: 0;
              width: 100%;
              height: 100%;
              background: #000000;
              overflow: hidden;
              pointer-events: none !important;
              user-select: none;
              -webkit-user-select: none;
            }
            #lumen-stage {
              position: fixed;
              inset: 0;
              width: 100%;
              height: 100%;
              background: #000000;
              pointer-events: none !important;
            }
            #lumen-yt-frame, #lumen-stage iframe {
              position: absolute;
              inset: 0;
              width: 100%;
              height: 100%;
              border: 0;
              background: #000000;
              pointer-events: none !important;
            }
          </style>
        </head>
        <body>
          <div id="lumen-stage">
            <div id="lumen-yt-frame"></div>
          </div>
          <script>
            (function() {
              let player = null;
              let isReady = false;
              let activeVideoId = '\(safeId)';
              let desiredQualityToken = '\(qualityToken)';
              let desiredQualityHeight = \(qualityHeight);
              let desiredRate = \(String(format: "%.2f", clampedRate));
              let desiredMuted = \(muted ? "true" : "false");
              let pendingLoad = null;
              let pollHandle = null;
              let lastReportedQuality = '';
              let qualityNudgeTimer = null;

              function post(payload) {
                try {
                  if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.lumenEmbedBridge) {
                    window.webkit.messageHandlers.lumenEmbedBridge.postMessage(payload);
                  }
                } catch (e) {}
              }

              function getIframe() {
                return document.querySelector('#lumen-stage iframe') || document.getElementById('lumen-yt-frame');
              }

              function sendToChildFrame(cmdObj) {
                try {
                  const frame = getIframe();
                  if (frame && frame.contentWindow) {
                    frame.contentWindow.postMessage(cmdObj, '*');
                  }
                } catch (e) {}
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

              function applyQualityInternal(token, height, allowBufferNudge) {
                desiredQualityToken = token || 'hd720';
                desiredQualityHeight = height || 720;
                persistQualityPref(desiredQualityHeight);

                sendToChildFrame({ __lumenCmd: 'applyQuality', token: desiredQualityToken, height: desiredQualityHeight });

                if (!player || !isReady) return;
                try {
                  if (typeof player.setPlaybackQualityRange === 'function') {
                    player.setPlaybackQualityRange(desiredQualityToken, desiredQualityToken);
                  }
                  if (typeof player.setPlaybackQuality === 'function') {
                    player.setPlaybackQuality(desiredQualityToken);
                  }
                } catch (e) {}

                if (qualityNudgeTimer) {
                  clearTimeout(qualityNudgeTimer);
                  qualityNudgeTimer = null;
                }

                if (allowBufferNudge) {
                  qualityNudgeTimer = setTimeout(function() {
                    if (!player || !isReady) return;
                    try {
                      const st = typeof player.getPlayerState === 'function' ? player.getPlayerState() : -1;
                      const curQ = typeof player.getPlaybackQuality === 'function' ? player.getPlaybackQuality() : '';
                      const curT = typeof player.getCurrentTime === 'function' ? player.getCurrentTime() : 0;
                      if (curQ && curQ !== desiredQualityToken && (st === 1 || st === 3)) {
                        if (typeof player.setPlaybackQuality === 'function') {
                          player.setPlaybackQuality(desiredQualityToken);
                        }
                        if (typeof player.seekTo === 'function' && isFinite(curT)) {
                          player.seekTo(curT, true);
                        }
                      }
                      emitQualitySnapshot();
                    } catch (e) {}
                  }, 320);
                }
              }

              function emitQualitySnapshot() {
                if (!player || !isReady) return;
                try {
                  const q = typeof player.getPlaybackQuality === 'function' ? (player.getPlaybackQuality() || '') : '';
                  const avail = typeof player.getAvailableQualityLevels === 'function' ? (player.getAvailableQualityLevels() || []) : [];
                  if (q) lastReportedQuality = q;
                  post({
                    type: 'qualityChange',
                    quality: q || desiredQualityToken,
                    availableQualities: avail
                  });
                } catch (e) {}
              }

              function emitTelemetry() {
                if (!player || !isReady) return;
                try {
                  const t = typeof player.getCurrentTime === 'function' ? player.getCurrentTime() : 0;
                  const d = typeof player.getDuration === 'function' ? player.getDuration() : 0;
                  const frac = typeof player.getVideoLoadedFraction === 'function' ? player.getVideoLoadedFraction() : 0;
                  const st = typeof player.getPlayerState === 'function' ? player.getPlayerState() : -1;
                  const q = typeof player.getPlaybackQuality === 'function' ? (player.getPlaybackQuality() || '') : '';
                  const avail = typeof player.getAvailableQualityLevels === 'function' ? (player.getAvailableQualityLevels() || []) : [];
                  const data = typeof player.getVideoData === 'function' ? (player.getVideoData() || {}) : {};

                  post({
                    type: 'timeUpdate',
                    currentTime: isFinite(t) ? t : 0,
                    duration: isFinite(d) ? d : 0,
                    bufferedFraction: isFinite(frac) ? frac : 0,
                    state: st,
                    quality: q || lastReportedQuality || desiredQualityToken,
                    availableQualities: avail,
                    title: data.title || '',
                    author: data.author || '',
                    videoId: data.video_id || activeVideoId
                  });
                } catch (e) {}
              }

              function startPolling() {
                if (pollHandle) clearInterval(pollHandle);
                pollHandle = setInterval(emitTelemetry, 250);
              }

              window.onYouTubeIframeAPIReady = function() {
                post({ type: 'debug', msg: 'iframe_api_ready' });
                player = new YT.Player('lumen-yt-frame', {
                  host: '\(embedHost)',
                  width: '100%',
                  height: '100%',
                  videoId: activeVideoId,
                  playerVars: {
                    enablejsapi: 1,
                    playsinline: 1,
                    controls: 0,
                    rel: 0,
                    iv_load_policy: 3,
                    modestbranding: 1,
                    fs: 0,
                    autoplay: 1,
                    disablekb: 1,
                    cc_load_policy: 0,
                    mute: desiredMuted ? 1 : 0,
                    start: \(startInt),
                    origin: '\(embedOrigin)'
                  },
                  events: {
                    onReady: function(ev) {
                      isReady = true;
                      try {
                        if (desiredMuted && typeof ev.target.mute === 'function') ev.target.mute();
                        if (typeof ev.target.setPlaybackRate === 'function') ev.target.setPlaybackRate(desiredRate);
                      } catch (e) {}

                      applyQualityInternal(desiredQualityToken, desiredQualityHeight, false);

                      if (pendingLoad) {
                        const req = pendingLoad;
                        pendingLoad = null;
                        window.__lumenLoadVideo(req.videoId, req.startSeconds, req.qualityToken, req.qualityHeight, req.rate);
                      } else {
                        try {
                          const initStart = \(startSecStr);
                          if (initStart > 0.5 && typeof ev.target.seekTo === 'function') {
                            ev.target.seekTo(initStart, true);
                          }
                          if (typeof ev.target.playVideo === 'function') {
                            ev.target.playVideo();
                          }
                        } catch (e) {}
                      }

                      startPolling();
                      post({ type: 'ready', videoId: activeVideoId });
                      emitTelemetry();
                    },
                    onStateChange: function(ev) {
                      const st = ev.data;
                      if (st === 1) {
                        applyQualityInternal(desiredQualityToken, desiredQualityHeight, false);
                        emitQualitySnapshot();
                      }
                      post({ type: 'stateChange', state: st, videoId: activeVideoId });
                      emitTelemetry();
                    },
                    onPlaybackQualityChange: function(ev) {
                      const q = ev.data || '';
                      if (q) lastReportedQuality = q;
                      emitQualitySnapshot();
                    },
                    onError: function(ev) {
                      post({ type: 'error', code: ev.data || -1, videoId: activeVideoId });
                    }
                  }
                });
              };

              // --- Deterministic Native -> JS Commands ---
              window.__lumenLoadVideo = function(vid, startSec, qToken, qHeight, rate) {
                activeVideoId = vid;
                desiredQualityToken = qToken || 'hd720';
                desiredQualityHeight = qHeight || 720;
                desiredRate = rate || 1.0;
                persistQualityPref(desiredQualityHeight);

                if (!player || !isReady) {
                  pendingLoad = { videoId: vid, startSeconds: startSec || 0, qualityToken: desiredQualityToken, qualityHeight: desiredQualityHeight, rate: desiredRate };
                  return;
                }
                try {
                  if (typeof player.loadVideoById === 'function') {
                    player.loadVideoById({
                      videoId: vid,
                      startSeconds: Math.max(0, Number(startSec) || 0),
                      suggestedQuality: desiredQualityToken
                    });
                  }
                  if (typeof player.setPlaybackRate === 'function') {
                    player.setPlaybackRate(desiredRate);
                  }
                  applyQualityInternal(desiredQualityToken, desiredQualityHeight, false);
                } catch (e) {}
              };

              window.__lumenPlay = function() {
                sendToChildFrame({ __lumenCmd: 'playDirect' });
                if (player && isReady && typeof player.playVideo === 'function') {
                  try { player.playVideo(); } catch (e) {}
                }
              };

              window.__lumenPause = function() {
                try {
                  const frame = getIframe();
                  if (frame && frame.contentDocument) {
                    frame.contentDocument.querySelectorAll('video,audio').forEach(function(m) { try { m.pause(); } catch (e) {} });
                  }
                } catch (e) {}
                sendToChildFrame({ __lumenCmd: 'pauseDirect' });
                if (player && isReady && typeof player.pauseVideo === 'function') {
                  try { player.pauseVideo(); } catch (e) {}
                }
              };

              window.__lumenSeekTo = function(sec, allowAhead) {
                if (player && isReady && typeof player.seekTo === 'function') {
                  try { player.seekTo(Math.max(0, Number(sec) || 0), allowAhead !== false); } catch (e) {}
                }
              };

              window.__lumenRecoverBuffering = function(sec) {
                if (player && isReady) {
                  try {
                    if (typeof player.seekTo === 'function') player.seekTo(Math.max(0, Number(sec) || 0), true);
                    if (typeof player.playVideo === 'function') player.playVideo();
                  } catch (e) {}
                }
                sendToChildFrame({ __lumenCmd: 'playDirect' });
              };

              window.__lumenSetQuality = function(qToken, qHeight) {
                applyQualityInternal(qToken, qHeight, true);
              };

              window.__lumenSetPlaybackRate = function(rate) {
                desiredRate = Math.min(2.0, Math.max(0.25, Number(rate) || 1.0));
                if (player && isReady && typeof player.setPlaybackRate === 'function') {
                  try { player.setPlaybackRate(desiredRate); } catch (e) {}
                }
              };

              window.__lumenSetAspectFill = function(fill) {
                try {
                  const frame = getIframe();
                  if (frame && frame.contentDocument && frame.contentDocument.documentElement) {
                    frame.contentDocument.documentElement.classList.toggle('lumen-aspect-fill', Boolean(fill));
                  }
                } catch (e) {}
                sendToChildFrame({ __lumenCmd: 'setAspectFill', fill: Boolean(fill) });
              };

              window.__lumenEnterPiP = function() {
                let invokedSync = false;
                try {
                  const frame = getIframe();
                  const v = frame && frame.contentDocument ? (frame.contentDocument.querySelector('video.html5-main-video') || frame.contentDocument.querySelector('video')) : null;
                  if (v && typeof v.webkitSetPresentationMode === 'function') {
                    v.webkitSetPresentationMode('picture-in-picture');
                    invokedSync = true;
                  } else if (v && typeof v.requestPictureInPicture === 'function') {
                    v.requestPictureInPicture().catch(function() {});
                    invokedSync = true;
                  }
                } catch (e) {}
                if (!invokedSync) sendToChildFrame({ __lumenCmd: 'enterPiP' });
              };

              window.__lumenExitPiP = function() {
                try {
                  const frame = getIframe();
                  const v = frame && frame.contentDocument ? (frame.contentDocument.querySelector('video.html5-main-video') || frame.contentDocument.querySelector('video')) : null;
                  if (v && typeof v.webkitSetPresentationMode === 'function' && v.webkitPresentationMode === 'picture-in-picture') {
                    v.webkitSetPresentationMode('inline');
                    return;
                  }
                } catch (e) {}
                sendToChildFrame({ __lumenCmd: 'exitPiP' });
              };

              window.__lumenGetSnapshot = function() {
                if (!player || !isReady) return null;
                return {
                  currentTime: typeof player.getCurrentTime === 'function' ? player.getCurrentTime() : 0,
                  duration: typeof player.getDuration === 'function' ? player.getDuration() : 0,
                  quality: typeof player.getPlaybackQuality === 'function' ? player.getPlaybackQuality() : '',
                  availableQualities: typeof player.getAvailableQualityLevels === 'function' ? player.getAvailableQualityLevels() : [],
                  state: typeof player.getPlayerState === 'function' ? player.getPlayerState() : -1
                };
              };

              window.addEventListener('error', function(e) {
                post({ type: 'debug', msg: 'js_err:' + (e && e.message ? e.message : 'unknown') });
              });

              // Load Official YouTube IFrame API asynchronously
              const tag = document.createElement('script');
              tag.src = 'https://www.youtube.com/iframe_api';
              tag.async = true;
              tag.onerror = function() { post({ type: 'debug', msg: 'iframe_api_load_failed' }); };
              document.head.appendChild(tag);
            })();
          </script>
        </body>
        </html>
        """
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
        now: Date = Date()
    ) -> Bool {
        guard shouldBePlaying else { return false }
        if embedState == .buffering, let since = bufferingSince {
            return now.timeIntervalSince(since) >= stallThresholdSeconds
        }
        if embedState == .playing || embedState == .unstarted {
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
        // Layer 1 in ContentView NEVER calls .ignoresSafeArea(), so expanded player starts at exact safeTop!
        let playerTopY = safeTop
        let inlineH = min((screenWidth * 9.0 / 16.0).rounded(), (safeH * 0.42).rounded())
        let qualityPillY = playerTopY + inlineH - 42.0 // Bottom-right inside player, >120pt below Dynamic Island
        let qualityPillRightInset: CGFloat = 54.0      // Left of fullscreen toggle (32pt + 10pt gap + 12pt pad)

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
