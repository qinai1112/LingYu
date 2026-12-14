//
//  TranslationManager.swift
//  boringNotch
//
//  Supports Apple native offline Translation (macOS 15+), optional OpenAI-compatible AI API,
//  Vision OCR from screenshots, and global selection/clipboard translation.
//

import AppKit
import AVFoundation
import Defaults
import Foundation
import ImageIO
import SwiftUI
import Vision
#if canImport(Translation)
import Translation
#endif

enum AppleTranslationPackStatus: Equatable {
    case unknown
    case installed
    case needsDownload
    case unsupported
}

struct TranslationHistoryItem: Identifiable, Codable, Equatable {
    let id: UUID
    let sourceText: String
    let translatedText: String
    let pairLabel: String
    let targetIsChinese: Bool
    let timestamp: Date
}

#if canImport(Translation)
@available(macOS 15.0, *)
@MainActor
final class AppleTranslationSessionBridge: ObservableObject {
    static let shared = AppleTranslationSessionBridge()

    @Published var notchConfiguration: TranslationSession.Configuration?
    @Published var settingsDownloadConfiguration: TranslationSession.Configuration?

    private init() {}

    func triggerNotchTranslation(source: String, target: String) {
        let src = Locale.Language(identifier: source)
        let dst = Locale.Language(identifier: target)
        if notchConfiguration == nil {
            notchConfiguration = TranslationSession.Configuration(source: src, target: dst)
        } else {
            notchConfiguration?.source = src
            notchConfiguration?.target = dst
            notchConfiguration?.invalidate()
        }
    }

    func triggerSettingsLanguageDownload() {
        let src = Locale.Language(identifier: "en-US")
        let dst = Locale.Language(identifier: "zh-Hans")
        if settingsDownloadConfiguration == nil {
            settingsDownloadConfiguration = TranslationSession.Configuration(source: src, target: dst)
        } else {
            settingsDownloadConfiguration?.source = src
            settingsDownloadConfiguration?.target = dst
            settingsDownloadConfiguration?.invalidate()
        }
    }
}
#endif

