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

    @Published private(set) var output: CalculatorOutput? = nil
    @Published private(set) var errorHint: String? = nil
    @Published private(set) var history: [CalculatorHistoryItem] = []
    @Published private(set) var ratesAreLive: Bool = false
    @Published private(set) var isRefreshingRates: Bool = false

    /// While true, the floating notch panel accepts keyboard input cleanly.
    @Published var wantsKeyboardFocus: Bool = false

    /// Rates expressed as units per 1 USD (updated daily via open.er-api.com with offline fallback).
    private var usdRates: [String: Double] = [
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

    private let maxHistoryCount = 15

    private var historyFileURL: URL {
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

    private func loadCachedRates() {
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

    // MARK: - Normalization

    private static func normalizeExpression(_ input: String) -> String {
        var s = input
        let replacements: [(String, String)] = [
            ("×", "*"), ("✕", "*"), ("✖", "*"), ("＊", "*"),
            ("÷", "/"), ("／", "/"),
            ("＋", "+"), ("－", "-"), ("—", "-"), ("–", "-"),
            ("（", "("), ("）", ")"),
            ("％", "%"), ("＾", "^"),
            ("，", ","), ("。", "."),
            ("　", " ")
        ]
        for (from, to) in replacements {
            s = s.replacingOccurrences(of: from, with: to)
        }
        // Strip commas used inside numbers (e.g. "1,280.5")
        if let regex = try? NSRegularExpression(pattern: #"(?<=\d),(?=\d)"#) {
            let range = NSRange(s.startIndex..., in: s)
            s = regex.stringByReplacingMatches(in: s, range: range, withTemplate: "")
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 1. Radix Converter

    private func evaluateRadix(_ text: String) -> CalculatorOutput? {
        let lower = text.lowercased().trimmingCharacters(in: .whitespaces)

        if lower.hasPrefix("0x"), let val = Int64(lower.dropFirst(2), radix: 16) {
            let dec = formatNumber(Double(val))
            let bin = "0b" + String(val, radix: 2)
            let oct = "0o" + String(val, radix: 8)
            return CalculatorOutput(
                category: "进制转换",
                primaryDisplay: dec,
                primaryCopyValue: "\(val)",
                detailNote: "十六进制 → 十进制",
                secondaries: [
                    CalculatorSecondaryResult(label: "二进制", value: bin, copyValue: bin),
                    CalculatorSecondaryResult(label: "八进制", value: oct, copyValue: oct)
                ],
                isCurrency: false
            )
        }

        if lower.hasPrefix("0b"), let val = Int64(lower.dropFirst(2), radix: 2) {
            let dec = formatNumber(Double(val))
            let hex = "0x" + String(val, radix: 16).uppercased()
            return CalculatorOutput(
                category: "进制转换",
                primaryDisplay: dec,
                primaryCopyValue: "\(val)",
                detailNote: "二进制 → 十进制",
                secondaries: [
                    CalculatorSecondaryResult(label: "十六进制", value: hex, copyValue: hex)
                ],
                isCurrency: false
            )
        }

        let targetPatterns: [(String, Int, String, String)] = [
            ("hex", 16, "0x", "十六进制"),
            ("十六进制", 16, "0x", "十六进制"),
            ("bin", 2, "0b", "二进制"),
            ("二进制", 2, "0b", "二进制"),
            ("oct", 8, "0o", "八进制"),
            ("八进制", 8, "0o", "八进制")
        ]
        if let (lhs, rhs) = splitConversionArrow(lower) {
            if let (_, base, prefix, name) = targetPatterns.first(where: { $0.0 == rhs }),
               case .success(let num) = evaluateMath(lhs),
               num.isFinite, abs(num) < Double(Int64.max / 2) {
                let intVal = Int64(num.rounded())
                let converted = prefix + String(intVal, radix: base).uppercased()
                return CalculatorOutput(
                    category: "进制转换",
                    primaryDisplay: converted,
                    primaryCopyValue: converted,
                    detailNote: "十进制 \(intVal) → \(name)",
                    secondaries: [
                        CalculatorSecondaryResult(label: "十六进制", value: "0x" + String(intVal, radix: 16).uppercased(), copyValue: "0x" + String(intVal, radix: 16).uppercased()),
                        CalculatorSecondaryResult(label: "二进制", value: "0b" + String(intVal, radix: 2), copyValue: "0b" + String(intVal, radix: 2))
                    ].filter { $0.value != converted },
                    isCurrency: false
                )
            }
        }
        return nil
    }

    // MARK: - 2. Currency Converter

    private static let supportedCurrencyCodes = ["CNY", "USD", "EUR", "GBP", "JPY", "HKD", "KRW", "TWD", "CAD", "AUD", "SGD"]

    private static let currencyMeta: [String: (symbol: String, name: String)] = [
        "CNY": ("¥", "人民币"),
        "USD": ("$", "美元"),
        "EUR": ("€", "欧元"),
        "GBP": ("£", "英镑"),
        "JPY": ("¥", "日元"),
        "HKD": ("HK$", "港币"),
        "KRW": ("₩", "韩元"),
        "TWD": ("NT$", "新台币"),
        "CAD": ("CA$", "加元"),
        "AUD": ("A$", "澳元"),
        "SGD": ("S$", "新币")
    ]

    private static let currencyAliases: [String: String] = [
        "cny": "CNY", "rmb": "CNY", "¥": "CNY", "￥": "CNY", "人民币": "CNY", "元": "CNY", "块": "CNY",
        "usd": "USD", "$": "USD", "美元": "USD", "美金": "USD", "刀": "USD",
        "eur": "EUR", "€": "EUR", "欧元": "EUR",
        "gbp": "GBP", "£": "GBP", "英镑": "GBP",
        "jpy": "JPY", "日元": "JPY", "円": "JPY",
        "hkd": "HKD", "hk$": "HKD", "港币": "HKD", "港元": "HKD",
        "krw": "KRW", "₩": "KRW", "韩元": "KRW",
        "twd": "TWD", "nt$": "TWD", "新台币": "TWD", "台币": "TWD",
        "cad": "CAD", "ca$": "CAD", "加元": "CAD", "加币": "CAD",
        "aud": "AUD", "a$": "AUD", "澳元": "AUD", "澳币": "AUD",
        "sgd": "SGD", "s$": "SGD", "新币": "SGD", "新加坡元": "SGD"
    ]

    private func evaluateCurrency(_ text: String) -> CalculatorOutput? {
        let lower = text.lowercased().trimmingCharacters(in: .whitespaces)
        var sourcePart = lower
        var explicitTargetCode: String? = nil

        if let (lhs, rhs) = splitConversionArrow(lower),
           let targetCode = Self.currencyAliases[rhs] {
            sourcePart = lhs
            explicitTargetCode = targetCode
        }

        // Handle leading currency symbol like "$100" or "¥299"
        var amount: Double?
        var sourceCode: String?

        let prefixSymbols: [(String, String)] = [("hk$", "HKD"), ("nt$", "TWD"), ("ca$", "CAD"), ("a$", "AUD"), ("s$", "SGD"), ("$", "USD"), ("¥", "CNY"), ("￥", "CNY"), ("€", "EUR"), ("£", "GBP"), ("₩", "KRW")]
        for (sym, code) in prefixSymbols {
            if sourcePart.hasPrefix(sym) {
                let expr = String(sourcePart.dropFirst(sym.count)).trimmingCharacters(in: .whitespaces)
                if !expr.isEmpty, case .success(let val) = evaluateMath(expr) {
                    amount = val
                    sourceCode = code
                    break
                }
            }
        }

        // Handle trailing currency alias like "100 usd" or "(50+20) 美元"
        if amount == nil {
            let sortedAliases = Self.currencyAliases.keys.sorted { $0.count > $1.count }
            for alias in sortedAliases {
                if sourcePart.hasSuffix(alias) {
                    let expr = String(sourcePart.dropLast(alias.count)).trimmingCharacters(in: .whitespaces)
                    guard !expr.isEmpty else { continue }
                    // Prevent matching random words ending in ASCII letters
                    if let lastChar = expr.last, lastChar.isLetter && alias.first?.isASCII == true {
                        continue
                    }
                    if case .success(let val) = evaluateMath(expr) {
                        amount = val
                        sourceCode = Self.currencyAliases[alias]
                        break
                    }
                }
            }
        }

        guard let amt = amount, let src = sourceCode, let srcRate = usdRates[src], srcRate > 0 else {
            return nil
        }

        let targetCodes: [String]
        if let explicit = explicitTargetCode {
            targetCodes = [explicit] + (explicit == "CNY" ? ["USD", "EUR"] : ["CNY", "USD"]).filter { $0 != src && $0 != explicit }
        } else if src == "CNY" {
            targetCodes = ["USD", "EUR", "JPY", "HKD"]
        } else {
            targetCodes = ["CNY", "USD", "EUR", "HKD"].filter { $0 != src }
        }

        guard let primaryTarget = targetCodes.first, let primaryRate = usdRates[primaryTarget] else {
            return nil
        }

        let usdAmount = amt / srcRate
        let primaryValue = usdAmount * primaryRate
        let primaryMeta = Self.currencyMeta[primaryTarget] ?? ("", primaryTarget)
        let primaryFormatted = formatCurrency(primaryValue, code: primaryTarget)
        let primaryRaw = formatRawNumber(primaryValue, maxDecimals: (primaryTarget == "JPY" || primaryTarget == "KRW") ? 0 : 2)

        let secondaries: [CalculatorSecondaryResult] = targetCodes.dropFirst().prefix(3).compactMap { code in
            guard let r = usdRates[code] else { return nil }
            let val = usdAmount * r
            let meta = Self.currencyMeta[code] ?? ("", code)
            let formatted = formatCurrency(val, code: code)
            let raw = formatRawNumber(val, maxDecimals: (code == "JPY" || code == "KRW") ? 0 : 2)
            return CalculatorSecondaryResult(label: meta.name, value: formatted, copyValue: raw)
        }

        let srcMeta = Self.currencyMeta[src] ?? ("", src)
        let rateStr = formatNumber(primaryRate / srcRate, maxDecimals: 4)
        let note = "1 \(srcMeta.name) ≈ \(rateStr) \(primaryMeta.name) · \(ratesAreLive ? "实时汇率" : "离线参考")"

        return CalculatorOutput(
            category: "汇率换算",
            primaryDisplay: primaryFormatted,
            primaryCopyValue: primaryRaw,
            detailNote: note,
            secondaries: secondaries,
            isCurrency: true
        )
    }

    // MARK: - 3. Physical & Digital Unit Converter

    private enum UnitCategory: String {
        case data = "存储换算"
        case bandwidth = "网速换算"
        case speed = "速度换算"
        case length = "长度换算"
        case weight = "重量换算"
        case temperature = "温度换算"
        case area = "面积换算"
        case time = "时间换算"
    }

    private struct UnitDef {
        let id: String
        let category: UnitCategory
        let displayUnit: String
        let label: String
        let toBaseFactor: Double // Ignored for temperature
        let aliases: [String]
    }

    private static let allUnits: [UnitDef] = [
        // Data storage (base: Bytes, binary 1024)
        UnitDef(id: "b", category: .data, displayUnit: "B", label: "字节", toBaseFactor: 1, aliases: ["b", "byte", "bytes", "字节"]),
        UnitDef(id: "kb", category: .data, displayUnit: "KB", label: "KB", toBaseFactor: 1024, aliases: ["kb", "kib"]),
        UnitDef(id: "mb", category: .data, displayUnit: "MB", label: "MB", toBaseFactor: 1024 * 1024, aliases: ["mb", "mib"]),
        UnitDef(id: "gb", category: .data, displayUnit: "GB", label: "GB", toBaseFactor: 1024 * 1024 * 1024, aliases: ["gb", "gib"]),
        UnitDef(id: "tb", category: .data, displayUnit: "TB", label: "TB", toBaseFactor: 1024 * 1024 * 1024 * 1024, aliases: ["tb", "tib"]),
        UnitDef(id: "pb", category: .data, displayUnit: "PB", label: "PB", toBaseFactor: 1024 * 1024 * 1024 * 1024 * 1024, aliases: ["pb", "pib"]),

        // Bandwidth / download speed (base: bits per second)
        UnitDef(id: "kbps", category: .bandwidth, displayUnit: "Kbps", label: "Kbps", toBaseFactor: 1_000, aliases: ["kbps", "kbit/s"]),
        UnitDef(id: "mbps", category: .bandwidth, displayUnit: "Mbps", label: "宽带 Mbps", toBaseFactor: 1_000_000, aliases: ["mbps", "mbit/s", "兆宽带", "兆"]),
        UnitDef(id: "gbps", category: .bandwidth, displayUnit: "Gbps", label: "Gbps", toBaseFactor: 1_000_000_000, aliases: ["gbps", "gbit/s"]),
        UnitDef(id: "kbs", category: .bandwidth, displayUnit: "KB/s", label: "下载 KB/s", toBaseFactor: 8_000, aliases: ["kb/s", "kbs"]),
        UnitDef(id: "mbs", category: .bandwidth, displayUnit: "MB/s", label: "下载 MB/s", toBaseFactor: 8_000_000, aliases: ["mb/s", "mbs"]),
        UnitDef(id: "gbs", category: .bandwidth, displayUnit: "GB/s", label: "下载 GB/s", toBaseFactor: 8_000_000_000, aliases: ["gb/s", "gbs"]),

        // Travel speed (base: m/s)
        UnitDef(id: "ms_spd", category: .speed, displayUnit: "m/s", label: "米/秒", toBaseFactor: 1, aliases: ["m/s", "米/秒"]),
        UnitDef(id: "kmh", category: .speed, displayUnit: "km/h", label: "公里/时", toBaseFactor: 1.0 / 3.6, aliases: ["km/h", "kmh", "kph", "公里/小时", "迈"]),
        UnitDef(id: "mph", category: .speed, displayUnit: "mph", label: "英里/时", toBaseFactor: 0.44704, aliases: ["mph", "英里/小时"]),

        // Length (base: meter)
        UnitDef(id: "mm", category: .length, displayUnit: "mm", label: "毫米", toBaseFactor: 0.001, aliases: ["mm", "毫米"]),
        UnitDef(id: "cm", category: .length, displayUnit: "cm", label: "厘米", toBaseFactor: 0.01, aliases: ["cm", "厘米", "公分"]),
        UnitDef(id: "m", category: .length, displayUnit: "m", label: "米", toBaseFactor: 1.0, aliases: ["m", "meter", "meters", "米"]),
        UnitDef(id: "km", category: .length, displayUnit: "km", label: "公里", toBaseFactor: 1000.0, aliases: ["km", "公里", "千米"]),
        UnitDef(id: "inch", category: .length, displayUnit: "in", label: "英寸", toBaseFactor: 0.0254, aliases: ["in", "inch", "inches", "英寸", "寸"]),
        UnitDef(id: "ft", category: .length, displayUnit: "ft", label: "英尺", toBaseFactor: 0.3048, aliases: ["ft", "foot", "feet", "英尺"]),
        UnitDef(id: "yd", category: .length, displayUnit: "yd", label: "码", toBaseFactor: 0.9144, aliases: ["yd", "yard", "yards", "码"]),
        UnitDef(id: "mi", category: .length, displayUnit: "mi", label: "英里", toBaseFactor: 1609.344, aliases: ["mi", "mile", "miles", "英里"]),

        // Weight (base: gram)
        UnitDef(id: "mg", category: .weight, displayUnit: "mg", label: "毫克", toBaseFactor: 0.001, aliases: ["mg", "毫克"]),
        UnitDef(id: "g", category: .weight, displayUnit: "g", label: "克", toBaseFactor: 1.0, aliases: ["g", "gram", "grams", "克"]),
        UnitDef(id: "kg", category: .weight, displayUnit: "kg", label: "千克", toBaseFactor: 1000.0, aliases: ["kg", "千克", "公斤"]),
        UnitDef(id: "jin", category: .weight, displayUnit: "斤", label: "市斤", toBaseFactor: 500.0, aliases: ["斤", "市斤"]),
        UnitDef(id: "liang", category: .weight, displayUnit: "两", label: "两", toBaseFactor: 50.0, aliases: ["两"]),
        UnitDef(id: "oz", category: .weight, displayUnit: "oz", label: "盎司", toBaseFactor: 28.349523125, aliases: ["oz", "ounce", "盎司"]),
        UnitDef(id: "lb", category: .weight, displayUnit: "lb", label: "磅", toBaseFactor: 453.59237, aliases: ["lb", "lbs", "pound", "磅"]),
        UnitDef(id: "t", category: .weight, displayUnit: "t", label: "吨", toBaseFactor: 1_000_000.0, aliases: ["t", "ton", "tons", "吨"]),

        // Temperature
        UnitDef(id: "c", category: .temperature, displayUnit: "°C", label: "摄氏度", toBaseFactor: 1, aliases: ["c", "°c", "℃", "摄氏度", "度"]),
        UnitDef(id: "f", category: .temperature, displayUnit: "°F", label: "华氏度", toBaseFactor: 1, aliases: ["f", "°f", "℉", "华氏度"]),
        UnitDef(id: "k", category: .temperature, displayUnit: "K", label: "开尔文", toBaseFactor: 1, aliases: ["k", "kelvin", "开尔文"]),

        // Area (base: m²)
        UnitDef(id: "cm2", category: .area, displayUnit: "cm²", label: "平方厘米", toBaseFactor: 0.0001, aliases: ["cm2", "cm²", "平方厘米"]),
        UnitDef(id: "m2", category: .area, displayUnit: "m²", label: "平米", toBaseFactor: 1.0, aliases: ["m2", "m²", "㎡", "平米", "平方米"]),
        UnitDef(id: "km2", category: .area, displayUnit: "km²", label: "平方公里", toBaseFactor: 1_000_000.0, aliases: ["km2", "km²", "平方公里", "平方千米"]),
        UnitDef(id: "ft2", category: .area, displayUnit: "ft²", label: "平方英尺", toBaseFactor: 0.09290304, aliases: ["ft2", "ft²", "sqft", "平方英尺"]),
        UnitDef(id: "mu", category: .area, displayUnit: "亩", label: "亩", toBaseFactor: 666.6666667, aliases: ["亩"]),
        UnitDef(id: "ha", category: .area, displayUnit: "公顷", label: "公顷", toBaseFactor: 10_000.0, aliases: ["ha", "公顷"]),

        // Time (base: second)
        UnitDef(id: "ms", category: .time, displayUnit: "ms", label: "毫秒", toBaseFactor: 0.001, aliases: ["ms", "毫秒"]),
        UnitDef(id: "s", category: .time, displayUnit: "秒", label: "秒", toBaseFactor: 1.0, aliases: ["s", "sec", "secs", "second", "seconds", "秒"]),
        UnitDef(id: "min", category: .time, displayUnit: "分钟", label: "分钟", toBaseFactor: 60.0, aliases: ["min", "mins", "minute", "minutes", "分钟", "分"]),
        UnitDef(id: "h", category: .time, displayUnit: "小时", label: "小时", toBaseFactor: 3600.0, aliases: ["h", "hr", "hrs", "hour", "hours", "小时", "时"]),
        UnitDef(id: "d", category: .time, displayUnit: "天", label: "天", toBaseFactor: 86400.0, aliases: ["d", "day", "days", "天"]),
        UnitDef(id: "w", category: .time, displayUnit: "周", label: "周", toBaseFactor: 604800.0, aliases: ["w", "week", "weeks", "周", "星期"])
    ]

    private static let unitLookup: [(alias: String, def: UnitDef)] = {
        var pairs: [(String, UnitDef)] = []
        for def in allUnits {
            for alias in def.aliases {
                pairs.append((alias.lowercased(), def))
            }
        }
        return pairs.sorted { $0.0.count > $1.0.count }
    }()

    private func evaluateUnitConversion(_ text: String) -> CalculatorOutput? {
        let lower = text.lowercased().trimmingCharacters(in: .whitespaces)
        var sourcePart = lower
        var explicitTargetDef: UnitDef? = nil

        if let (lhs, rhs) = splitConversionArrow(lower) {
            if let foundTarget = Self.unitLookup.first(where: { $0.alias == rhs })?.def {
                sourcePart = lhs
                explicitTargetDef = foundTarget
            }
        }

        // Match trailing unit on sourcePart
        var matchedValue: Double?
        var sourceDef: UnitDef?

        for (alias, def) in Self.unitLookup {
            if sourcePart.hasSuffix(alias) {
                let expr = String(sourcePart.dropLast(alias.count)).trimmingCharacters(in: .whitespaces)
                guard !expr.isEmpty else { continue }
                if let lastChar = expr.last, lastChar.isLetter && alias.first?.isASCII == true {
                    continue
                }
                // Avoid mis-parsing pure scientific notation like "1e5"
                if case .success(let val) = evaluateMath(expr) {
                    matchedValue = val
                    sourceDef = def
                    break
                }
            }
        }

        guard let value = matchedValue, let src = sourceDef else {
            return nil
        }

        // If explicit target specified, verify compatible category
        if let target = explicitTargetDef, target.category != src.category {
            return nil
        }

        let targetList: [UnitDef]
        if let explicit = explicitTargetDef {
            let defaults = defaultTargetUnitIDs(for: src, value: value).compactMap { id in
                Self.allUnits.first { $0.id == id }
            }
            targetList = [explicit] + defaults.filter { $0.id != explicit.id && $0.id != src.id }
        } else {
            targetList = defaultTargetUnitIDs(for: src, value: value).compactMap { id in
                Self.allUnits.first { $0.id == id }
            }
        }

        guard let primaryTarget = targetList.first else { return nil }

        let primaryVal = convertValue(value, from: src, to: primaryTarget)
        let primaryNumStr = formatNumber(primaryVal, maxDecimals: 4)
        let primaryDisplay = "\(primaryNumStr) \(primaryTarget.displayUnit)"
        let primaryCopy = formatRawNumber(primaryVal, maxDecimals: 4)

        let secondaries: [CalculatorSecondaryResult] = targetList.dropFirst().prefix(3).map { dst in
            let v = convertValue(value, from: src, to: dst)
            let formatted = "\(formatNumber(v, maxDecimals: 4)) \(dst.displayUnit)"
            return CalculatorSecondaryResult(label: dst.label, value: formatted, copyValue: formatRawNumber(v, maxDecimals: 4))
        }

        let note = "\(formatNumber(value, maxDecimals: 4)) \(src.displayUnit) → \(primaryTarget.label)"
        return CalculatorOutput(
            category: src.category.rawValue,
            primaryDisplay: primaryDisplay,
            primaryCopyValue: primaryCopy,
            detailNote: note,
            secondaries: secondaries,
            isCurrency: false
        )
    }

    private func convertValue(_ value: Double, from src: UnitDef, to dst: UnitDef) -> Double {
        if src.category == .temperature {
            let celsius: Double
            switch src.id {
            case "c": celsius = value
            case "f": celsius = (value - 32.0) * 5.0 / 9.0
            case "k": celsius = value - 273.15
            default: celsius = value
            }
            switch dst.id {
            case "c": return celsius
            case "f": return celsius * 9.0 / 5.0 + 32.0
            case "k": return celsius + 273.15
            default: return celsius
            }
        }
        return value * src.toBaseFactor / dst.toBaseFactor
    }

    private func defaultTargetUnitIDs(for src: UnitDef, value: Double) -> [String] {
        switch src.id {
        case "b": return ["kb", "mb", "gb"]
        case "kb": return ["mb", "gb", "b"]
        case "mb": return ["gb", "kb", "tb"]
        case "gb": return value >= 1024 ? ["tb", "mb", "kb"] : ["mb", "tb", "kb"]
        case "tb": return ["gb", "mb", "pb"]
        case "pb": return ["tb", "gb"]

        case "kbps": return ["kbs", "mbps", "mbs"]
        case "mbps": return ["mbs", "gbps", "kbs"]
        case "gbps": return ["mbs", "mbps", "gbs"]
        case "kbs": return ["mbps", "mbs", "kbps"]
        case "mbs": return ["mbps", "gbps", "kbs"]
        case "gbs": return ["gbps", "mbs", "mbps"]

        case "kmh": return ["ms_spd", "mph"]
        case "ms_spd": return ["kmh", "mph"]
        case "mph": return ["kmh", "ms_spd"]

        case "mm": return ["cm", "inch", "m"]
        case "cm": return ["inch", "m", "mm"]
        case "m": return ["cm", "ft", "km"]
        case "km": return ["mi", "m", "ft"]
        case "inch": return ["cm", "mm", "m"]
        case "ft": return ["m", "cm", "inch"]
        case "yd": return ["m", "ft", "cm"]
        case "mi": return ["km", "m", "ft"]

        case "mg": return ["g", "kg"]
        case "g": return ["kg", "jin", "oz"]
        case "kg": return ["jin", "lb", "g"]
        case "jin": return ["kg", "g", "lb"]
        case "liang": return ["g", "jin", "kg"]
        case "oz": return ["g", "lb", "kg"]
        case "lb": return ["kg", "jin", "g"]
        case "t": return ["kg", "jin", "lb"]

        case "c": return ["f", "k"]
        case "f": return ["c", "k"]
        case "k": return ["c", "f"]

        case "cm2": return ["m2", "ft2"]
        case "m2": return ["ft2", "mu", "ha"]
        case "km2": return ["ha", "mu", "m2"]
        case "ft2": return ["m2", "cm2"]
        case "mu": return ["m2", "ha", "ft2"]
        case "ha": return ["mu", "m2", "km2"]

        case "ms": return ["s", "min"]
        case "s": return value >= 3600 ? ["h", "min", "ms"] : ["min", "h", "ms"]
        case "min": return ["h", "s", "d"]
        case "h": return ["min", "s", "d"]
        case "d": return ["h", "min", "w"]
        case "w": return ["d", "h", "min"]
        default: return []
        }
    }

    private func splitConversionArrow(_ lower: String) -> (lhs: String, rhs: String)? {
        let separators = [" -> ", " to ", " in ", " 转 ", " 换算 ", " = ", "->", "转", "换算"]
        for sep in separators {
            if let range = lower.range(of: sep) {
                let lhs = String(lower[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                let rhs = String(lower[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                if !lhs.isEmpty && !rhs.isEmpty {
                    return (lhs, rhs)
                }
            }
        }
        return nil
    }

    // MARK: - 4. Safe Recursive-Descent Math Expression Engine

    private enum MathEvalResult {
        case success(Double)
        case divideByZero
        case notMath
    }

    private func evaluateMath(_ text: String) -> MathEvalResult {
        var expr = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expr.isEmpty else { return .notMath }

        // Support "15% of 2999" and "2999 的 15%"
        if let ofRange = expr.lowercased().range(of: " of ") {
            let lhs = String(expr[..<ofRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            let rhs = String(expr[ofRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            if !lhs.isEmpty && !rhs.isEmpty {
                expr = "(\(lhs)) * (\(rhs))"
            }
        } else if let deRange = expr.range(of: "的") {
            let lhs = String(expr[..<deRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            let rhs = String(expr[deRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            if !lhs.isEmpty && !rhs.isEmpty {
                expr = "(\(lhs)) * (\(rhs))"
            }
        }

        // Must contain at least one digit or known math constant
        let lower = expr.lowercased()
        let hasMathCore = lower.contains(where: { $0.isNumber }) || lower == "pi" || lower == "e"
        guard hasMathCore else { return .notMath }

        var parser = SafeMathParser(expr)
        do {
            let result = try parser.parseFullExpression()
            guard result.isFinite else { return .divideByZero }
            return .success(result)
        } catch SafeMathError.divideByZero {
            return .divideByZero
        } catch {
            return .notMath
        }
    }

    private func formatMathOutput(value: Double) -> CalculatorOutput {
        let cleaned = abs(value) < 1e-12 ? 0.0 : value
        let display = formatNumber(cleaned, maxDecimals: 8)
        let raw = formatRawNumber(cleaned, maxDecimals: 8)

        var secondaries: [CalculatorSecondaryResult] = []
        if raw != display {
            secondaries.append(CalculatorSecondaryResult(label: "纯数字", value: raw, copyValue: raw))
        }
        let absVal = abs(cleaned)
        if absVal >= 100_000_000 {
            let yi = formatNumber(cleaned / 100_000_000, maxDecimals: 4) + " 亿"
            secondaries.append(CalculatorSecondaryResult(label: "中文读法", value: yi, copyValue: yi))
        } else if absVal >= 10_000 {
            let wan = formatNumber(cleaned / 10_000, maxDecimals: 4) + " 万"
            secondaries.append(CalculatorSecondaryResult(label: "中文读法", value: wan, copyValue: wan))
        }
        if absVal >= 10 && absVal <= 1_000_000_000 && cleaned.rounded() == cleaned {
            let hex = "0x" + String(Int64(cleaned), radix: 16).uppercased()
            secondaries.append(CalculatorSecondaryResult(label: "十六进制", value: hex, copyValue: hex))
        }

        return CalculatorOutput(
            category: "数学计算",
            primaryDisplay: display,
            primaryCopyValue: raw,
            detailNote: "点击结果一键复制 · ⌘↵ 保存到历史",
            secondaries: secondaries,
            isCurrency: false
        )
    }

    // MARK: - 5. Word & Character Counter Fallback

    private func evaluateWordCount(_ text: String) -> CalculatorOutput {
        var cjkCount = 0
        var nonSpaceChars = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0xF900...0xFAFF).contains(v) {
                cjkCount += 1
            }
            if !CharacterSet.whitespacesAndNewlines.contains(scalar) {
                nonSpaceChars += 1
            }
        }
        let latinWords = text
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { word in
                !word.isEmpty && word.unicodeScalars.allSatisfy { $0.isASCII }
            }.count
        let lines = text.components(separatedBy: .newlines).count
        let totalWords = cjkCount + latinWords

        let display = totalWords > 0 ? "共 \(totalWords) 字/词" : "共 \(text.count) 字符"
        return CalculatorOutput(
            category: "字数统计",
            primaryDisplay: display,
            primaryCopyValue: "\(totalWords > 0 ? totalWords : text.count)",
            detailNote: "非数学算式，已自动切换为文本统计",
            secondaries: [
                CalculatorSecondaryResult(label: "中文字", value: "\(cjkCount)", copyValue: "\(cjkCount)"),
                CalculatorSecondaryResult(label: "英文词", value: "\(latinWords)", copyValue: "\(latinWords)"),
                CalculatorSecondaryResult(label: "不含空格", value: "\(nonSpaceChars) 字符", copyValue: "\(nonSpaceChars)"),
                CalculatorSecondaryResult(label: "总字符", value: "\(text.count) · \(lines)行", copyValue: "\(text.count)")
            ],
            isCurrency: false
        )
    }

    // MARK: - Formatting Helpers

    private func formatCurrency(_ value: Double, code: String) -> String {
        let meta = Self.currencyMeta[code] ?? ("", code)
        let decimals = (code == "JPY" || code == "KRW") ? 0 : 2
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = decimals
        formatter.maximumFractionDigits = decimals
        formatter.usesGroupingSeparator = true
        let num = formatter.string(from: NSNumber(value: value)) ?? String(format: "%.\(decimals)f", value)
        return "\(meta.symbol)\(num) \(code)"
    }

    private func formatNumber(_ value: Double, maxDecimals: Int = 6) -> String {
        let rounded = (abs(value) < 1e-12) ? 0.0 : value
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = maxDecimals
        return formatter.string(from: NSNumber(value: rounded)) ?? "\(rounded)"
    }

    private func formatRawNumber(_ value: Double, maxDecimals: Int = 6) -> String {
        let rounded = (abs(value) < 1e-12) ? 0.0 : value
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = maxDecimals
        return formatter.string(from: NSNumber(value: rounded)) ?? "\(rounded)"
    }

    // MARK: - History Persistence

    private func loadHistoryFromDisk() {
        guard let data = try? Data(contentsOf: historyFileURL),
              let decoded = try? JSONDecoder().decode([CalculatorHistoryItem].self, from: data) else {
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
}

// MARK: - Crash-Free Recursive Descent Math Parser

private enum SafeMathError: Error {
    case syntax
    case divideByZero
}

private struct SafeMathParser {
    private let chars: [Character]
    private var idx: Int = 0

    init(_ input: String) {
        self.chars = Array(input)
    }

    mutating func parseFullExpression() throws -> Double {
        let value = try parseAdditive()
        skipSpaces()
        guard idx == chars.count else { throw SafeMathError.syntax }
        return value
    }

    private mutating func skipSpaces() {
        while idx < chars.count && chars[idx].isWhitespace {
            idx += 1
        }
    }

    private mutating func parseAdditive() throws -> Double {
        var lhs = try parseMultiplicative()
        while true {
            skipSpaces()
            guard idx < chars.count else { break }
            let op = chars[idx]
            if op == "+" || op == "-" {
                idx += 1
                let (rhs, isPercent) = try parseMultiplicativeWithPercentFlag()
                if isPercent {
                    // Intuitive discount / tax math: 2999 - 15% => 2999 * (1 - 0.15)
                    lhs = (op == "+") ? lhs * (1.0 + rhs) : lhs * (1.0 - rhs)
                } else {
                    lhs = (op == "+") ? (lhs + rhs) : (lhs - rhs)
                }
            } else {
                break
            }
        }
        return lhs
    }

    private mutating func parseMultiplicative() throws -> Double {
        let (val, _) = try parseMultiplicativeWithPercentFlag()
        return val
    }

    private mutating func parseMultiplicativeWithPercentFlag() throws -> (Double, Bool) {
        var (lhs, lhsPercent) = try parsePowerWithPercentFlag()
        var isSimplePercent = lhsPercent
        while true {
            skipSpaces()
            guard idx < chars.count else { break }
            let op = chars[idx]
            if op == "*" || op == "/" {
                idx += 1
                let (rhs, _) = try parsePowerWithPercentFlag()
                if op == "/" {
                    if abs(rhs) < 1e-15 { throw SafeMathError.divideByZero }
                    lhs /= rhs
                } else {
                    lhs *= rhs
                }
                isSimplePercent = false
            } else {
                break
            }
        }
        return (lhs, isSimplePercent)
    }

    private mutating func parsePowerWithPercentFlag() throws -> (Double, Bool) {
        var (base, isPercent) = try parseUnaryWithPercentFlag()
        skipSpaces()
        if idx < chars.count && chars[idx] == "^" {
            idx += 1
            let (exp, _) = try parsePowerWithPercentFlag()
            base = pow(base, exp)
            isPercent = false
        }
        return (base, isPercent)
    }

    private mutating func parseUnaryWithPercentFlag() throws -> (Double, Bool) {
        skipSpaces()
        guard idx < chars.count else { throw SafeMathError.syntax }
        if chars[idx] == "+" {
            idx += 1
            return try parseUnaryWithPercentFlag()
        }
        if chars[idx] == "-" {
            idx += 1
            let (val, pct) = try parseUnaryWithPercentFlag()
            return (-val, pct)
        }
        return try parsePostfixWithPercentFlag()
    }

    private mutating func parsePostfixWithPercentFlag() throws -> (Double, Bool) {
        var value = try parsePrimary()
        var hadPercent = false
        while true {
            skipSpaces()
            if idx < chars.count && chars[idx] == "%" {
                idx += 1
                value /= 100.0
                hadPercent = true
            } else {
                break
            }
        }
        return (value, hadPercent)
    }

    private mutating func parsePrimary() throws -> Double {
        skipSpaces()
        guard idx < chars.count else { throw SafeMathError.syntax }

        if chars[idx] == "(" {
            idx += 1
            let inner = try parseAdditive()
            skipSpaces()
            guard idx < chars.count && chars[idx] == ")" else { throw SafeMathError.syntax }
            idx += 1
            return inner
        }

        if chars[idx].isNumber || chars[idx] == "." {
            return try parseNumber()
        }

        if chars[idx].isLetter {
            return try parseIdentifierOrFunction()
        }

        throw SafeMathError.syntax
    }

    private mutating func parseNumber() throws -> Double {
        let start = idx
        var sawDot = false
        var sawDigit = false
        while idx < chars.count {
            let c = chars[idx]
            if c.isNumber {
                sawDigit = true
                idx += 1
            } else if c == "." && !sawDot {
                sawDot = true
                idx += 1
            } else {
                break
            }
        }
        // Scientific notation e.g. 1.5e6 or 2e-3
        if sawDigit && idx < chars.count && (chars[idx] == "e" || chars[idx] == "E") {
            let saved = idx
            idx += 1
            if idx < chars.count && (chars[idx] == "+" || chars[idx] == "-") {
                idx += 1
            }
            var expDigits = 0
            while idx < chars.count && chars[idx].isNumber {
                expDigits += 1
                idx += 1
            }
            if expDigits == 0 {
                idx = saved
            }
        }
        guard sawDigit, let num = Double(String(chars[start..<idx])) else {
            throw SafeMathError.syntax
        }
        return num
    }

    private mutating func parseIdentifierOrFunction() throws -> Double {
        let start = idx
        while idx < chars.count && chars[idx].isLetter {
            idx += 1
        }
        let name = String(chars[start..<idx]).lowercased()
        if name == "pi" { return Double.pi }
        if name == "e" { return M_E }

        skipSpaces()
        guard idx < chars.count && chars[idx] == "(" else { throw SafeMathError.syntax }
        idx += 1
        let arg = try parseAdditive()
        skipSpaces()
        guard idx < chars.count && chars[idx] == ")" else { throw SafeMathError.syntax }
        idx += 1

        switch name {
        case "sqrt":
            guard arg >= 0 else { throw SafeMathError.syntax }
            return sqrt(arg)
        case "abs": return abs(arg)
        case "round": return arg.rounded()
        case "floor": return floor(arg)
        case "ceil": return ceil(arg)
        case "sin": return sin(arg)
        case "cos": return cos(arg)
        case "tan": return tan(arg)
        case "log", "log10":
            guard arg > 0 else { throw SafeMathError.syntax }
            return log10(arg)
        case "ln":
            guard arg > 0 else { throw SafeMathError.syntax }
            return log(arg)
        default:
            throw SafeMathError.syntax
        }
    }
}
