import CommonCrypto
import Darwin
import Foundation
import Security
import SQLite3

struct AntigravityAccountPayload: Codable {
    let id: String
    let email: String?
    let label: String?
    let credentialsJSON: String
}

struct AiQuotaFetchRequestItem: Codable {
    let providerId: String
    let apiKey: String?
    let region: String? // "cn" or "global"
    let budgetReference: Double?
    let baseUrl: String?
    let antigravityAccounts: [AntigravityAccountPayload]?
    let accounts: [AntigravityAccountPayload]?
}

struct AiQuotaFetchRequest: Codable {
    let items: [AiQuotaFetchRequestItem]
}

struct AiQuotaWindowResult: Codable {
    let label: String
    let remainingPercent: Double // 0...100
    let resetEpoch: Double?
    let resetText: String?
}

struct AiQuotaProviderResult: Codable {
    let providerId: String
    let accountId: String?
    let accountLabel: String?
    let available: Bool
    let isBalanceBased: Bool
    let primary: AiQuotaWindowResult?
    let secondary: AiQuotaWindowResult?
    let balanceAmount: Double?
    let balanceCurrency: String?
    let balanceTotalReference: Double?
    let planLabel: String?
    let statusMessage: String?
    let updatedEpoch: Double
    let updatedCredentialsJSON: String?
    var isActiveAccount: Bool? = nil
}

struct AiQuotaFetchResponse: Codable {
    let results: [AiQuotaProviderResult]
    let fetchedEpoch: Double
}

struct ImportedAntigravityAccount: Codable {
    let id: String
    let email: String
    let label: String
    let credentialsJSON: String
}

struct AntigravityOAuthLoginReply: Codable {
    let ok: Bool
    let email: String?
    let credentialsJSON: String?
    let error: String?
}

// MARK: - Total Billing DTOs (Today / 30 Days / All-Time)

struct AiBillingProviderBreakdown: Codable {
    let providerId: String
    let costUSD: Double
    let tokens: Int
}

struct AiBillingPeriodTotals: Codable {
    let costUSD: Double
    let tokens: Int
    let byProvider: [AiBillingProviderBreakdown]
}

struct AiBillingDailyBucket: Codable {
    let date: String // yyyy-MM-dd
    let costUSD: Double
    let tokens: Int
}

struct AiBillingSummaryResponse: Codable {
    let today: AiBillingPeriodTotals
    let last30Days: AiBillingPeriodTotals
    let allTime: AiBillingPeriodTotals
    let daily30: [AiBillingDailyBucket]
    let daily30ByProvider: [String: [AiBillingDailyBucket]]?
    let scannedEpoch: Double
}

final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