@MainActor
final class TranslationManager: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    static let shared = TranslationManager()

    @Published var sourceText: String = "" {
        didSet {
            if Defaults[.saveTranslationHistory] && Defaults[.translationLastSourceText] != sourceText {
                Defaults[.translationLastSourceText] = sourceText
            }
        }
    }
    @Published var translatedText: String = "" {
        didSet {
            if Defaults[.saveTranslationHistory] && Defaults[.translationLastTranslatedText] != translatedText {
                Defaults[.translationLastTranslatedText] = translatedText
            }
        }
    }
    @Published var isTranslating: Bool = false
    @Published var isRecognizingOCR: Bool = false
    @Published var statusMessage: String? = nil
    @Published var errorMessage: String? = nil
    @Published var resolvedPairLabel: String = "英 → 中" {
        didSet {
            if Defaults[.translationLastPairLabel] != resolvedPairLabel {
                Defaults[.translationLastPairLabel] = resolvedPairLabel
            }
        }
    }
    @Published var targetIsChinese: Bool = true {
        didSet {
            if Defaults[.translationLastTargetIsChinese] != targetIsChinese {
                Defaults[.translationLastTargetIsChinese] = targetIsChinese
            }
        }
    }
    @Published var applePackStatus: AppleTranslationPackStatus = .unknown
    @Published var isDownloadingPack: Bool = false
    @Published var isSpeaking: Bool = false
    @Published private(set) var history: [TranslationHistoryItem] = []

    /// While true, the floating notch NSPanel allows key focus for typing and won't auto-close on mouse exit.
    @Published var wantsKeyboardFocus: Bool = false

    private var debounceTask: Task<Void, Never>?
    private var aiRequestTask: Task<Void, Never>?
    private var pendingAppleRequestID: UUID?
    private var pendingAppleText: String?
    private var pendingApplePairLabel: String = "英 → 中"
    private var pendingAppleTargetIsChinese: Bool = true
    private var activeRequestID: UUID = UUID()
    private let synthesizer = AVSpeechSynthesizer()
    private let maxHistoryCount: Int = 20

    private var historyFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("boringNotch/translation_history.json")
    }

    private override init() {
        super.init()
        if Defaults[.saveTranslationHistory] {
            self.sourceText = Defaults[.translationLastSourceText]
            self.translatedText = Defaults[.translationLastTranslatedText]
            self.loadHistoryFromDisk()
        }
        self.resolvedPairLabel = Defaults[.translationLastPairLabel]
        self.targetIsChinese = Defaults[.translationLastTargetIsChinese]
        synthesizer.delegate = self
        Task {
            await refreshApplePackStatus()
        }
    }

    // MARK: - Direction & Language Detection (ZH <-> EN)

    var direction: TranslationDirection {
        get { Defaults[.translationDirection] }
        set {
            Defaults[.translationDirection] = newValue
            objectWillChange.send()
            if !sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                translateCurrentText()
            }
        }
    }

    func cycleDirection() {
        direction = direction.next
    }

    func resolveLanguagePair(for text: String) -> (source: String, target: String, label: String, targetIsZh: Bool) {
        switch direction {
        case .enToZh:
            return ("en-US", "zh-Hans", "英 → 中", true)
        case .zhToEn:
            return ("zh-Hans", "en-US", "中 → 英", false)
        case .auto:
            var cjkCount = 0
            var latinCount = 0
            for scalar in text.unicodeScalars {
                let v = scalar.value
                if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0xF900...0xFAFF).contains(v) {
                    cjkCount += 1
                } else if (0x0041...0x005A).contains(v) || (0x0061...0x007A).contains(v) {
                    latinCount += 1
                }
            }
            // If there is meaningful Chinese content, translate Chinese -> English; otherwise English -> Chinese
            if cjkCount > 0 && cjkCount * 3 >= latinCount {
                return ("zh-Hans", "en-US", "中 → 英", false)
            } else {
                return ("en-US", "zh-Hans", "英 → 中", true)
            }
        }
    }

    // MARK: - Apple Native Language Pack Status

    func refreshApplePackStatus() async {
        #if canImport(Translation)
        if #available(macOS 15.0, *) {
            let availability = LanguageAvailability()
            let enToZh = await availability.status(
                from: Locale.Language(identifier: "en-US"),
                to: Locale.Language(identifier: "zh-Hans")
            )
            let zhToEn = await availability.status(
                from: Locale.Language(identifier: "zh-Hans"),
                to: Locale.Language(identifier: "en-US")
            )
            if enToZh == .installed && zhToEn == .installed {
                applePackStatus = .installed
            } else if enToZh == .supported || zhToEn == .supported || enToZh == .installed || zhToEn == .installed {
                applePackStatus = .needsDownload
            } else {
                applePackStatus = .unsupported
            }
            return
        }
        #endif
        applePackStatus = .unsupported
    }

    func requestApplePackDownloadFromSettings() {
        #if canImport(Translation)
        if #available(macOS 15.0, *) {
            isDownloadingPack = true
            AppleTranslationSessionBridge.shared.triggerSettingsLanguageDownload()
        }
        #endif
    }

    // MARK: - Typing & Input Actions

    func handleUserTypedText(_ newText: String) {
        if sourceText != newText {
            sourceText = newText
        }
        debounceTask?.cancel()
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            aiRequestTask?.cancel()
            translatedText = ""
            errorMessage = nil
            statusMessage = nil
            isTranslating = false
            return
        }
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, !Task.isCancelled else { return }
            self.translateCurrentText()
        }
    }

    func translateCurrentText() {
        let trimmed = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            translatedText = ""
            errorMessage = nil
            statusMessage = nil
            isTranslating = false
            return
        }
        translateText(trimmed)
    }

    func pasteAndTranslate() {
        guard let str = NSPasteboard.general.string(forType: .string) else {
            statusMessage = "剪贴板里没有文字"
            return
        }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            statusMessage = "剪贴板里没有文字"
            return
        }
        translateText(trimmed, originHint: "已粘贴剪贴板")
    }

    func clearAll() {
        activeRequestID = UUID()
        pendingAppleRequestID = nil
        pendingAppleText = nil
        debounceTask?.cancel()
        aiRequestTask?.cancel()
        stopSpeaking()
        sourceText = ""
        translatedText = ""
        errorMessage = nil
        statusMessage = nil
        isTranslating = false
        isRecognizingOCR = false
    }

    func releaseKeyboardFocus(reactivateFrontmostApp: Bool = false) {
        var notchWasKey = false
        for window in NSApp.windows where window is BoringNotchSkyLightWindow || window is BoringNotchWindow {
            if window.isKeyWindow {
                notchWasKey = true
            }
            if window.firstResponder is NSTextView {
                window.makeFirstResponder(nil)
            }
        }
        if wantsKeyboardFocus {
            wantsKeyboardFocus = false
        }
        if reactivateFrontmostApp && notchWasKey {
            if let frontApp = NSWorkspace.shared.frontmostApplication,
               frontApp.bundleIdentifier != Bundle.main.bundleIdentifier {
                frontApp.activate()
            }
        }
    }

    // MARK: - Trigger 2: Global Shortcut (Selection -> Fallback Clipboard)

    func grabSelectionOrClipboardAndTranslate() async {
        // Tier 1: Try reading selected text directly via Accessibility without touching clipboard
        if let axText = await XPCHelperClient.shared.readFocusedSelectedText(), !axText.isEmpty {
            translateText(axText, originHint: "划词翻译")
            return
        }

        // Tier 2: If Accessibility is granted, synthesize Cmd+C and read the new clipboard string
        let prevChangeCount = NSPasteboard.general.changeCount
        let sentCopy = await XPCHelperClient.shared.simulateCommandC()
        if sentCopy {
            try? await Task.sleep(for: .milliseconds(150))
            if NSPasteboard.general.changeCount != prevChangeCount,
               let copied = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !copied.isEmpty {
                translateText(copied, originHint: "划词翻译")
                return
            }
        }

        // Tier 3: Fall back to whatever text is currently in the clipboard
        if let clip = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !clip.isEmpty {
            translateText(clip, originHint: "剪贴板翻译")
            return
        }

        statusMessage = "未检测到选中文字，可直接输入或复制后再试"
    }

    // MARK: - Trigger 3: Vision OCR on Screenshot / Image -> Translate

    func recognizeAndTranslateScreenshot(_ item: ScreenshotItem) async {
        await recognizeAndTranslateImage(url: item.url)
    }

    func recognizeAndTranslateImage(url: URL) async {
        debounceTask?.cancel()
        aiRequestTask?.cancel()
        errorMessage = nil
        translatedText = ""
        isRecognizingOCR = true
        statusMessage = "正在识别图片文字…"

        let recognized = await performVisionOCR(imageURL: url)
        isRecognizingOCR = false

        guard let text = recognized?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            sourceText = ""
            statusMessage = nil
            errorMessage = "未在图片中识别到文字"
            return
        }

        translateText(text, originHint: "识图翻译")
    }

    private nonisolated func performVisionOCR(imageURL: URL) async -> String? {
        await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                return nil
            }

            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = true

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try handler.perform([request])
                guard let observations = request.results, !observations.isEmpty else {
                    return nil
                }
                let lines = observations.compactMap { $0.topCandidates(1).first?.string }
                return lines.joined(separator: "\n")
            } catch {
                NSLog("❌ Vision OCR failed: \(error.localizedDescription)")
                return nil
            }
        }.value
    }

    // MARK: - Core Translation Execution

    func translateText(_ text: String, originHint: String? = nil) {
        debounceTask?.cancel()
        aiRequestTask?.cancel()

        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        sourceText = cleaned
        errorMessage = nil
        statusMessage = originHint

        guard !cleaned.isEmpty else {
            translatedText = ""
            isTranslating = false
            return
        }

        let pair = resolveLanguagePair(for: cleaned)
        resolvedPairLabel = pair.label
        targetIsChinese = pair.targetIsZh

        let reqID = UUID()
        activeRequestID = reqID
        isTranslating = true

        let engine = Defaults[.translationEngine]
        if engine == .customAI {
            aiRequestTask = Task { [weak self] in
                guard let self else { return }
                do {
                    let result = try await self.translateWithCustomAI(
                        text: cleaned,
                        sourceLang: pair.source,
                        targetLang: pair.target
                    )
                    guard !Task.isCancelled, self.activeRequestID == reqID else { return }
                    self.translatedText = result
                    self.errorMessage = nil
                    self.isTranslating = false
                    self.recordHistory(
                        source: cleaned,
                        translated: result,
                        pairLabel: pair.label,
                        targetIsChinese: pair.targetIsZh
                    )
                } catch {
                    guard !Task.isCancelled, self.activeRequestID == reqID else { return }
                    self.errorMessage = error.localizedDescription
                    self.isTranslating = false
                }
            }
        } else {
            // Apple Native offline Translation (macOS 15+)
            Task { [weak self] in
                guard let self else { return }
                await self.refreshApplePackStatus()
                guard self.activeRequestID == reqID else { return }

                switch self.applePackStatus {
                case .installed:
                    #if canImport(Translation)
                    if #available(macOS 15.0, *) {
                        self.pendingAppleRequestID = reqID
                        self.pendingAppleText = cleaned
                        self.pendingApplePairLabel = pair.label
                        self.pendingAppleTargetIsChinese = pair.targetIsZh
                        AppleTranslationSessionBridge.shared.triggerNotchTranslation(
                            source: pair.source,
                            target: pair.target
                        )
                        return
                    }
                    #endif
                    self.isTranslating = false
                    self.errorMessage = "当前系统不支持苹果原生翻译，请在设置中开启 AI 翻译接口"

                case .needsDownload:
                    self.isTranslating = false
                    self.translatedText = ""
                    self.errorMessage = "尚未下载苹果中英离线语言包"

                case .unsupported, .unknown:
                    self.isTranslating = false
                    self.translatedText = ""
                    self.errorMessage = "当前系统不支持苹果离线翻译，请在设置中开启自定义 AI 接口"
                }
            }
        }
    }

    #if canImport(Translation)
    @available(macOS 15.0, *)
    func performAppleTranslation(session: TranslationSession) async {
        guard let reqID = pendingAppleRequestID,
              reqID == activeRequestID,
              let text = pendingAppleText,
              !text.isEmpty else {
            return
        }

        let pairLabel = pendingApplePairLabel
        let isZh = pendingAppleTargetIsChinese
        pendingAppleRequestID = nil
        pendingAppleText = nil

        do {
            let response = try await session.translate(text)
            guard activeRequestID == reqID else { return }
            translatedText = response.targetText
            errorMessage = nil
            isTranslating = false
            recordHistory(
                source: text,
                translated: response.targetText,
                pairLabel: pairLabel,
                targetIsChinese: isZh
            )
        } catch {
            guard activeRequestID == reqID else { return }
            errorMessage = "翻译失败：\(error.localizedDescription)"
            isTranslating = false
            await refreshApplePackStatus()
        }
    }

    @available(macOS 15.0, *)
    func performSettingsLanguageDownload(session: TranslationSession) async {
        do {
            try await session.prepareTranslation()
        } catch {
            NSLog("⚠️ Apple Translation prepareTranslation ended: \(error.localizedDescription)")
        }
        await refreshApplePackStatus()
        isDownloadingPack = false
    }
    #endif

    // MARK: - Custom OpenAI-Compatible AI API

    func translateWithCustomAI(text: String, sourceLang: String, targetLang: String) async throws -> String {
        let baseURLRaw = Defaults[.translationAIBaseURL].trimmingCharacters(in: .whitespacesAndNewlines)
        let model = Defaults[.translationAIModel].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let apiKey = AiQuotaManager.shared.translationKey() else {
            throw TranslationAPIError.message("无法读取钥匙串，请检查授权后重试")
        }

        guard !baseURLRaw.isEmpty else {
            throw TranslationAPIError.message("请先在「设置 → 翻译」填写 API 地址")
        }
        guard !model.isEmpty else {
            throw TranslationAPIError.message("请先在「设置 → 翻译」填写模型名称")
        }

        let endpointString: String
        if baseURLRaw.hasSuffix("/chat/completions") {
            endpointString = baseURLRaw
        } else if baseURLRaw.hasSuffix("/") {
            endpointString = baseURLRaw + "chat/completions"
        } else {
            endpointString = baseURLRaw + "/chat/completions"
        }

        guard let endpointURL = URL(string: endpointString) else {
            throw TranslationAPIError.message("API 地址格式不正确")
        }

        let targetDescription = targetLang.hasPrefix("zh") ? "自然流畅的简体中文" : "自然地道的英文"
        let systemPrompt = "你是一个专业翻译助手。请将用户提供的文本准确翻译为\(targetDescription)。只输出译文结果本身，不要添加任何解释、引号或前后缀。"

        let modelLower = model.lowercased()
        let isReasoningModel = modelLower.contains("reasoner") || modelLower.hasPrefix("o1") || modelLower.hasPrefix("o3") || modelLower.contains("r1")
        var payload: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": text]
            ]
        ]
        if !isReasoningModel {
            payload["temperature"] = 0.2
        }

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        var lastData = Data()
        var lastHTTP: HTTPURLResponse?
        for attempt in 0..<2 {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw TranslationAPIError.message("网络响应异常")
            }
            lastData = data
            lastHTTP = http
            if (200...299).contains(http.statusCode) { break }
            if (http.statusCode == 429 || http.statusCode == 502 || http.statusCode == 503) && attempt == 0 {
                try? await Task.sleep(for: .milliseconds(900))
                continue
            }
            break
        }

        guard let http = lastHTTP else {
            throw TranslationAPIError.message("网络响应异常")
        }
        let data = lastData

        guard (200...299).contains(http.statusCode) else {
            if let errObj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let errDict = errObj["error"] as? [String: Any], let msg = errDict["message"] as? String {
                    throw TranslationAPIError.message("接口报错 (\(http.statusCode))：\(msg)")
                }
                if let msg = errObj["error"] as? String {
                    throw TranslationAPIError.message("接口报错 (\(http.statusCode))：\(msg)")
                }
            }
            throw TranslationAPIError.message("接口请求失败 (HTTP \(http.statusCode))")
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any],
              var content = message["content"] as? String else {
            throw TranslationAPIError.message("无法解析模型返回结果")
        }

        // Strip <think>...</think> reasoning blocks returned by reasoning models (e.g. DeepSeek-R1)
        if let range = content.range(of: #"(?s)<think>.*?</think>"#, options: .regularExpression) {
            content.removeSubrange(range)
        }
        return content.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func testCustomAIConnection() async -> Result<String, Error> {
        do {
            let output = try await translateWithCustomAI(
                text: "Hello, Mac mini!",
                sourceLang: "en-US",
                targetLang: "zh-Hans"
            )
            return .success(output)
        } catch {
            return .failure(error)
        }
    }

    // MARK: - Translation History (Recent 20)

    private func recordHistory(source: String, translated: String, pairLabel: String, targetIsChinese: Bool) {
        guard Defaults[.saveTranslationHistory] else { return }
        let trimmedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTranslated = translated.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSource.isEmpty, !trimmedTranslated.isEmpty else { return }

        history.removeAll { $0.sourceText == trimmedSource && $0.pairLabel == pairLabel }
        let entry = TranslationHistoryItem(
            id: UUID(),
            sourceText: trimmedSource,
            translatedText: trimmedTranslated,
            pairLabel: pairLabel,
            targetIsChinese: targetIsChinese,
            timestamp: Date()
        )
        history.insert(entry, at: 0)
        if history.count > maxHistoryCount {
            history = Array(history.prefix(maxHistoryCount))
        }
        saveHistoryToDisk()
    }

    func applyHistoryItem(_ item: TranslationHistoryItem) {
        debounceTask?.cancel()
        aiRequestTask?.cancel()
        stopSpeaking()
        activeRequestID = UUID()
        isTranslating = false
        isRecognizingOCR = false
        errorMessage = nil
        sourceText = item.sourceText
        translatedText = item.translatedText
        resolvedPairLabel = item.pairLabel
        targetIsChinese = item.targetIsChinese
        statusMessage = "已加载历史记录"
    }

    func deleteHistoryItem(_ item: TranslationHistoryItem) {
        history.removeAll { $0.id == item.id }
        saveHistoryToDisk()
    }

    func clearSavedTranslations() {
        clearHistory()
        Defaults.reset(.translationLastSourceText)
        Defaults.reset(.translationLastTranslatedText)
    }

    func clearHistory() {
        history.removeAll()
        saveHistoryToDisk()
    }

    func copyText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(trimmed, forType: .string)
    }

    private func loadHistoryFromDisk() {
        guard let data = try? Data(contentsOf: historyFileURL),
              let decoded = try? JSONDecoder().decode([TranslationHistoryItem].self, from: data) else {
            return
        }
        history = Array(decoded.prefix(maxHistoryCount))
    }

    private func saveHistoryToDisk() {
        let dir = historyFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(history) {
            try? data.write(to: historyFileURL, options: .atomic)
        }
    }

    // MARK: - Copy & Speech

    func copyTranslation() {
        let trimmed = translatedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(trimmed, forType: .string)
    }

    func toggleSpeakTranslation() {
        if synthesizer.isSpeaking {
            stopSpeaking()
            return
        }
        let trimmed = translatedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let utterance = AVSpeechUtterance(string: trimmed)
        utterance.voice = AVSpeechSynthesisVoice(language: targetIsChinese ? "zh-CN" : "en-US")
        isSpeaking = true
        synthesizer.speak(utterance)
    }

    func stopSpeaking() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        isSpeaking = false
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.isSpeaking = false
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.isSpeaking = false
        }
    }
}

enum TranslationAPIError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let msg): return msg
        }
    }
}
