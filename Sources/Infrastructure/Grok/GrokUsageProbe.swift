import Foundation
import Domain

/// Infrastructure adapter that probes SuperGrok (Grok CLI) usage/quota data.
///
/// The Grok CLI ("grok" — Grok Build TUI) stores its OAuth token in
/// `~/.grok/auth.json`. This probe:
/// 1. Reads the access token (`.key`) from the first entry of `auth.json`
/// 2. Calls `https://cli-chat-proxy.grok.com/v1/billing` with Bearer auth
/// 3. Parses the monthly credits config into a quota percentage
///
/// No browser cookie or Cloudflare challenge is involved — the CLI OAuth
/// Bearer token is accepted directly by the `cli-chat-proxy` host.
///
/// Actual API response shape (`/v1/billing`):
/// ```json
/// {
///   "config": {
///     "monthlyLimit": { "val": 15000 },
///     "used": { "val": 1787 },
///     "onDemandCap": { "val": 0 },
///     "billingPeriodStart": "2026-07-01T00:00:00+00:00",
///     "billingPeriodEnd": "2026-08-01T00:00:00+00:00"
///   }
/// }
/// ```
public struct GrokUsageProbe: UsageProbe {
    private let networkClient: any NetworkClient
    private let timeout: TimeInterval
    private let authPathOverride: String?

    private static let billingURL = "https://cli-chat-proxy.grok.com/v1/billing"

    /// Default path to the Grok CLI's OAuth token store on macOS.
    static let defaultAuthPath: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.grok/auth.json"
    }()

    public init(
        networkClient: any NetworkClient = URLSession.shared,
        timeout: TimeInterval = 15.0,
        authPathOverride: String? = nil
    ) {
        self.networkClient = networkClient
        self.timeout = timeout
        self.authPathOverride = authPathOverride
    }

    private var authPath: String {
        authPathOverride ?? Self.defaultAuthPath
    }

    // MARK: - UsageProbe

    public func isAvailable() async -> Bool {
        FileManager.default.fileExists(atPath: authPath)
    }

    public func probe() async throws -> UsageSnapshot {
        guard FileManager.default.fileExists(atPath: authPath) else {
            AppLog.probes.info("Grok: auth.json not found (\(authPath)) - CLI not logged in")
            throw ProbeError.cliNotFound("Grok")
        }

        AppLog.probes.info("Grok: Reading OAuth token from auth.json...")
        let token = try readAccessToken(from: authPath)

        AppLog.probes.info("Grok: Fetching billing config...")
        let response = try await fetchBilling(token: token)
        let snapshot = try Self.parseBilling(response)

        AppLog.probes.info("Grok: Probe success - \(snapshot.quotas.count) quotas found")
        return snapshot
    }

    // MARK: - Token Extraction

    /// Reads the OAuth access token from the Grok CLI's `auth.json`.
    ///
    /// The file is a JSON object keyed by a composite `"https://auth.x.ai::<uuid>"`
    /// string; each entry holds `.key` (the Bearer access token). We iterate the
    /// top-level entries and return the first one that carries a non-empty `key`.
    private func readAccessToken(from path: String) throws -> String {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            AppLog.probes.error("Grok: Failed to read auth.json - \(error.localizedDescription)")
            throw ProbeError.executionFailed("Failed to read Grok auth.json: \(error.localizedDescription)")
        }

        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            AppLog.probes.error("Grok: auth.json is not valid JSON")
            throw ProbeError.parseFailed("Grok auth.json is not valid JSON")
        }

        for (_, value) in root {
            if let entry = value as? [String: Any],
               let key = entry["key"] as? String,
               !key.isEmpty {
                return key
            }
        }

        AppLog.probes.error("Grok: No access token found in auth.json (not logged in?)")
        throw ProbeError.authenticationRequired
    }

    // MARK: - API Call

    private func fetchBilling(token: String) async throws -> Data {
        guard let url = URL(string: Self.billingURL) else {
            throw ProbeError.executionFailed("Invalid URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = timeout

        let (data, response) = try await networkClient.request(request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ProbeError.executionFailed("Invalid response")
        }

        AppLog.probes.debug("Grok: API response status \(httpResponse.statusCode)")

        switch httpResponse.statusCode {
        case 200:
            return data
        case 401:
            AppLog.probes.error("Grok: Authentication failed (401) - token may be expired")
            throw ProbeError.sessionExpired(hint: "Re-authenticate with the Grok CLI (grok, then sign in).")
        case 403:
            AppLog.probes.error("Grok: Forbidden (403)")
            throw ProbeError.authenticationRequired
        case 429:
            AppLog.probes.error("Grok: Rate limited (429)")
            throw ProbeError.rateLimited(retryAt: Date().addingTimeInterval(300))
        default:
            AppLog.probes.error("Grok: HTTP error \(httpResponse.statusCode)")
            throw ProbeError.executionFailed("HTTP error: \(httpResponse.statusCode)")
        }
    }

    // MARK: - Response Parsing (static for testability)

    /// Parses the `/v1/billing` response into a `UsageSnapshot`.
    ///
    /// Usage is nested under `config` with `monthlyLimit.val` / `used.val`.
    /// The reset date comes from `billingPeriodEnd`.
    public static func parseBilling(_ data: Data) throws -> UsageSnapshot {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProbeError.parseFailed("Grok billing response is not valid JSON")
        }

        guard let config = root["config"] as? [String: Any] else {
            throw ProbeError.parseFailed("Grok billing response missing 'config'")
        }

        let limit = intValue(fromWrapper: config["monthlyLimit"]) ?? 0
        let used = intValue(fromWrapper: config["used"]) ?? 0

        guard limit > 0 else {
            throw ProbeError.parseFailed("Grok billing has no usable monthly limit")
        }

        let resetsAt = (config["billingPeriodEnd"] as? String).flatMap(parseDate)

        let percentRemaining = Double(limit - used) / Double(limit) * 100

        let quota = UsageQuota(
            percentRemaining: max(0, percentRemaining),
            quotaType: .timeLimit("Monthly"),
            providerId: "grok",
            resetsAt: resetsAt,
            resetText: "\(used)/\(limit) credits"
        )

        return UsageSnapshot(
            providerId: "grok",
            quotas: [quota],
            capturedAt: Date()
        )
    }

    // MARK: - Helpers

    /// Extracts an Int from a `{ "val": <number> }` wrapper object, tolerating
    /// Int / Double / NSNumber encodings from JSONSerialization.
    private static func intValue(fromWrapper wrapper: Any?) -> Int? {
        guard let dict = wrapper as? [String: Any] else { return nil }
        if let n = dict["val"] as? Int { return n }
        if let d = dict["val"] as? Double { return Int(d) }
        if let num = dict["val"] as? NSNumber { return num.intValue }
        return nil
    }

    /// Parses an ISO-8601 timestamp, tolerating both `+00:00` offset and `Z`
    /// forms as well as optional fractional seconds.
    private static func parseDate(_ string: String) -> Date? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: string) { return date }

        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: string) { return date }

        // Fallback: explicit format that accepts colon-separated offsets (+00:00)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZZZZZ"
        return formatter.date(from: string)
    }
}
