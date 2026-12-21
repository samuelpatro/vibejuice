import Foundation

enum Provider: String, CaseIterable, Identifiable, Codable {
    case claude, codex, grok

    var id: String { rawValue }
    var title: String {
        switch self { case .claude: "Claude"; case .codex: "Codex"; case .grok: "Grok" }
    }
    var tool: String {
        switch self { case .claude: "Claude Code"; case .codex: "Codex CLI"; case .grok: "Grok CLI" }
    }
    var binary: String { rawValue }
    /// Interactive sign-in that replaces the main login, same as /login inside the CLI.
    var loginCommand: String {
        switch self { case .claude: "claude auth login"; case .codex: "codex login"; case .grok: "grok login" }
    }
    /// Claude Code checks its credential store before each request and adopts a changed login on
    /// its own (Claude Code 2.1.261: the change check clears the cached credentials when the
    /// Keychain item differs). Codex refuses to adopt a different account mid-session; Grok unknown.
    var adoptsLoginLive: Bool { self == .claude }
    /// Claude Code's own picker for limit resets (5-hour, weekly, full, Fable): it lists the ones
    /// the signed-in login holds, asks which to use and claims it (Claude Code 2.1.322). The
    /// usage endpoint lists those resets only to Claude Code, so the app hands over to it.
    var limitResetCommand: String? { self == .claude ? "claude /limit-reset" : nil }
    /// Whether VibeJuice can ask the CLI to renew an expired token automatically.
    var canRenewToken: Bool { self == .claude }
    /// Reopens the most recent session in the current folder after a restart.
    var resumeCommand: String {
        switch self { case .claude: "claude --continue"; case .codex: "codex resume --last"; case .grok: "grok --continue" }
    }
}

extension Provider {
    /// Sections worth showing: a provider with a saved login or an installed CLI. With none of
    /// either, all three stay visible so there is still a way to sign in.
    static func visible(installed: Set<Provider>, accounts: [Account]) -> [Provider] {
        let shown = allCases.filter { p in installed.contains(p) || accounts.contains { $0.provider == p } }
        return shown.isEmpty ? allCases : shown
    }
}

/// When the active account is spent, the account with the most headroom takes over.
enum AutoSwitch {
    static func move(among accounts: [Account]) -> (from: Account, to: Account)? {
        guard let current = accounts.first(where: \.isActive), current.spent else { return nil }
        let candidates = accounts.filter { !$0.spent && $0.headroom != nil && $0.id != current.id }
        guard let best = candidates.max(by: { ($0.headroom ?? 0) < ($1.headroom ?? 0) }) else { return nil }
        return (current, best)
    }
}

struct RunningSession: Identifiable, Sendable {
    let pid: Int32
    let cwd: String
    /// App hosting the session (cmux, Ghostty, iTerm, Terminal), nil when it could not be told.
    let terminal: String?
    var id: Int32 { pid }
}

struct PendingRestart: Sendable {
    let provider: Provider
    let account: String
    let sessions: [RunningSession]
}

struct QuotaWindow: Identifiable, Equatable {
    let id: String
    let label: String
    let usedPercent: Double
    let resetsAt: Date?
    /// Secondary windows render dimmer, like the 7-day bar in the reference.
    let secondary: Bool

    var leftPercent: Double { max(0, 100 - usedPercent) }
    var exhausted: Bool { usedPercent >= 99.5 }
    /// "Week, …", "Weekly", Codex's "<pool> week" extras, or an id that says so.
    var isWeekly: Bool { label.lowercased().contains("week") || id.contains("week") || id.hasSuffix("-wk") }

    /// How long the window is, when the label says so: the reset caption and pace hint need it.
    var length: TimeInterval? {
        if isWeekly { return 7 * 86400 }
        switch label {
        case "Session", "5-hour": return 5 * 3600
        case "Daily": return 86400
        case "Monthly limit": return 30 * 86400
        default: return label.hasSuffix(" 5h") ? 5 * 3600 : nil
        }
    }
}

struct TokenMaxNudge {
    let window: QuotaWindow
    let hours: Int
    var key: String { "\(window.id)|\(Int(window.resetsAt?.timeIntervalSince1970 ?? 0))" }
}

