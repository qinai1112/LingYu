import CommonCrypto
import Darwin
import Foundation
import Security
import SQLite3

extension AiQuotaEngine {
    // MARK: - Low-Level Helpers

    func httpRequest(url: String, method: String, headers: [String: String], body: Data? = nil) -> (Int, Data)? {
        guard let endpoint = URL(string: url) else { return nil }
        var req = URLRequest(url: endpoint)
        req.httpMethod = method
        req.timeoutInterval = 9
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        req.httpBody = body

        let sem = DispatchSemaphore(value: 0)
        var result: (Int, Data)?
        let task = session.dataTask(with: req) { data, resp, _ in
            if let http = resp as? HTTPURLResponse {
                result = (http.statusCode, data ?? Data())
            }
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 10.5)
        return result
    }

    func httpRequestNoRedirect(url: String, method: String, headers: [String: String], body: Data? = nil) -> (Int, [String: String], Data)? {
        guard let endpoint = URL(string: url) else { return nil }
        var req = URLRequest(url: endpoint)
        req.httpMethod = method
        req.timeoutInterval = 9
        req.httpShouldHandleCookies = false
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        req.httpBody = body

        let sem = DispatchSemaphore(value: 0)
        var result: (Int, [String: String], Data)?
        let task = noRedirectSession.dataTask(with: req) { data, resp, _ in
            if let http = resp as? HTTPURLResponse {
                var hdrs: [String: String] = [:]
                for (k, v) in http.allHeaderFields {
                    hdrs[String(describing: k).lowercased()] = String(describing: v)
                }
                result = (http.statusCode, hdrs, data ?? Data())
            }
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 10.5)
        return result
    }

    func runCommand(_ executable: String, args: [String], stdinText: String? = nil) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        if let inputStr = stdinText {
            let inPipe = Pipe()
            proc.standardInput = inPipe
            do {
                try proc.run()
            } catch {
                return nil
            }
            if let d = inputStr.data(using: .utf8) {
                inPipe.fileHandleForWriting.write(d)
            }
            try? inPipe.fileHandleForWriting.close()
        } else {
            do {
                try proc.run()
            } catch {
                return nil
            }
        }

        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func extractEmailFromJWT(_ jwt: String?) -> String? {
        guard let jwt else { return nil }
        let parts = jwt.components(separatedBy: ".")
        guard parts.count >= 2 else { return nil }
        var payload = parts[1]
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = payload.count % 4
        if rem > 0 { payload += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: payload, options: .ignoreUnknownCharacters),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let email = json["email"] as? String, !email.isEmpty {
            return email
        }
        if let profile = json["https://api.openai.com/profile"] as? [String: Any],
           let email = profile["email"] as? String, !email.isEmpty {
            return email
        }
        return nil
    }

    func extractCodexAccountIdFromJWT(_ jwt: String?) -> String? {
        guard let jwt else { return nil }
        let parts = jwt.components(separatedBy: ".")
        guard parts.count >= 2 else { return nil }
        var payload = parts[1]
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = payload.count % 4
        if rem > 0 { payload += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: payload, options: .ignoreUnknownCharacters),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let auth = json["https://api.openai.com/auth"] as? [String: Any],
              let acc = auth["chatgpt_account_id"] as? String, !acc.isEmpty else {
            return nil
        }
        return acc
    }

    func urlQueryEncode(_ s: String) -> String? {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed)
    }

    func formURLEncoded(_ pairs: [(String, String)]) -> String {
        pairs.compactMap { k, v in
            guard let ek = urlQueryEncode(k), let ev = urlQueryEncode(v) else { return nil }
            return "\(ek)=\(ev)"
        }.joined(separator: "&")
    }

    func regexFirstCapture(_ text: String, pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let match = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges >= 2 else {
            return nil
        }
        return ns.substring(with: match.range(at: 1))
    }

    func numberDouble(_ raw: Any?) -> Double? {
        if let d = raw as? Double { return d }
        if let i = raw as? Int { return Double(i) }
        if let n = raw as? NSNumber { return n.doubleValue }
        if let s = raw as? String, let d = Double(s.trimmingCharacters(in: .whitespaces)) { return d }
        return nil
    }

    func parseIsoEpoch(_ raw: String?) -> Double? {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: s) { return d.timeIntervalSince1970 }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        if let d = f2.date(from: s) { return d.timeIntervalSince1970 }
        return nil
    }

}
