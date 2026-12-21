import Foundation

struct UsageResult {
    var windows: [QuotaWindow]
    var plan: String?
    var manualResets: Int?
    var manualResetsUnsupported: Bool = false
    var planChecked: Bool = false
}

enum UsageError: Error, CustomStringConvertible {
    case unauthorized
    /// Status code plus the first bytes of the body, for the debugger; the body never reaches the log.
    case http(Int, String)
    /// HTTP 429, with the server's Retry-After in seconds when it sent one.
    case rateLimited(retryAfter: TimeInterval?)
    case badPayload

    var description: String {
        switch self {
        case .unauthorized: "unauthorized"
        case .http(let code, _): "http \(code)"
        case .rateLimited: "http 429"
        case .badPayload: "bad payload"
        }
    }

    /// The error for a response outside 2xx.
    static func from(_ code: Int, _ data: Data, _ resp: URLResponse?, now: Date = Date()) -> UsageError {
        if code == 429 { return .rateLimited(retryAfter: retryAfter((resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After"), now: now)) }
        return .http(code, String(decoding: data.prefix(200), as: UTF8.self))
    }

    /// Retry-After is either delay seconds or an HTTP date.
    static func retryAfter(_ value: String?, now: Date) -> TimeInterval? {
        guard let v = value?.trimmingCharacters(in: .whitespaces), !v.isEmpty else { return nil }
        if let seconds = TimeInterval(v) { return max(0, seconds) }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f.date(from: v).map { max(0, $0.timeIntervalSince(now)) }
    }
}

enum UsageClient {
    static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        return URLSession(configuration: cfg)
    }()

    private static let iso = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let isoPlain = Date.ISO8601FormatStyle()

    private static func parseDate(_ any: Any?) -> Date? {
        if let s = any as? String { return (try? iso.parse(s)) ?? (try? isoPlain.parse(s)) }
        if let n = any as? Double { return Date(timeIntervalSince1970: n > 1e12 ? n / 1000 : n) }
        return nil
    }

    // MARK: Claude

    /// Same call Claude Code's /usage command makes.
    static func claude(_ creds: ClaudeCredentials) async throws -> UsageResult {
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        req.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 { throw UsageError.unauthorized }
        guard (200..<300).contains(code) else { throw UsageError.from(code, data, resp) }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw UsageError.badPayload }
        DebugLog.shape("claude-usage", root)
        let windows = parseClaude(root)
        // A plan with no limits at all (an empty `limits`) is a valid answer, not a broken payload.
        guard !windows.isEmpty || root["limits"] is [[String: Any]] else { throw UsageError.badPayload }
        return UsageResult(windows: windows, plan: creds.planLabel, manualResets: nil)
    }

    /// Windows from the /api/oauth/usage body. Pure, so the schemas can be tested with fixtures.
    static func parseClaude(_ root: [String: Any]) -> [QuotaWindow] {
        // Current schema: a `limits` array, one entry per window, with the model-scoped week
        // carrying its model's display name. This is what Claude Code's /usage renders.
        // Every row is a limit that applies; a plan without one gets no row. `is_active` is only
        // the server's headline pick (the row a single-value indicator shows), never a filter.
        if let limits = root["limits"] as? [[String: Any]] {
            var session: QuotaWindow?, scoped: [QuotaWindow] = [], all: QuotaWindow?
            for (i, l) in limits.enumerated() {
                guard let pct = l["percent"] as? Double else { continue }
                let kind = (l["kind"] as? String) ?? ""
                let reset = parseDate(l["resets_at"])
                switch kind {
                case "session":
                    session = QuotaWindow(id: "session", label: "Session", usedPercent: pct, resetsAt: reset, secondary: false)
                case "weekly_all":
                    all = QuotaWindow(id: "weekly_all", label: "Week, all models", usedPercent: pct, resetsAt: reset, secondary: true)
                default:
                    var name = kind == "weekly_scoped" ? "model" : kind
                    if let scope = l["scope"] as? [String: Any], let model = scope["model"] as? [String: Any],
                       let dn = model["display_name"] as? String, !dn.isEmpty { name = dn }
                    scoped.append(QuotaWindow(id: "scoped-\(i)", label: "Week, \(name)", usedPercent: pct, resetsAt: reset, secondary: false))
                }
            }
            // Without a session limit the all-models week is the main meter, so don't dim it.
            if session == nil, let a = all {
                all = QuotaWindow(id: a.id, label: a.label, usedPercent: a.usedPercent, resetsAt: a.resetsAt, secondary: false)
            }
            return [session].compactMap { $0 } + scoped + [all].compactMap { $0 }
        }

        // Older schema fallback.
        var windows: [QuotaWindow] = []
        do {
            let order: [(String, String, Bool)] = [
                ("five_hour", "Session", false),
                ("seven_day_opus", "Week, Opus", false),
                ("seven_day_sonnet", "Week, Sonnet", false),
                ("seven_day", "Week, all models", true),
            ]
            for (key, label, secondary) in order {
                guard let w = root[key] as? [String: Any], let util = w["utilization"] as? Double else { continue }
                windows.append(QuotaWindow(id: key, label: label, usedPercent: util, resetsAt: parseDate(w["resets_at"]), secondary: secondary))
            }
        }
        return windows
    }

    // MARK: Codex

    private static let codexBase = URL(string: "https://chatgpt.com/backend-api")!

    private static func codexRequest(_ path: String, _ creds: CodexCredentials, method: String = "GET") -> URLRequest {
        var req = URLRequest(url: codexBase.appendingPathComponent(path))
        req.httpMethod = method
        req.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        if let acct = creds.accountId { req.setValue(acct, forHTTPHeaderField: "ChatGPT-Account-Id") }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return req
    }

    static func codex(_ creds: CodexCredentials, fetchManualResets: Bool = true) async throws -> UsageResult {
        let (data, resp) = try await session.data(for: codexRequest("wham/usage", creds))
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 { throw UsageError.unauthorized }
        guard (200..<300).contains(code) else { throw UsageError.from(code, data, resp) }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw UsageError.badPayload }
        DebugLog.shape("codex-usage", root)
        var result = parseCodex(root, fallbackPlan: creds.planLabel)
        guard !result.windows.isEmpty else { throw UsageError.badPayload }
        if result.manualResets == nil, fetchManualResets {
            switch await codexManualResets(creds) {
            case .count(let n): result.manualResets = n
            case .unsupported: result.manualResetsUnsupported = true
            case .failed: break
            }
        }
        return result
    }

    /// Windows, plan and reset credits from the wham/usage body. Pure, tested with fixtures.
    /// `now` anchors windows that only carry `reset_after_seconds`.
    static func parseCodex(_ root: [String: Any], fallbackPlan: String?, now: Date = Date()) -> UsageResult {
        let limits = (root["rate_limit"] ?? root["rate_limits"]) as? [String: Any] ?? root
        var windows: [QuotaWindow] = []
        for (key, secondary) in [("primary_window", false), ("secondary_window", true), ("primary", false), ("secondary", true)] {
            guard let w = limits[key] as? [String: Any], let used = w["used_percent"] as? Double else { continue }
            if windows.contains(where: { $0.id == (secondary ? "secondary" : "primary") }) { continue }
            let seconds = (w["limit_window_seconds"] as? Double) ?? ((w["window_minutes"] as? Double).map { $0 * 60 }) ?? 0
            let label: String
            switch seconds {
            case 0: label = secondary ? "Weekly" : "Limit"
            case ..<(6 * 3600): label = "5-hour"
            case ..<(2 * 86400): label = "Daily"
            default: label = "Weekly"
            }
            var reset: Date? = parseDate(w["reset_at"] ?? w["resets_at"])
            if reset == nil, let after = w["reset_after_seconds"] as? Double { reset = now.addingTimeInterval(after) }
            windows.append(QuotaWindow(id: secondary ? "secondary" : "primary", label: label, usedPercent: used, resetsAt: reset, secondary: secondary))
        }
        // Feature-specific limits (e.g. a model-specific pool) show up only once they are in use.
        if let extras = root["additional_rate_limits"] as? [[String: Any]] {
            for extra in extras {
                guard let rl = extra["rate_limit"] as? [String: Any] else { continue }
                let name = (extra["limit_name"] as? String) ?? (extra["metered_feature"] as? String) ?? "Extra"
                for (key, tag) in [("primary_window", "5h"), ("secondary_window", "wk")] {
                    guard let w = rl[key] as? [String: Any], let used = w["used_percent"] as? Double, used > 0 else { continue }
                    let seconds = (w["limit_window_seconds"] as? Double) ?? 0
                    var reset: Date? = parseDate(w["reset_at"])
                    if reset == nil, let after = w["reset_after_seconds"] as? Double { reset = now.addingTimeInterval(after) }
                    windows.append(QuotaWindow(id: "extra-\(name)-\(tag)", label: "\(name) \(seconds < 6 * 3600 ? "5h" : "week")", usedPercent: used, resetsAt: reset, secondary: true))
                }
            }
        }

        var plan = fallbackPlan
        if let p = root["plan_type"] as? String, !p.isEmpty {
            plan = CodexCredentials(planType: p).planLabel
        }
        var resets: Int? = nil
        if let rc = root["rate_limit_reset_credits"] as? [String: Any] {
            resets = (rc["available_count"] as? Int) ?? (rc["available_count"] as? Double).map(Int.init)
        }
        return UsageResult(windows: windows, plan: plan, manualResets: resets)
    }

    enum ManualResetLookup: Equatable, Sendable {
        case count(Int?)
        case unsupported
        case failed
    }

    /// Maps a non-2xx status from `wham/rate-limit-reset-credits`. 403/404/410 mean the endpoint
    /// is not available for this account, so automatic passes stop probing it.
    static func classifyManualResetStatus(_ code: Int) -> ManualResetLookup? {
        if code == 403 || code == 404 || code == 410 { return .unsupported }
        if !(200..<300).contains(code) { return .failed }
        return nil
    }

    /// Codex exposes a small number of manual rate-limit resets per period.
    /// The payload shape isn't documented, so read it leniently.
    static func codexManualResets(_ creds: CodexCredentials) async -> ManualResetLookup {
        guard let (data, resp) = try? await session.data(for: codexRequest("wham/rate-limit-reset-credits", creds)),
              let http = resp as? HTTPURLResponse else { return .failed }
        if let outcome = classifyManualResetStatus(http.statusCode) { return outcome }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .count(nil) }
        DebugLog.shape("codex-reset-credits", root)
        for key in ["available_count", "available", "remaining", "count"] {
            if let n = root[key] as? Int { return .count(n) }
            if let n = root[key] as? Double { return .count(Int(n)) }
        }
        if let nested = root["credits"] as? [String: Any] {
            for key in ["available", "remaining", "balance"] {
                if let n = nested[key] as? Int { return .count(n) }
                if let n = nested[key] as? Double { return .count(Int(n)) }
            }
        }
        return .count(nil)
    }

