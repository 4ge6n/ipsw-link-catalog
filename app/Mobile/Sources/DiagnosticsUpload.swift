import Foundation

/// Sends the on-device journal (`DiagnosticJournal`) to the developer's report endpoint
/// automatically, about once a day, without asking. `sendIfDue` runs at launch and whenever the app
/// comes to the foreground; each upload carries the lines written since the last one.
///
/// The journal can name downloaded files and the devices chosen. URLs are cut down to their host
/// name before upload (the journal never holds full download URLs, but any that slip in are reduced).
enum DiagnosticsUpload {
    static let interval: TimeInterval = 24 * 3600
    /// Launch and foreground can coincide; one attempt blocks the other for this long.
    static let attemptGap: TimeInterval = 10 * 60
    static let maxLines = 1000

    /// Report endpoint (`tools/report-worker` in the ShizukaCha repository).
    static let endpoint: URL? = URL(string: "https://shizuka-report.shigelon.workers.dev")

    private static let installIDKey = "diagnostics.installId"
    private static let lastSentKey = "diagnostics.lastSent"
    private static let lastAttemptKey = "diagnostics.lastAttempt"

    static var installID: String {
        if let id = UserDefaults.standard.string(forKey: installIDKey) { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: installIDKey)
        return id
    }

    private static let atPattern = try! NSRegularExpression(pattern: #""at":"([^"]+)""#)
    private static let isoFormatter = ISO8601DateFormatter()

    /// Journal lines written since the last upload (all of them before the first), at most `maxLines`.
    static var pendingLines: [String] {
        guard let text = try? String(contentsOf: DiagnosticJournal.shared.location, encoding: .utf8) else { return [] }
        let lastSent = Date(timeIntervalSince1970: UserDefaults.standard.double(forKey: lastSentKey))
        let lines = text.split(separator: "\n").map(String.init).filter { line in
            let range = NSRange(line.startIndex..., in: line)
            guard let match = atPattern.firstMatch(in: line, range: range),
                  let value = Range(match.range(at: 1), in: line),
                  let date = isoFormatter.date(from: String(line[value])) else { return true }
            return date > lastSent
        }
        return Array(lines.suffix(maxLines))
    }

    static var isDue: Bool {
        guard endpoint != nil else { return false }
        let now = Date().timeIntervalSince1970
        let lastSent = UserDefaults.standard.double(forKey: lastSentKey)
        let lastAttempt = UserDefaults.standard.double(forKey: lastAttemptKey)
        guard now - lastSent >= interval, now - lastAttempt >= attemptGap else { return false }
        return !pendingLines.isEmpty
    }

    /// Uploads when due. Safe to call often.
    static func sendIfDue() async {
        guard isDue else { return }
        await send()
    }

    /// Uploads the pending lines. On success the time the payload was built becomes the last upload,
    /// so lines written during the upload go next time.
    @discardableResult
    static func send() async -> Bool {
        guard let endpoint else { return false }
        let current = pendingLines
        guard !current.isEmpty else { return true }
        let builtAt = Date()

        let envelope: [String: Any] = [
            "kind": "diagnostics",
            "app": "ipsw-browser",
            "installId": installID,
            "appVersion": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?",
            "build": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?",
            "sentAt": builtAt.timeIntervalSince1970 * 1000,
            "events": scrub(current.joined(separator: "\n")),
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: envelope) else { return false }

        UserDefaults.standard.set(builtAt.timeIntervalSince1970, forKey: lastAttemptKey)
        var request = URLRequest(url: endpoint, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code) else { return false }
            UserDefaults.standard.set(builtAt.timeIntervalSince1970, forKey: lastSentKey)
            return true
        } catch {
            return false
        }
    }

    private static let urlPattern = try! NSRegularExpression(
        pattern: #"([a-zA-Z][a-zA-Z0-9+.\-]*://[^/?#\s"'\]\)\\]*)[^\s"'\]\)\\]*"#)

    static func scrub(_ text: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        return urlPattern.stringByReplacingMatches(in: text, range: range, withTemplate: "$1/…")
    }
}
