import AppKit
import Defaults
import SwiftUI
import WebKit

// MARK: - Native In-App WKWebView Login Sheet for Gemini App (Desktop / Web Shared Quota)

struct GeminiWebLoginSheet: View {
    let onCapturedCookie: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var statusText: String = "请登录与 Gemini 桌面端一致的 Google 账号，登录成功后将自动读取额度"
    @State private var isChecking: Bool = false
    @State private var triggerManualCheck: Int = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                AiProviderIconView(provider: .geminiWeb, size: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text("登录 Gemini Google 账号")
                        .font(.headline)
                    Text(statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button("我已登录，立即读取") {
                    triggerManualCheck += 1
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isChecking)

                Button("取消") {
                    dismiss()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            GeminiWebViewRepresentable(
                triggerManualCheck: triggerManualCheck,
                onStatus: { msg in statusText = msg },
                onCookieReady: { cookieHeader in
                    onCapturedCookie(cookieHeader)
                    dismiss()
                }
            )
            .frame(minWidth: 540, minHeight: 580)
        }
        .frame(width: 560, height: 640)
    }
}

struct GeminiWebViewRepresentable: NSViewRepresentable {
    let triggerManualCheck: Int
    let onStatus: (String) -> Void
    let onCookieReady: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onStatus: onStatus, onCookieReady: onCookieReady)
    }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        let wv = WKWebView(frame: .zero, configuration: cfg)
        // Standard Safari UA ensures Google Sign-In works reliably inside WKWebView
        wv.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
        wv.navigationDelegate = context.coordinator
        context.coordinator.attach(webView: wv)
        if let url = URL(string: "https://gemini.google.com/usage") {
            wv.load(URLRequest(url: url))
        }
        return wv
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        if triggerManualCheck != context.coordinator.lastManualCheck {
            context.coordinator.lastManualCheck = triggerManualCheck
            context.coordinator.inspectCookies(force: true)
        }
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        coordinator.stopPolling()
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let onStatus: (String) -> Void
        let onCookieReady: (String) -> Void
        var lastManualCheck: Int = 0

        private weak var webView: WKWebView?
        private var pollTimer: Timer?
        private var finished = false

        init(onStatus: @escaping (String) -> Void, onCookieReady: @escaping (String) -> Void) {
            self.onStatus = onStatus
            self.onCookieReady = onCookieReady
        }

        func attach(webView: WKWebView) {
            self.webView = webView
            pollTimer?.invalidate()
            pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                self?.inspectCookies(force: false)
            }
        }

        func stopPolling() {
            pollTimer?.invalidate()
            pollTimer = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            inspectCookies(force: false)
        }

        func inspectCookies(force: Bool) {
            guard !finished, let wv = webView else { return }
            let host = wv.url?.host?.lowercased() ?? ""
            if !force && !host.contains("gemini.google.com") {
                return
            }

            wv.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                guard let self, !self.finished else { return }
                let googleCookies = cookies.filter { c in
                    let d = c.domain.lowercased()
                    return d == "google.com" || d.hasSuffix(".google.com") || d == "gemini.google.com"
                }
                var map: [String: String] = [:]
                for c in googleCookies {
                    if map[c.name] == nil || c.domain.lowercased().contains("gemini.google.com") {
                        map[c.name] = c.value
                    }
                }
                let hasPsid = (map["__Secure-1PSID"]?.isEmpty == false)
                let hasSid = (map["SID"]?.isEmpty == false) || (map["__Secure-3PSID"]?.isEmpty == false)
                guard hasPsid && hasSid else {
                    if force {
                        DispatchQueue.main.async {
                            self.onStatus("尚未检测到登录态，请先完成 Google 账号登录")
                        }
                    }
                    return
                }
                let header = map.keys.sorted().compactMap { k -> String? in
                    guard let v = map[k], !v.isEmpty else { return nil }
                    return "\(k)=\(v)"
                }.joined(separator: "; ")

                self.finished = true
                DispatchQueue.main.async {
                    self.stopPolling()
                    self.onStatus("已获取登录态，正在读取配额…")
                    self.onCookieReady(header)
                }
            }
        }
    }
}
