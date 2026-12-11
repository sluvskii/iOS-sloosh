import Foundation
import UIKit
import WebKit

@MainActor
final class AllohaRuntimeResolver: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    private static var iframeCache: [String: (result: [String: Any], expiresAt: Date)] = [:]
    private static let cacheTtl: TimeInterval = 45 // Достаточно для мгновенного предзагруженного старта, без задержки при смене озвучки

    /// Инвалидирует кэш для конкретного iframeUrl (используется при смене озвучки)
    static func invalidateCache(for iframeUrl: String) {
        iframeCache.removeValue(forKey: iframeUrl)
    }

    /// Фоново прогревает следующий эпизод в кэш, не прерывая текущее воспроизведение.
    static func prewarm(iframeUrl: String) async {
        guard !iframeUrl.isEmpty else { return }
        if let cached = iframeCache[iframeUrl], cached.expiresAt > Date().addingTimeInterval(15) {
            return
        }
        let resolver = AllohaRuntimeResolver()
        _ = try? await resolver.resolve(iframeUrl: iframeUrl)
    }

    private static var uaIndex = 0
    private static let userAgents = [
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/133.0.0.0 Safari/537.36",
        "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/133.0.0.0 Safari/537.36",
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_4) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/133.0.0.0 Safari/537.36"
    ]

    @MainActor
    private static func nextUserAgent() -> String {
        let idx = uaIndex % userAgents.count
        uaIndex += 1
        return userAgents[idx]
    }

    private var webView: WKWebView?
    private var timeoutTask: DispatchWorkItem?
    private var fallbackTask: DispatchWorkItem?
    private var didFinish = false
    private var headers: [String: String] = [:]
    private var pendingPayloads: [String] = []
    private var bestMasterPayload: String?
    private var bestHlsSourcePayload: String?
    private var bestDirectPayload: String?
    private var bestFileListPayload: String?
    private var continuation: CheckedContinuation<[String: Any], Error>?
    private var baseURL: URL?
    private var startedAt: Date = Date()
    private var hasScheduledPartialAuthWindow = false
    private var lastDiagSummary: String = ""

    func resolve(iframeUrl: String) async throws -> [String: Any] {
        if let cached = Self.iframeCache[iframeUrl], cached.expiresAt > Date() {
            return cached.result
        }

        guard let url = URL(string: iframeUrl) else {
            throw NSError(domain: "SlooshCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid iframe URL"])
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if didFinish || Task.isCancelled {
                    didFinish = true
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                self.baseURL = url
                self.start(with: url)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel()
            }
        }
    }

    @MainActor
    func cancel() {
        finish(with: CancellationError())
    }

    @MainActor
    private func start(with url: URL) {
        guard !didFinish else { return }
        startedAt = Date()
        hasScheduledPartialAuthWindow = false
        lastDiagSummary = ""
        let provider = SharedWebViewProvider.shared
        let webView = provider.createIsolatedWebView(for: self, delegate: self)
        self.webView = webView
        let ua = Self.nextUserAgent()
        webView.customUserAgent = ua

        // Предварительно заполняем Referer/Origin/UA самого iframe; WS edge_hash / pnc / Authorizations
        // доезжают следом и перехватываются в bootstrapScript внутри cross-origin iframe.
        if let scheme = url.scheme, let host = url.host {
            let portSuffix = url.port.map { ":\($0)" } ?? ""
            let origin = "\(scheme)://\(host)\(portSuffix)"
            headers["origin"] = origin
            headers["referer"] = "\(origin)/"
            headers["user-agent"] = ua
        }

        startTimeout()

        let loadUrl = AllohaStreamHeaderPolicy.iframeURLWithAutoplay(url)
        // КРИТИЧНО: wrapper HTML обязан быть cross-origin относительно iframe, иначе внутри iframe
        // `window.frameElement !== null` включает анти-embed ветку плеера и портит подпись /bnsi.
        let wrapperBaseURL = AllohaStreamHeaderPolicy.crossOriginWrapperBaseURL(for: loadUrl)
        webView.loadHTMLString(Self.wrapperHTML(for: loadUrl), baseURL: wrapperBaseURL)
    }

    private func startTimeout() {
        let task = DispatchWorkItem { [weak self] in
            guard let self, !self.didFinish else { return }
            let elapsedMs = Int(Date().timeIntervalSince(self.startedAt) * 1000)
            let host = self.baseURL?.host ?? "unknown"
            let readiness = AllohaStreamHeaderPolicy.authReadiness(for: self.headers)
            let diagSuffix = self.lastDiagSummary.isEmpty ? "" : ", diag=\(self.lastDiagSummary)"
            AppDiagnostics.shared.log(
                "[AllohaRuntimeResolver] Timeout after \(elapsedMs)ms (host=\(host), hlsSource=\(self.bestHlsSourcePayload != nil), master=\(self.bestMasterPayload != nil), segCtrl=\(readiness.hasSegmentControl), plCtrl=\(readiness.hasPlaylistControl), bearer=\(readiness.hasBearerAuth), payloads=\(self.pendingPayloads.count)\(diagSuffix))"
            )
            self.finish(
                with: NSError(
                    domain: "SlooshCore",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Alloha runtime parser did not return playable URL (timeout)"]
                )
            )
        }
        timeoutTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 18, execute: task)
    }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsErr = error as NSError
        guard !(nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled) else { return }
        AppDiagnostics.shared.log("[AllohaRuntimeResolver] Provisional nav error (host=\(baseURL?.host ?? "unknown")): \(nsErr.domain) \(nsErr.code) \(nsErr.localizedDescription)")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsErr = error as NSError
        guard !(nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled) else { return }
        AppDiagnostics.shared.log("[AllohaRuntimeResolver] Nav error (host=\(baseURL?.host ?? "unknown")): \(nsErr.domain) \(nsErr.code) \(nsErr.localizedDescription)")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        AppDiagnostics.shared.log("[AllohaRuntimeResolver] WebContent process terminated (host=\(baseURL?.host ?? "unknown"))")
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !didFinish,
              let body = message.body as? [String: Any] else {
            return
        }

        if let msgType = body["type"] as? String, msgType == "diag",
           let diagPayload = body["payload"] as? String, !diagPayload.isEmpty {
            lastDiagSummary = String(diagPayload.prefix(160))
            return
        }

        if let incoming = Self.stringDictionary(from: body["headers"]) {
            for (k, v) in incoming {
                if (k == "origin" || k == "referer") && !v.lowercased().hasPrefix("http") {
                    continue
                }
                headers[k] = v
            }
            resolveBestPayloadIfReady()
        }

        guard let payload = body["payload"] as? String, !payload.isEmpty else {
            return
        }

        pendingPayloads.append(payload)
        if pendingPayloads.count > 12 {
            pendingPayloads.removeFirst(pendingPayloads.count - 12)
        }

        if payload.contains("fileList") && bestFileListPayload == nil {
            bestFileListPayload = payload
        }

        if isMasterPlaylistPayload(payload) {
            bestMasterPayload = payload
            scheduleFallbackResolve(for: payload, delay: bestHlsSourcePayload == nil ? 2.4 : 0.8)
            return
        }

        resolveIfReady(payload)
    }

    private func resolveIfReady(_ payload: String) {
        guard !didFinish else { return }

        if payload.contains("hlsSource") {
            bestHlsSourcePayload = payload
            // Ждём полную пару заголовков (WS edge_hash для сегментов + playlist_hash/Authorizations для .m3u8).
            // Как только оба придут, resolveBestPayloadIfReady() завершит резолв мгновенно.
            // ВАЖНО: статичный pnc[0] из /bnsi/ JSON НЕ сокращает окно ожидания до 2.6с —
            // сокращаем только когда реально доехал хотя бы один live-заголовок (WS edge_hash или Bearer Authorizations).
            if hasFullAllohaAuthHeaders {
                scheduleFallbackResolve(for: payload, delay: 0.15)
                resolveBestAvailablePayload(fallback: payload)
            } else if hasLiveAllohaRuntimeAuth {
                hasScheduledPartialAuthWindow = true
                scheduleFallbackResolve(for: payload, delay: 2.6)
            } else {
                scheduleFallbackResolve(for: payload, delay: 5.0)
            }
            return
        }

        if isPlayablePayload(payload) {
            bestDirectPayload = payload
            let delay: TimeInterval = hasFullAllohaAuthHeaders ? 0.35 : (hasLiveAllohaRuntimeAuth ? 2.2 : 4.0)
            scheduleFallbackResolve(for: payload, delay: delay)
        }
    }

    private func resolveBestPayloadIfReady() {
        guard !didFinish else { return }
        if hasFullAllohaAuthHeaders && (bestHlsSourcePayload != nil || bestMasterPayload != nil) {
            resolveBestAvailablePayload(fallback: bestHlsSourcePayload ?? bestMasterPayload ?? "")
        } else if hasFullAllohaAuthHeaders && bestDirectPayload != nil {
            resolveBestAvailablePayload(fallback: bestDirectPayload ?? "")
        } else if hasLiveAllohaRuntimeAuth && !hasScheduledPartialAuthWindow,
                  let best = bestHlsSourcePayload ?? bestMasterPayload {
            // Получили одну половину live-заголовков (например, Authorizations с master.m3u8 или WS edge_hash) —
            // даём 2.6с, чтобы доехала вторая половина.
            hasScheduledPartialAuthWindow = true
            scheduleFallbackResolve(for: best, delay: 2.6)
        }
    }

    private func resolveBestAvailablePayload(fallback: String) {
        guard let baseURL else { return }

        // Собираем субтитры и fileList со ВСЕХ полученных payload (HTML, Playerjs, API)
        var allSubtitles: [[String: Any]] = []
        var fileGroupInfo: AllohaRuntimeParser.FileGroupInfo?
        let allPayloadsToScan = (pendingPayloads + [bestFileListPayload, bestHlsSourcePayload, bestMasterPayload, bestDirectPayload, fallback])
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        for p in allPayloadsToScan {
            allSubtitles.append(contentsOf: AllohaRuntimeParser.subtitleTracks(in: p, baseURL: baseURL))
            if fileGroupInfo == nil {
                fileGroupInfo = AllohaRuntimeParser.extractFileGroupInfo(from: p)
            }
        }
        var seenSubUrls = Set<String>()
        let uniqueSubtitles = allSubtitles.filter { sub in
            guard let u = sub["url"] as? String, !u.isEmpty else { return false }
            return seenSubUrls.insert(u).inserted
        }

        let payloads = [bestHlsSourcePayload, bestMasterPayload, bestDirectPayload, fallback.isEmpty ? nil : fallback]
            .compactMap { $0 }
        var seen = Set<String>()
        for payload in payloads where seen.insert(payload).inserted {
            let parsed = AllohaRuntimeParser.parsePayload(payload, baseURL: baseURL.absoluteString, headers: headers) ?? [:]
            if let variants = parsed["audioVariants"] as? [[String: Any]] {
                let chosenUrl: String? = (parsed["videoURL"] as? String)
                    ?? variants.first(where: { (($0["url"] as? String) ?? "").isEmpty == false })?["url"] as? String
                    ?? bestMasterPayload
                
                if let url = chosenUrl {
                    let mappedVariants = variants.compactMap { item -> [String: Any]? in
                        guard let variantUrl = item["url"] as? String, !variantUrl.isEmpty else { return nil }
                        let title = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let qualityVariants = (item["qualityVariants"] as? [[String: Any]]) ?? []
                        let audioId = (item["audioId"] as? String) ?? ""
                        let isDefault = (item["isDefault"] as? Bool) ?? false
                        return [
                            "title": (title?.isEmpty == false) ? title! : "Unknown",
                            "url": variantUrl,
                            "audioId": audioId,
                            "isDefault": isDefault,
                            "qualityVariants": qualityVariants
                        ]
                    }
                    var result: [String: Any] = [
                        "url": url,
                        "subtitles": uniqueSubtitles,
                        "audioVariants": mappedVariants,
                        "qualityVariants": parsed["qualityVariants"] ?? [],
                        "mirrorUrlsByUrl": parsed["mirrorUrlsByUrl"] ?? [String: [String]](),
                        "headers": headers,
                        "introRange": (parsed["introRange"] ?? NSNull()) as Any,
                        "outroRange": (parsed["outroRange"] ?? NSNull()) as Any
                    ]
                    if let edgeSession = parsed["edgeSession"] {
                        result["edgeSession"] = edgeSession
                    }
                    if let fg = fileGroupInfo {
                        if let active = fg.activeGroupId { result["activeFileGroupId"] = active }
                        result["fileGroupsById"] = fg.groupsByTranslationId
                        result["fileGroupsByName"] = fg.groupsByTranslationName
                        result["releaseQualityById"] = fg.releaseQualityByTranslationId
                    }
                    finish(with: result)
                    return
                }
            }
            if let url = parsed["videoURL"] as? String, !url.isEmpty {
                var result: [String: Any] = [
                    "url": url,
                    "subtitles": uniqueSubtitles,
                    "audioVariants": [],
                    "qualityVariants": parsed["qualityVariants"] ?? [],
                    "mirrorUrlsByUrl": parsed["mirrorUrlsByUrl"] ?? [String: [String]](),
                    "headers": headers,
                    "introRange": (parsed["introRange"] ?? NSNull()) as Any,
                    "outroRange": (parsed["outroRange"] ?? NSNull()) as Any
                ]
                if let edgeSession = parsed["edgeSession"] {
                    result["edgeSession"] = edgeSession
                }
                if let fg = fileGroupInfo {
                    if let active = fg.activeGroupId { result["activeFileGroupId"] = active }
                    result["fileGroupsById"] = fg.groupsByTranslationId
                    result["fileGroupsByName"] = fg.groupsByTranslationName
                    result["releaseQualityById"] = fg.releaseQualityByTranslationId
                }
                finish(with: result)
                return
            }
        }
        // Если ни один payload не дал результат, но у нас есть мастер-плейлист URL — вернём его напрямую
        if let masterUrl = bestMasterPayload, !masterUrl.isEmpty,
           masterUrl.contains("http"), masterUrl.contains(".m3u8") {
            finish(with: [
                "url": masterUrl,
                "subtitles": uniqueSubtitles,
                "audioVariants": [],
                "qualityVariants": [],
                "headers": headers
            ])
            return
        }
        // Если есть любая прямая воспроизводимая ссылка — вернём её
        if let directUrl = bestDirectPayload, !directUrl.isEmpty,
           directUrl.contains("http"), isPlayableURL(directUrl) {
            finish(with: [
                "url": directUrl,
                "subtitles": uniqueSubtitles,
                "audioVariants": [],
                "qualityVariants": [],
                "headers": headers
            ])
        }
        // Иначе ждём следующего payload или таймаута
    }

    private func scheduleFallbackResolve(for payload: String, delay: TimeInterval) {
        fallbackTask?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self, !self.didFinish else { return }
            self.resolveBestAvailablePayload(fallback: payload)
        }
        fallbackTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
    }

    private var hasFullAllohaAuthHeaders: Bool {
        AllohaStreamHeaderPolicy.authReadiness(for: headers).hasFullAuth
    }

    private var hasLiveAllohaRuntimeAuth: Bool {
        AllohaStreamHeaderPolicy.hasLiveRuntimeAuth(for: headers)
    }

    private func isLikelyURL(_ payload: String) -> Bool {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("<") || trimmed.contains(" ") { return false }
        return trimmed.hasPrefix("http") || trimmed.hasPrefix("//")
    }

    private func isMasterPlaylistPayload(_ payload: String) -> Bool {
        guard isLikelyURL(payload) else { return false }
        return payload.localizedCaseInsensitiveContains("master.m3u8")
    }

    private func isPlayableURL(_ url: String) -> Bool {
        let lower = url.lowercased()
        if lower.contains("blank.mp4") || lower.contains("cdn.plyr.io") { return false }
        return lower.contains(".m3u8") || lower.contains(".mp4") || lower.contains(".mpd")
    }

    private func isPlayablePayload(_ payload: String) -> Bool {
        guard isLikelyURL(payload) else { return false }
        let lower = payload.lowercased()
        if lower.contains("blank.mp4") || lower.contains("cdn.plyr.io") { return false }
        return lower.contains(".m3u8")
            || lower.contains(".mp4")
            || lower.contains(".mpd")
    }

    private func finish(with result: [String: Any]) {
        guard !didFinish else { return }
        didFinish = true

        let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
        let host = baseURL?.host ?? "unknown"
        let readiness = AllohaStreamHeaderPolicy.authReadiness(for: headers)
        let variantsCount = (result["audioVariants"] as? [[String: Any]])?.count ?? 0
        let hasAuth = (headers["authorizations"]?.isEmpty == false) || (headers["authorization"]?.isEmpty == false)
        let hasPlCtrl = headers[AllohaStreamHeaderPolicy.playlistControlKey]?.isEmpty == false
        AppDiagnostics.shared.log(
            "[AllohaRuntimeResolver] Resolved host=\(host) in \(elapsedMs)ms (edge=\(readiness.hasSegmentControl), plCtrl=\(hasPlCtrl), auth=\(hasAuth), variants=\(variantsCount))"
        )

        let hasEdgeSession = result["edgeSession"] != nil
        if let originalUrl = baseURL?.absoluteString,
           AllohaStreamHeaderPolicy.shouldCacheResolvedHeaders(headers, hasEdgeSession: hasEdgeSession) {
            Self.iframeCache[originalUrl] = (result: result, expiresAt: Date().addingTimeInterval(Self.cacheTtl))
        }

        cleanup()
        continuation?.resume(returning: result)
        continuation = nil
    }

    private func finish(with error: Error) {
        guard !didFinish else { return }
        didFinish = true
        cleanup()
        continuation?.resume(throwing: error)
        continuation = nil
    }

    private func cleanup() {
        timeoutTask?.cancel()
        fallbackTask?.cancel()
        timeoutTask = nil
        fallbackTask = nil
        let wv = self.webView
        self.webView = nil
        SharedWebViewProvider.shared.recycle(wv)
    }

    private static func stringDictionary(from value: Any?) -> [String: String]? {
        guard let dictionary = value as? [String: Any] else {
            return value as? [String: String]
        }
        return dictionary.reduce(into: [String: String]()) { result, pair in
            result[pair.key.lowercased()] = String(describing: pair.value)
        }
    }

    private static func wrapperHTML(for url: URL) -> String {
        """
        <!doctype html>
        <html>
        <head>
            <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
            <meta name="referrer" content="unsafe-url">
            <style>html, body, iframe { margin:0; width:100%; height:100%; background:#000; overflow:hidden; }</style>
        </head>
        <body>
            <iframe id="alloha_iframe" src="\(url.absoluteString)" referrerpolicy="unsafe-url" allow="autoplay; fullscreen; encrypted-media; picture-in-picture" allowfullscreen frameborder="0"></iframe>
        </body>
        </html>
        """
    }

    fileprivate static let bootstrapScript = """
    (function() {
      // Исполняем хуки только внутри cross-origin http(s) iframe плеера, чтобы верхний wrapper
      // (https://sloosh.app/) и служебные about:blank/srcdoc фреймы не затирали origin/referer и diag.
      if (window === window.top) return;
      if (!window.location || !/^https?:$/i.test(String(window.location.protocol || ''))) return;
      if (window.__neoAllohaResolverInstalled) return;
      window.__neoAllohaResolverInstalled = true;

      var capturedHeaders = {};
      var lastPayload = '';
      var lastM3u8 = '';
      var lastDiag = '';
      var lastBnsiStatus = 0;
      var sawHlsSourceAt = 0;
      var playNudgeCount = 0;
      var lastPlayNudgeAt = 0;

      function post(type, payload) {
        try {
          window.webkit.messageHandlers.allohaResolver.postMessage({ type: type, payload: payload || '', headers: capturedHeaders });
        } catch(e) {}
      }

      function reportDiag(win) {
        try {
          if (!win) return;
          var pl = win.__pl || {};
          var hlsSup = (win.Hls && typeof win.Hls.isSupported === 'function') ? (win.Hls.isSupported() ? 1 : 0) : -1;
          var fe = -1;
          try { fe = win.frameElement !== null ? 1 : 0; } catch(e) { fe = 0; }
          var errEl = win.document ? win.document.querySelector('.error_message:not(.hidden)') : null;
          var errCls = errEl ? String(errEl.className || '').replace(/\\s+/g, '.') : '';
          var summary = 'bnsi=' + lastBnsiStatus + '|step=' + (pl.step || '') + '|rsn=' + (pl.reason || '') + '|hls=' + hlsSup + '|fe=' + fe + (errCls ? '|err=' + errCls : '');
          if (summary !== lastDiag) {
            lastDiag = summary;
            post('diag', summary);
          }
        } catch(e) {}
      }

      function extractPlaylistControlFromJson(text) {
        try {
          var parsed = JSON.parse(text);
          if (!parsed) return;
          var plTokens = (Array.isArray(parsed.pnc) && parsed.pnc.length > 0)
            ? parsed.pnc
            : ((Array.isArray(parsed.pnp) && parsed.pnp.length > 0) ? parsed.pnp : null);
          if (plTokens && !capturedHeaders['x-sloosh-playlist-control']) {
            putHeader('x-sloosh-playlist-control', String(plTokens[0]));
            post('headers', '');
          }
        } catch(e) {}
      }

      function putHeader(name, value) {
        if (!name || !value) return;
        capturedHeaders[String(name).toLowerCase()] = String(value);
      }

      function captureRequestHeader(name, value, reqUrl) {
        if (!name || !value) return;
        var lower = String(name).toLowerCase();
        var urlStr = String(reqUrl || '');
        var isM3u8 = /\\.m3u8(\\?|$)/i.test(urlStr);
        if (lower === 'accepts-controls') {
          if (isM3u8) {
            putHeader('x-sloosh-playlist-control', value);
            if (!capturedHeaders['accepts-controls']) putHeader('accepts-controls', value);
          } else {
            putHeader('x-sloosh-segment-control', value);
            putHeader('accepts-controls', value);
          }
          post('headers', '');
          return;
        }
        if (lower === 'authorizations' || lower === 'authorization') {
          putHeader(lower, value);
          post('headers', '');
          return;
        }
        if (lower === 'borth' || lower === 'content-type' || lower === 'x-requested-with') {
          return;
        }
        putHeader(lower, value);
      }

      function captureWsConfigMessage(raw) {
        try {
          var msg = typeof raw === 'string' ? JSON.parse(raw) : null;
          if (msg && msg.type === 'config_update') {
            var updated = false;
            if (msg.edge_hash) {
              putHeader('accepts-controls', msg.edge_hash);
              putHeader('x-sloosh-segment-control', msg.edge_hash);
              updated = true;
            }
            if (msg.playlist_hash) {
              putHeader('x-sloosh-playlist-control', msg.playlist_hash);
              updated = true;
            }
            if (msg.ttl) putHeader('x-neo-config-ttl', String(msg.ttl));
            if (updated) post('headers', '');
          }
        } catch(e) {}
      }

      function muteAndNudgePlayback(win) {
        try {
          if (!win || !win.document) return;
          var videos = win.document.querySelectorAll('video');
          for (var i = 0; i < videos.length; i++) {
            try {
              videos[i].muted = true;
              videos[i].volume = 0;
            } catch(e) {}
          }
          var needsAuth = !capturedHeaders['x-sloosh-segment-control'] || (!capturedHeaders['authorizations'] && !capturedHeaders['authorization']);
          var nowMs = Date.now();
          if (sawHlsSourceAt > 0 && needsAuth && playNudgeCount < 3 && (nowMs - sawHlsSourceAt) >= 650 && (lastPlayNudgeAt === 0 || (nowMs - lastPlayNudgeAt) >= 1000)) {
            playNudgeCount += 1;
            lastPlayNudgeAt = nowMs;
            var playBtn = win.document.querySelector('.allplay__control--overlaid, [data-allplay="play"], .plyr__control--overlaid');
            if (playBtn && typeof playBtn.click === 'function') {
              try { playBtn.click(); } catch(e) {}
            }
            if (videos.length > 0 && videos[0].paused && typeof videos[0].play === 'function') {
              try { var p = videos[0].play(); if (p && p.catch) p.catch(function(){}); } catch(e) {}
            }
          }
        } catch(e) {}
      }

      function defaultHeaders(win) {
        try {
          var orig = (win.location && win.location.origin) ? String(win.location.origin) : '';
          if (orig && orig !== 'null' && /^https?:\\/\\//i.test(orig)) {
            putHeader('origin', orig);
            putHeader('referer', orig + '/');
          }
          putHeader('user-agent', win.navigator.userAgent);
          putHeader('accept', '*/*');
          putHeader('sec-fetch-dest', 'empty');
          putHeader('sec-fetch-mode', 'cors');
          putHeader('sec-fetch-site', 'cross-site');
        } catch(e) {}
      }

      function looksPlayable(text) {
        return typeof text === 'string' && (
          text.indexOf('hlsSource') !== -1 ||
          text.indexOf('fileList') !== -1 ||
          text.indexOf('.m3u8') !== -1 ||
          text.indexOf('.mp4') !== -1 ||
          text.indexOf('.vtt') !== -1 ||
          text.indexOf('.srt') !== -1 ||
          text.indexOf('subtitles') !== -1 ||
          text.indexOf('subtitle') !== -1
        );
      }

      function report(payload) {
        if (!looksPlayable(payload)) return;
        if (payload === lastPayload) return;
        lastPayload = payload;
        post('payload', payload);
      }

      function scan(win) {
        try {
          defaultHeaders(win);
          var chunks = [];
          if (win.location && win.location.href) chunks.push(win.location.href);
          if (win.document && win.document.documentElement) chunks.push(win.document.documentElement.outerHTML);
          var media = win.document ? win.document.querySelectorAll('video, source, track') : [];
          for (var i = 0; i < media.length; i++) chunks.push(media[i].currentSrc || media[i].src || media[i].getAttribute('src') || '');
          if (win.performance && win.performance.getEntriesByType) {
            var entries = win.performance.getEntriesByType('resource');
            for (var p = 0; p < entries.length; p++) chunks.push(entries[p].name || '');
          }
          if (win.hlsSource) {
            try { chunks.push(JSON.stringify({ hlsSource: win.hlsSource })); } catch(e) {}
          }
          try {
            var tracks = win.document ? win.document.querySelectorAll('track') : [];
            var extractedTracks = [];
            for (var t = 0; t < tracks.length; t++) {
              var tr = tracks[t];
              var src = tr.src || tr.getAttribute('src');
              if (src) {
                var label = tr.label || tr.getAttribute('label') || tr.srclang || 'Субтитры';
                extractedTracks.push({ name: label, url: src });
              }
            }
            if (extractedTracks.length > 0) {
              chunks.push(JSON.stringify({ subtitles: extractedTracks }));
            }
            if (win.playerjs_subtitle || win.pjssubtitle) {
              chunks.push(JSON.stringify({ subtitles: win.playerjs_subtitle || win.pjssubtitle }));
            }
            if (win.player && (win.player.subtitle || win.player.subtitles || win.player.tracks)) {
              chunks.push(JSON.stringify({ subtitles: win.player.subtitle || win.player.subtitles || win.player.tracks }));
            }
            if (win.alloha && (win.alloha.subtitles || win.alloha.subtitle)) {
              chunks.push(JSON.stringify({ subtitles: win.alloha.subtitles || win.alloha.subtitle }));
            }
            var scripts = win.document ? win.document.querySelectorAll('script') : [];
            for (var s = 0; s < scripts.length; s++) {
              var st = scripts[s].textContent || '';
              if (looksPlayable(st)) {
                chunks.push(st);
              }
            }
          } catch(e) {}
          report(chunks.join('\\n'));
        } catch(e) {}
      }

      function install(win) {
        try {
          if (!win || win.__neoAllohaHooksInstalled) return;
          win.__neoAllohaHooksInstalled = true;
          defaultHeaders(win);

          try {
            var _pjs = win.Playerjs;
            if (_pjs && !win.__neoPlayerjsHooked) {
              win.__neoPlayerjsHooked = true;
              win.Playerjs = function(cfg) {
                try {
                  if (cfg) {
                    if (cfg.file) report(cfg.file);
                    if (cfg.subtitle) report(JSON.stringify({ subtitles: cfg.subtitle }));
                    if (cfg.subtitles) report(JSON.stringify({ subtitles: cfg.subtitles }));
                  }
                } catch(e) {}
                return new _pjs(cfg);
              };
              win.Playerjs.prototype = _pjs.prototype;
            }
          } catch(e) {}

          var OriginalWS = win.WebSocket;
          if (OriginalWS && !win.__neoAllohaWsCtorHooked) {
            win.__neoAllohaWsCtorHooked = true;
            var PatchedWS = function(url, protocols) {
              var ws = protocols !== undefined ? new OriginalWS(url, protocols) : new OriginalWS(url);
              try {
                ws.addEventListener('message', function(event) {
                  try {
                    captureWsConfigMessage(event.data);
                    if (typeof event.data === 'string' && looksPlayable(event.data)) {
                      report(event.data);
                    }
                  } catch(e) {}
                });
              } catch(e) {}
              return ws;
            };
            PatchedWS.prototype = OriginalWS.prototype;
            for (var prop in OriginalWS) {
              if (OriginalWS.hasOwnProperty(prop)) {
                try { PatchedWS[prop] = OriginalWS[prop]; } catch(e) {}
              }
            }
            win.WebSocket = PatchedWS;
          }

          var originalOpen = win.XMLHttpRequest && win.XMLHttpRequest.prototype.open;
          var originalSetHeader = win.XMLHttpRequest && win.XMLHttpRequest.prototype.setRequestHeader;
          if (originalOpen && originalSetHeader) {
            win.XMLHttpRequest.prototype.open = function(method, requestUrl) {
              this.__neoAllohaUrl = requestUrl || '';
              this.addEventListener('load', function() {
                var responseUrl = this.responseURL || this.__neoAllohaUrl || '';
                var responseText = '';
                try { responseText = this.responseText || ''; } catch(e) {}
                if (responseUrl.indexOf('/bnsi/') !== -1) {
                  lastBnsiStatus = this.status || 0;
                  reportDiag(win);
                }
                // Перехватываем /bnsi/ и любой JSON, содержащий hlsSource (и начальные playlist-токены из pnc/pnp)
                if (responseText && (responseUrl.indexOf('/bnsi/') !== -1 || responseText.indexOf('hlsSource') !== -1)) {
                  if (!sawHlsSourceAt && responseText.indexOf('hlsSource') !== -1) sawHlsSourceAt = Date.now();
                  extractPlaylistControlFromJson(responseText);
                  report(responseText);
                } else if (looksPlayable(responseText)) {
                  report(responseText);
                }
                if (responseUrl.indexOf('master.m3u8') !== -1 && responseUrl !== lastM3u8) { lastM3u8 = responseUrl; post('payload', responseUrl); }
              });
              return originalOpen.apply(this, arguments);
            };
            win.XMLHttpRequest.prototype.setRequestHeader = function(name, value) {
              captureRequestHeader(name, value, this.__neoAllohaUrl);
              return originalSetHeader.apply(this, arguments);
            };
          }

          var originalFetch = win.fetch;
          if (originalFetch) {
            win.fetch = function(input, init) {
              try {
                var requestUrl = (typeof input === 'string') ? input : (input && input.url ? input.url : '');
                if (init && init.headers) {
                  if (typeof init.headers.forEach === 'function') init.headers.forEach(function(value, name) { captureRequestHeader(name, value, requestUrl); });
                  else for (var key in init.headers) captureRequestHeader(key, init.headers[key], requestUrl);
                }
                if (input && input.headers && typeof input.headers.forEach === 'function') input.headers.forEach(function(value, name) { captureRequestHeader(name, value, requestUrl); });
                if (looksPlayable(requestUrl)) post('payload', requestUrl);
              } catch(e) {}

              return originalFetch.apply(this, arguments).then(function(response) {
                try {
                  var responseUrl = response.url || '';
                  if (responseUrl.indexOf('/bnsi/') !== -1) {
                    lastBnsiStatus = response.status || 0;
                    reportDiag(win);
                  }
                  if (looksPlayable(responseUrl)) post('payload', responseUrl);
                  var clone = response.clone();
                  clone.text().then(function(text) {
                    if (text && text.indexOf('hlsSource') !== -1) {
                      if (!sawHlsSourceAt) sawHlsSourceAt = Date.now();
                      extractPlaylistControlFromJson(text);
                    }
                    report(text);
                  }).catch(function(){});
                } catch(e) {}
                return response;
              });
            };
          }

          var originalSend = win.WebSocket && win.WebSocket.prototype.send;
          if (originalSend) {
            win.WebSocket.prototype.send = function(data) {
              if (!this.__neoAllohaWsHooked) {
                this.__neoAllohaWsHooked = true;
                this.addEventListener('message', function(event) {
                  try {
                    captureWsConfigMessage(event.data);
                    if (typeof event.data === 'string' && looksPlayable(event.data)) {
                      report(event.data);
                    }
                  } catch(e) {}
                });
              }
              return originalSend.apply(this, arguments);
            };
          }
        } catch(e) {}
      }

      function tick() {
        install(window);
        scan(window);
        muteAndNudgePlayback(window);
        reportDiag(window);
        try {
          var frames = document.querySelectorAll('iframe');
          for (var i = 0; i < frames.length; i++) {
            try {
              install(frames[i].contentWindow);
              scan(frames[i].contentWindow);
              muteAndNudgePlayback(frames[i].contentWindow);
            } catch(e) {}
          }
        } catch(e) {}
      }

      install(window);
      scan(window);
      tick();
      setInterval(tick, 300);
      window.addEventListener('load', tick);
    })();
    """
}