enum AccountStatus: Equatable {
    case loading
    case ok([QuotaWindow])
    case expired
    /// The CLI cleared its credentials (a failed refresh does that) and the vault has nothing
    /// better: only a new sign-in helps.
    case signedOut
    /// Claude Code is being run to refresh the expired token.
    case renewing
    case error(String)

    var windows: [QuotaWindow] {
        if case .ok(let w) = self { return w }
        return []
    }
}

/// One saved login. `payload` is the provider's own credential blob, stored in the app's
/// Keychain vault and copied into the main login slot when the account is activated.
struct Account: Identifiable, Equatable {
    let provider: Provider
    let email: String
    var payload: Data
    var plan: String?
    var status: AccountStatus = .loading
    var manualResets: Int?
    /// Codex `wham/rate-limit-reset-credits` returned 403/404/410; skip probing it automatically.
    var manualResetsUnsupported = false
    /// When the provider's secondary plan endpoint (Grok `/user`) was last checked.
    var planCheckedAt: Date?
    var renewsAt: Date?
    var updatedAt: Date?
    /// Rate limited by the usage endpoint: automatic passes leave the account alone until then.
    var rateLimitedUntil: Date?
    /// 429s in a row, so each one backs off longer.
    var rateLimitStrikes = 0
    /// Server/payload error or failed renewal cooldown: automatic passes leave the account alone until then.
    var errorBackoffUntil: Date?
    /// Consecutive non-429 server/payload errors, so each one backs off longer.
    var errorStrikes = 0
    var isActive = false

    static func id(_ provider: Provider, _ email: String) -> String { "\(provider.rawValue):\(email.lowercased())" }
    var id: String { Account.id(provider, email) }
    var displayName: String { email }
    /// Row label: first 15 characters, then an ellipsis. Full name lives in the tooltip.
    var shortName: String { email.count > 16 ? String(email.prefix(15)) + "…" : email }

    /// Smallest headroom across windows, 0 when any window is spent (a 99.6% window is "spent",
    /// not "0.4% left", and auto-switch and the menu bar glass rely on that).
    var headroom: Double? {
        let w = status.windows
        guard !w.isEmpty else { return nil }
        return spent ? 0 : w.map(\.leftPercent).min()
    }

    var spent: Bool { status.windows.contains { $0.exhausted } }

    /// Tokenmax: a weekly window under 50% used whose reset is within 24 hours. Whatever is
    /// left vanishes at reset, so this is the moment to use it. Same rule as the statusline nudge.
    var tokenMax: TokenMaxNudge? { tokenMax(now: Date()) }

    func tokenMax(now: Date) -> TokenMaxNudge? {
        status.windows
            .filter { $0.isWeekly && $0.usedPercent < 50 }
            .compactMap { w -> TokenMaxNudge? in
                guard let r = w.resetsAt else { return nil }
                let hours = r.timeIntervalSince(now) / 3600
                guard hours > 0, hours <= 24 else { return nil }
                return TokenMaxNudge(window: w, hours: Int(hours.rounded(.up)))
            }
            .min { $0.window.resetsAt! < $1.window.resetsAt! }
    }
    var soonestReset: Date? { status.windows.compactMap { $0.exhausted ? $0.resetsAt : nil }.min() }
    var nextReset: Date? { status.windows.compactMap(\.resetsAt).min() }
}

/// Dotted version strings, missing components count as zero: 0.3 == 0.3.0, 0.10 > 0.9.
enum Version {
    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    /// "v0.3.8" or "0.3.8" -> "0.3.8".
    static func number(fromTag tag: String) -> String { tag.hasPrefix("v") ? String(tag.dropFirst()) : tag }
}

/// Short relative times for the popover: "in 3 h", "in 6 days", "12 min ago".
enum Relative {
    static func text(to date: Date, now: Date = Date()) -> String {
        let s = date.timeIntervalSince(now)
        if s <= 0 { return "now" }
        if s < 3600 { return "in \(max(1, Int(s / 60))) min" }
        if s < 36 * 3600 { return "in \(Int((s / 3600).rounded())) h" }
        return "in \(Int((s / 86400).rounded())) days"
    }

    static func text(from date: Date, now: Date = Date()) -> String {
        let s = now.timeIntervalSince(date)
        if s < 60 { return "just now" }
        if s < 3600 { return "\(Int(s / 60)) min ago" }
        return "\(Int((s / 3600).rounded())) h ago"
    }
}