    // MARK: Grok

    /// Grok Build (xai-org/grok-build) is open source; these are the calls behind its /usage
    /// command: the credits config from the CLI proxy, and the live tier from /user.
    // Trailing slash matters: relative paths replace the last segment of a base without one.
    private static let grokBase = URL(string: "https://cli-chat-proxy.grok.com/v1/")!
    private static let grokClientVersion = "1.0.13"

    private static func grokRequest(_ pathAndQuery: String, _ creds: GrokCredentials) -> URLRequest {
        var req = URLRequest(url: URL(string: pathAndQuery, relativeTo: grokBase)!.absoluteURL)
        req.setValue("Bearer \(creds.key)", forHTTPHeaderField: "Authorization")
        req.setValue("xai-grok-cli", forHTTPHeaderField: "X-XAI-Token-Auth")
        if let id = creds.userId { req.setValue(id, forHTTPHeaderField: "x-userid") }
        req.setValue(grokClientVersion, forHTTPHeaderField: "x-grok-client-version")
        req.setValue("interactive", forHTTPHeaderField: "x-grok-client-mode")
        return req
    }

    static func grok(_ creds: GrokCredentials, fetchPlan: Bool = true) async throws -> UsageResult {
        let (data, resp) = try await session.data(for: grokRequest("billing?format=credits", creds))
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 { throw UsageError.unauthorized }
        guard (200..<300).contains(code) else { throw UsageError.from(code, data, resp) }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw UsageError.badPayload }
        DebugLog.shape("grok-billing", root)
        var result = parseGrok(root)
        guard !result.windows.isEmpty else { throw UsageError.badPayload }
        if fetchPlan, case .found(let tier) = await grokTier(creds) {
            result.plan = tier
            result.planChecked = true
        }
        return result
    }

    /// The one window Grok meters: `config.creditUsagePercent` of the weekly or monthly
    /// allowance, reset at `currentPeriod.end`. The backend omits zero-valued fields, so a
    /// missing percent with a period present means 0.
    static func parseGrok(_ root: [String: Any]) -> UsageResult {
        guard let config = root["config"] as? [String: Any] else { return UsageResult(windows: [], plan: nil, manualResets: nil) }
        let period = config["currentPeriod"] as? [String: Any] ?? [:]
        let type = (period["type"] as? String) ?? ""
        var used = (config["creditUsagePercent"] as? Double) ?? 0
        if config["creditUsagePercent"] == nil,
           let spent = (config["used"] as? [String: Any])?["val"] as? Double,
           let limit = (config["monthlyLimit"] as? [String: Any])?["val"] as? Double, limit > 0 {
            used = spent / limit * 100
        }
        let reset = parseDate(period["end"] ?? config["billingPeriodEnd"])
        guard config["creditUsagePercent"] != nil || reset != nil else { return UsageResult(windows: [], plan: nil, manualResets: nil) }
        let (id, label) = type.contains("MONTHLY") ? ("grok-month", "Monthly limit") : ("grok-week", "Weekly limit")
        let window = QuotaWindow(id: id, label: label, usedPercent: min(100, max(0, used)), resetsAt: reset, secondary: false)
        return UsageResult(windows: [window], plan: nil, manualResets: nil)
    }

    enum PlanLookup: Equatable, Sendable {
        case found(String?)
        case failed
    }

    /// Live subscription tier, only present with `include=subscription`.
    static func grokTier(_ creds: GrokCredentials) async -> PlanLookup {
        guard let (data, resp) = try? await session.data(for: grokRequest("user?include=subscription", creds)),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .failed }
        DebugLog.shape("grok-user", root)
        return .found((root["subscriptionTier"] as? String).flatMap(grokTierLabel))
    }

    /// Backend tier names ("XPremium", "SuperGrokHeavy") as the CLI displays them.
    static func grokTierLabel(_ tier: String) -> String? {
        let t = tier.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        switch t {
        case "XPremiumPlus", "x_premium_plus": return "X Premium+"
        case "XPremium", "x_premium": return "X Premium"
        case "XBasic", "x_basic": return "X Basic"
        case "SuperGrokHeavy": return "SuperGrok Heavy"
        case "SuperGrokLite": return "SuperGrok Lite"
        default: return t
        }
    }

    static func codexConsumeReset(_ creds: CodexCredentials) async throws {
        var req = codexRequest("wham/rate-limit-reset-credits/consume", creds, method: "POST")
        req.httpBody = Data("{}".utf8)
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 { throw UsageError.unauthorized }
        guard (200..<300).contains(code) else { throw UsageError.from(code, data, resp) }
    }
}

/// Writes the *shape* of a JSON payload (keys, value types, numbers and short enums; never
/// tokens or ids) to ~/Library/Logs/VibeJuice so undocumented endpoints can be mapped.
enum DebugLog {
    static func redactedForTest(_ v: Any) -> Any { redact(v) }

    /// Written only when the shape differs from the file's, not on every fetch.
    static func shape(_ name: String, _ json: Any) {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/VibeJuice")
        let file = dir.appendingPathComponent("\(name).json")
        guard let data = try? JSONSerialization.data(withJSONObject: redact(json), options: [.prettyPrinted, .sortedKeys]),
              data != (try? Data(contentsOf: file)) else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    static func redact(_ v: Any) -> Any {
        switch v {
        case let d as [String: Any]: return d.mapValues { redact($0) }
        case let a as [Any]: return a.map { redact($0) }
        // Keep short enum-like values (plan names, window kinds); mask ids, dates and anything
        // that looks like an address.
        case let s as String: return s.count <= 24 && !s.contains("-") && !s.contains("@") ? s : "<string \(s.count)>"
        default: return v
        }
    }
}
