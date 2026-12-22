//
//  CalculatorManager.swift
//  boringNotch
//
//  Instant calculator, unit converter (data, bandwidth Mbps<->MB/s, length, weight incl. 斤,
//  temperature, area, time), live/offline currency converter, radix converter, and word counter.
//

import AppKit
import Combine
import Defaults
import Foundation

struct CalculatorSecondaryResult: Identifiable, Equatable {
    let id = UUID()
    let label: String
    let value: String
    let copyValue: String
}

struct CalculatorOutput: Equatable {
    let category: String
    let primaryDisplay: String
    let primaryCopyValue: String
    let detailNote: String?
    let secondaries: [CalculatorSecondaryResult]
    let isCurrency: Bool
}

struct CalculatorHistoryItem: Identifiable, Codable, Equatable {
    let id: UUID
    let expression: String
    let result: String
    let category: String
    let timestamp: Date
}

enum CalculatorSubTab: String, CaseIterable {
    case calculate
    case history
    case timer

    var title: String {
        switch self {
        case .calculate: return "计算"
        case .history: return "历史"
        case .timer: return "计时器"
        }
    }

    var icon: String {
        switch self {
        case .calculate: return "plus.forwardslash.minus"
        case .history: return "clock.arrow.circlepath"
        case .timer: return "timer"
        }
    }
}


@MainActor
final class CalculatorManager: ObservableObject {
    static let shared = CalculatorManager()

    @Published var activeSubTab: CalculatorSubTab = .calculate {
        didSet {
            if oldValue != activeSubTab {
                if oldValue == .calculate {
                    releaseKeyboardFocus()
                } else if oldValue == .timer {
                    TimerManager.shared.releaseKeyboardFocus()
                }
            }
        }
    }

    @Published var inputText: String = "" {
        didSet {
            if Defaults[.calculatorLastInput] != inputText {
                Defaults[.calculatorLastInput] = inputText
            }
            evaluateCurrentInput()
        }
    }

    @Published var output: CalculatorOutput? = nil
    @Published var errorHint: String? = nil
    @Published var history: [CalculatorHistoryItem] = []
    @Published var ratesAreLive: Bool = false
    @Published var isRefreshingRates: Bool = false

    /// While true, the floating notch panel accepts keyboard input cleanly.
    @Published var wantsKeyboardFocus: Bool = false

    /// Rates expressed as units per 1 USD (updated daily via open.er-api.com with offline fallback).
    var usdRates: [String: Double] = [
        "USD": 1.0,
        "CNY": 7.25,
        "EUR": 0.92,
        "GBP": 0.79,
        "JPY": 154.0,
        "HKD": 7.78,
        "KRW": 1390.0,
        "TWD": 32.4,
        "CAD": 1.40,
        "AUD": 1.54,
        "SGD": 1.34
    ]

    /// Live USD → CNY exchange rate (reused by AI Quota Total Billing currency toggle).
    var usdToCnyRate: Double {
        usdRates["CNY"] ?? 7.25
    }

    let maxHistoryCount = 15