@MainActor
final class SharedWebViewProvider {
    static let shared = SharedWebViewProvider()
    private var hostView: UIView?
    private var activeWebViews = NSHashTable<WKWebView>.weakObjects()

    var webView: WKWebView? {
        return activeWebViews.allObjects.first
    }

    private init() {}

    private func ensureHostView() -> UIView? {
        if let host = hostView, host.window != nil || host.superview != nil {
            return host
        }
        if let windowScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }),
           let keyWindow = windowScene.windows.first(where: \.isKeyWindow) ?? windowScene.windows.first,
           let rootView = keyWindow.rootViewController?.view {
            // Невидимый, но НЕ isHidden контейнер позади UI: на iOS 26 WebKit не усыпляет
            // таймеры, WebSocket и ManagedMediaSource-бустрап плеера, в отличие от isHidden = true.
            let host = UIView(frame: .init(x: 0, y: 0, width: 320, height: 180))
            host.isHidden = false
            host.alpha = 0.001
            host.isUserInteractionEnabled = false
            rootView.insertSubview(host, at: 0)
            self.hostView = host
            return host
        }
        return nil
    }

    func prewarm() {
        _ = ensureHostView()
    }

    /// Creates an isolated, dedicated WKWebView with its own WKUserContentController and scripts.
    func createIsolatedWebView(for handler: WKScriptMessageHandler, delegate: WKNavigationDelegate) -> WKWebView {
        let config = WKWebViewConfiguration()
        let uc = WKUserContentController()
        config.userContentController = uc
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        let prefs = WKWebpagePreferences()
        prefs.allowsContentJavaScript = true
        config.defaultWebpagePreferences = prefs

        uc.addUserScript(
            WKUserScript(
                source: AllohaRuntimeResolver.bootstrapScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
        )
        uc.add(WeakScriptMessageHandler(delegate: handler), name: "allohaResolver")

        let newWebView = WKWebView(frame: .init(x: 0, y: 0, width: 320, height: 180), configuration: config)
        newWebView.isHidden = false
        newWebView.isUserInteractionEnabled = false
        newWebView.isOpaque = false
        newWebView.backgroundColor = .clear
        newWebView.navigationDelegate = delegate

        if let host = ensureHostView() {
            host.addSubview(newWebView)
        }
        activeWebViews.add(newWebView)
        return newWebView
    }

    func recycle(_ webView: WKWebView?) {
        guard let webView else { return }
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "allohaResolver")
        webView.configuration.userContentController.removeAllUserScripts()
        webView.removeFromSuperview()
        webView.loadHTMLString("", baseURL: nil)
        activeWebViews.remove(webView)
    }

    func reset() {
        for wv in activeWebViews.allObjects {
            recycle(wv)
        }
    }
}

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var delegate: WKScriptMessageHandler?
    
    init(delegate: WKScriptMessageHandler) {
        self.delegate = delegate
        super.init()
    }
    
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}