    var historyFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("boringNotch/calculator_history.json")
    }

    private init() {
        loadCachedRates()
        loadHistoryFromDisk()
        self.inputText = Defaults[.calculatorLastInput]
        evaluateCurrentInput()
    }

    // MARK: - Focus Management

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

    // MARK: - User Actions

    func handleUserTypedText(_ text: String) {
        if inputText != text {
            inputText = text
        }
    }

    func pasteAndCalculate() {
        guard let str = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !str.isEmpty else {
            return
        }
        inputText = str
    }

    func clearInput() {
        inputText = ""
        output = nil
        errorHint = nil
    }

    func copyPrimaryResult(saveToHistory: Bool = true) {
        guard let out = output else { return }
        copyText(out.primaryCopyValue)
        if saveToHistory {
            recordCurrentToHistory()
        }
    }

    func copyFullEquation() {
        guard let out = output else { return }
        let expr = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expr.isEmpty else { return }
        copyText("\(expr) = \(out.primaryDisplay)")
        recordCurrentToHistory()
    }

    func copyText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(trimmed, forType: .string)
    }

    func recordCurrentToHistory() {
        let expr = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expr.isEmpty, let out = output, out.category != "字数统计" else { return }

        history.removeAll { $0.expression == expr }
        let item = CalculatorHistoryItem(
            id: UUID(),
            expression: expr,
            result: out.primaryDisplay,
            category: out.category,
            timestamp: Date()
        )
        history.insert(item, at: 0)
        if history.count > maxHistoryCount {
            history = Array(history.prefix(maxHistoryCount))
        }
        saveHistoryToDisk()
    }

    func applyHistoryItem(_ item: CalculatorHistoryItem) {
        inputText = item.expression
    }

    func deleteHistoryItem(_ item: CalculatorHistoryItem) {
        history.removeAll { $0.id == item.id }
        saveHistoryToDisk()
    }

    func clearHistory() {
        history.removeAll()
        saveHistoryToDisk()
    }

    // MARK: - Live Exchange Rates (Free, No API Key, Cached 12h)

    func refreshRatesIfStale(force: Bool = false) async {
        let lastTs = Defaults[.calculatorCachedRatesDate]
        let age = Date().timeIntervalSince1970 - lastTs
        if !force && ratesAreLive && age < 12 * 3600 {
            return
        }
        guard !isRefreshingRates else { return }
        isRefreshingRates = true
        defer { isRefreshingRates = false }

        guard let url = URL(string: "https://open.er-api.com/v6/latest/USD") else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rates = json["rates"] as? [String: Double],
                  rates["CNY"] != nil else {
                return
            }
            var filtered: [String: Double] = ["USD": 1.0]
            for code in Self.supportedCurrencyCodes {
                if let val = rates[code], val > 0 {
                    filtered[code] = val
                }
            }
            usdRates = filtered
            ratesAreLive = true

            if let encoded = try? JSONEncoder().encode(filtered),
               let jsonString = String(data: encoded, encoding: .utf8) {
                Defaults[.calculatorCachedRatesJSON] = jsonString
                Defaults[.calculatorCachedRatesDate] = Date().timeIntervalSince1970
            }
            evaluateCurrentInput()
        } catch {
            // Silently keep cached or built-in offline rates
        }
    }

    func loadCachedRates() {
        let raw = Defaults[.calculatorCachedRatesJSON]
        guard !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: Double].self, from: data),
              decoded["CNY"] != nil else {
            return
        }
        for (k, v) in decoded where v > 0 {
            usdRates[k] = v
        }
        ratesAreLive = true
    }

    // MARK: - Master Evaluation Pipeline

    func evaluateCurrentInput() {
        let raw = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            output = nil
            errorHint = nil
            return
        }

        let normalized = Self.normalizeExpression(raw)

        // 1. Radix conversion (0xFF, 0b1010, "255 to hex")
        if let radixOut = evaluateRadix(normalized) {
            output = radixOut
            errorHint = nil
            return
        }

        // 2. Currency conversion ("100 usd", "$99", "5000 日元 to cny")
        if let currencyOut = evaluateCurrency(normalized) {
            output = currencyOut
            errorHint = nil
            Task { [weak self] in
                await self?.refreshRatesIfStale(force: false)
            }
            return
        }

        // 3. Unit conversion ("500mb", "1000 mbps", "27 英寸", "1.5 kg", "37.5c")
        if let unitOut = evaluateUnitConversion(normalized) {
            output = unitOut
            errorHint = nil
            return
        }

        // 4. Pure math expression ("2999 - 15%", "(120+80)*0.85", "sqrt(144)", "2^10")
        let mathResult = evaluateMath(normalized)
        switch mathResult {
        case .success(let value):
            output = formatMathOutput(value: value)
            errorHint = nil
            return
        case .divideByZero:
            output = nil
            errorHint = "除数不能为 0"
            return
        case .notMath:
            break
        }

        // 5. General text -> instant word & character count
        output = evaluateWordCount(raw)
        errorHint = nil
    }

}
