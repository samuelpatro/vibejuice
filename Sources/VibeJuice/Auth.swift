import Foundation
import CryptoKit
import Security
import Synchronization

// MARK: - Credential views over a payload

struct ClaudeCredentials {
    let accessToken: String
    let expiresAt: Date?
    let subscriptionType: String?
    let rateLimitTier: String?
    /// Claude's current name for the plan ("Ultra"); the rate tier keeps the old "max_20x".
    let planDisplayName: String?
    /// "claude_team", "claude_max", …
    let organizationType: String?

    /// payload = {"claudeAiOauth": {...}, "oauthAccount": {...}}
    init?(payload: Data) {
        guard let root = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty else { return nil }
        accessToken = token
        expiresAt = (oauth["expiresAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
        subscriptionType = oauth["subscriptionType"] as? String
        rateLimitTier = oauth["rateLimitTier"] as? String
        let account = root["oauthAccount"] as? [String: Any]
        planDisplayName = (account?["planDisplayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        organizationType = account?["organizationType"] as? String
    }

    var planLabel: String? {
        if let planDisplayName { return planDisplayName }
        // Team seats carry a Max-style rate tier but aren't Max plans.
        if organizationType == "claude_team" || subscriptionType?.lowercased() == "team" { return "Team" }
        let tier = (rateLimitTier ?? "").lowercased()
        let sub = (subscriptionType ?? "").lowercased()
        if tier.contains("20x") { return "Max 20x" }
        if tier.contains("5x") { return "Max 5x" }
        if sub.isEmpty { return nil }
        return sub.prefix(1).uppercased() + sub.dropFirst()
    }
}

private enum ISO8601 {
    private static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let plain = Date.ISO8601FormatStyle()

    static func parse(_ s: String) -> Date? {
        (try? fractional.parse(s)) ?? (try? plain.parse(s))
    }
}

struct CodexCredentials {
    let accessToken: String
    let accountId: String?
    let email: String?
    let planType: String?
    let renewsAt: Date?
    /// The access token's own `exp`. Past it every usage call is a guaranteed 401.
    let expiresAt: Date?

    /// payload = the full auth.json
    init?(payload: Data) {
        guard let root = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let tokens = root["tokens"] as? [String: Any],
              let access = tokens["access_token"] as? String, !access.isEmpty else { return nil }
        accessToken = access
        accountId = tokens["account_id"] as? String
        expiresAt = (JWT.payload(access)?["exp"] as? Double).map { Date(timeIntervalSince1970: $0) }
        var mail: String?, plan: String?, until: Date?
        if let idToken = tokens["id_token"] as? String, let claims = JWT.payload(idToken) {
            mail = claims["email"] as? String
            let auth = claims["https://api.openai.com/auth"] as? [String: Any]
            plan = auth?["chatgpt_plan_type"] as? String
            if let s = auth?["chatgpt_subscription_active_until"] as? String {
                until = ISO8601.parse(s)
            }
        }
        email = mail
        planType = plan
        renewsAt = until
    }

    init(planType: String?) { accessToken = ""; accountId = nil; email = nil; self.planType = planType; renewsAt = nil; expiresAt = nil }

    var planLabel: String? {
        guard let p = planType?.lowercased(), !p.isEmpty else { return nil }
        switch p {
        case "prolite", "pro_lite", "pro-lite": return "Pro 5x"
        case "pro": return "Pro 20x"
        case "plus": return "Plus"
        case "team": return "Team"
        case "business": return "Business"
        case "enterprise": return "Enterprise"
        case "free": return "Free"
        default: return p.prefix(1).uppercased() + p.dropFirst()
        }
    }
}

struct GrokCredentials {
    let key: String
    let userId: String?
    let email: String?
    let name: String?
    let expiresAt: Date?

    /// payload = the full ~/.grok/auth.json: one entry per issuer, keyed by issuer::client id.
    init?(payload: Data) {
        guard let root = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let entry = root.values.compactMap({ $0 as? [String: Any] }).first(where: { ($0["key"] as? String)?.isEmpty == false }),
              let key = entry["key"] as? String else { return nil }
        self.key = key
        userId = entry["user_id"] as? String
        email = entry["email"] as? String
        name = entry["first_name"] as? String
        expiresAt = (entry["expires_at"] as? String).flatMap(ISO8601.parse)
    }
}

// MARK: - Main login slots (what the CLIs actually read)

struct MainLogin: Sendable {
    let email: String
    let payload: Data
}

/// The three CLIs' main login slots plus the vault, read and written as a unit. All calls run on
/// one serial queue, so a switch and a scan can never interleave and a scan always sees the
/// state after the write that preceded it.
enum Logins {
    struct Entry: Sendable { let provider: Provider; let email: String; let payload: Data }
    struct Scan: Sendable { let vault: [Entry]; let active: [Provider: String]; let installed: Set<Provider> }

    private static let queue = DispatchQueue(label: "dev.samuel.vibejuice.logins", qos: .userInitiated)

    /// Saves each CLI's current login into the vault, then lists the vault.
    static func scan() async -> Scan {
        await withCheckedContinuation { c in queue.async { c.resume(returning: scanNow()) } }
    }

    /// Snapshots the login being left (its CLI may have refreshed the token), then installs
    /// `payload` as the main login, the way /login would.
    static func activate(_ provider: Provider, payload: Data) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    // If the snapshot fails the switch is aborted: overwriting the slot would lose
                    // the newest token of the login being left.
                    if let main = readMain(provider), hasCredentials(provider, main.payload) {
                        try Vault.save(provider, email: main.email, payload: main.payload)
                    }
                    try writeMain(provider, payload)
                    c.resume()
                } catch { c.resume(throwing: error) }
            }
        }
    }

    /// Vault edits go through the same queue so they never interleave with a scan.
    static func forget(_ provider: Provider, email: String) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async { c.resume(with: Result { try Vault.delete(provider, email: email) }) }
        }
    }

    static func restore(_ provider: Provider, email: String, payload: Data) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async { c.resume(with: Result { try Vault.save(provider, email: email, payload: payload) }) }
        }
    }

    static func scanNow() -> Scan {
        Log.line("reload start")
        var active: [Provider: String] = [:]
        var current: [Entry] = []
        for p in Provider.allCases {
            if let main = readMain(p) {
                // A CLI that failed to refresh leaves a stub without tokens behind. That stub must
                // not replace the vault's last good snapshot, which may still renew.
                if hasCredentials(p, main.payload) {
                    current.append(Entry(provider: p, email: main.email, payload: main.payload))
                } else {
                    Log.line("\(p.rawValue) main: signed out")
                }
                active[p] = main.email.lowercased()
            } else {
                Log.line("\(p.rawValue) main: none")
            }
        }
        // The vault is listed first so each login is compared with what it already holds: a
        // reload with nothing new writes nothing, a rotated token is still saved.
        var vault = Vault.list().map { Entry(provider: $0.0, email: $0.1, payload: $0.2) }
        for entry in unsaved(current, in: vault) {
            guard (try? Vault.save(entry.provider, email: entry.email, payload: entry.payload)) != nil else { continue }
            vault = merged(entry, into: vault)
        }
        return Scan(vault: vault, active: active, installed: Installed.detect())
    }

    /// The current logins the vault does not already hold with the same content.
    static func unsaved(_ current: [Entry], in vault: [Entry]) -> [Entry] {
        current.filter { c in
            !vault.contains { $0.provider == c.provider && $0.email == c.email.lowercased() && Vault.same($0.payload, c.payload) }
        }
    }

    /// `vault` after `entry` was saved, in the form the next list returns it.
    static func merged(_ entry: Entry, into vault: [Entry]) -> [Entry] {
        let saved = Entry(provider: entry.provider, email: entry.email.lowercased(), payload: Vault.stored(entry.payload))
        return vault.filter { !($0.provider == saved.provider && $0.email == saved.email) } + [saved]
    }

    static func readMain(_ p: Provider) -> MainLogin? {
        switch p { case .claude: ClaudeMain.read(); case .codex: CodexMain.read(); case .grok: GrokMain.read() }
    }

    static func writeMain(_ p: Provider, _ payload: Data) throws {
        switch p { case .claude: try ClaudeMain.write(payload); case .codex: try CodexMain.write(payload); case .grok: try GrokMain.write(payload) }
    }

    /// Whether the payload carries a usable token, whatever else it says about the account.
    static func hasCredentials(_ p: Provider, _ payload: Data) -> Bool {
        switch p {
        case .claude: ClaudeCredentials(payload: payload) != nil
        case .codex: CodexCredentials(payload: payload) != nil
        case .grok: GrokCredentials(payload: payload) != nil
        }
    }

    static func planLabel(_ p: Provider, _ payload: Data) -> String? {
        switch p {
        case .claude: ClaudeCredentials(payload: payload)?.planLabel
        case .codex: CodexCredentials(payload: payload)?.planLabel
        case .grok: nil
        }
    }
}

enum ClaudeMain {
    static let service = "Claude Code-credentials"
    static let configFile = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")

    private struct FileStamp: Equatable, Sendable {
        let modified: Date
        let size: UInt64
    }
    private struct CachedAccount: Sendable {
        let stamp: FileStamp
        let email: String?
        let accountJSON: Data?
    }
    private static let accountCache = Mutex<[String: CachedAccount]>([:])

    static func read() -> MainLogin? {
        guard let data = Keychain.readCached(service: service, account: NSUserName()),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any] else { return nil }
        guard let (email, account) = readOAuthAccount(from: configFile) else { return nil }
        let payload = try? JSONSerialization.data(withJSONObject: ["claudeAiOauth": oauth, "oauthAccount": account])
        guard let payload else { return nil }
        return MainLogin(email: email, payload: payload)
    }

    /// Replaces the main login the way /login does: Keychain item plus oauthAccount in ~/.claude.json.
    static func write(_ payload: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let oauth = root["claudeAiOauth"] else { throw AuthError.badPayload }
        let item = try JSONSerialization.data(withJSONObject: ["claudeAiOauth": oauth])
        try Keychain.write(service: service, account: NSUserName(), value: String(decoding: item, as: UTF8.self))
        var config = readConfig(from: configFile)
        if let account = root["oauthAccount"] as? [String: Any], !account.isEmpty {
            config["oauthAccount"] = account
        }
        let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
        defer { accountCache.withLock { $0[configFile.path] = nil } }
        try data.write(to: configFile, options: .atomic)
    }

    /// Reads `oauthAccount` from `file`, reusing the cached snippet while modification date and
    /// file size are unchanged so a multi-megabyte `~/.claude.json` is not re-parsed every pass.
    static func readOAuthAccount(from file: URL, fm: FileManager = .default) -> (email: String, account: [String: Any])? {
        let path = file.path
        guard let stamp = fileStamp(at: path, fm: fm) else {
            accountCache.withLock { $0[path] = nil }
            return nil
        }
        if let hit = accountCache.withLock({ $0[path] }), hit.stamp == stamp {
            guard let email = hit.email, let json = hit.accountJSON,
                  let dict = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { return nil }
            return (email, dict)
        }
        let config = readConfig(from: file)
        let account = config["oauthAccount"] as? [String: Any] ?? [:]
        let email = (account["emailAddress"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let accountJSON = email != nil ? (try? JSONSerialization.data(withJSONObject: account)) : nil
        accountCache.withLock { $0[path] = CachedAccount(stamp: stamp, email: email, accountJSON: accountJSON) }
        guard let email else { return nil }
        return (email, account)
    }

    private static func fileStamp(at path: String, fm: FileManager) -> FileStamp? {
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              let modified = attrs[.modificationDate] as? Date,
              let size = (attrs[.size] as? NSNumber)?.uint64Value else { return nil }
        return FileStamp(modified: modified, size: size)
    }

    private static func readConfig(from file: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: file),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return root
    }
}

/// Codex keeps its login in CODEX_HOME/auth.json by default. With `cli_auth_credentials_store`
/// set to "keyring" or "auto" in config.toml it lives in the Keychain instead, as a generic
/// password with service "Codex Auth" and account "cli|<sha256 of the home path>". Auto mode
/// reads the Keychain first and falls back to the file, and saving to the Keychain deletes
/// the file, so writes mirror that.
enum CodexMain {
    static let home: URL = {
        if let env = ProcessInfo.processInfo.environment["CODEX_HOME"], !env.isEmpty { return URL(fileURLWithPath: env) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    }()
    static let authFile = home.appendingPathComponent("auth.json")
    static let keychainService = "Codex Auth"

    enum StoreMode: String { case file, keyring, auto, ephemeral }

    static var storeMode: StoreMode {
        guard let text = try? String(contentsOf: home.appendingPathComponent("config.toml"), encoding: .utf8) else { return .file }
        return storeMode(fromConfig: text)
    }

    /// `cli_auth_credentials_store = "keyring"  # comment` -> .keyring; anything else -> .file.
    static func storeMode(fromConfig toml: String) -> StoreMode {
        for line in toml.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("cli_auth_credentials_store") else { continue }
            let raw = t.split(separator: "=", maxSplits: 1).last.map(String.init) ?? ""
            let value = raw.split(separator: "#").first.map(String.init) ?? ""
            return StoreMode(rawValue: value.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'")).lowercased()) ?? .file
        }
        return .file
    }

    static var keychainAccount: String { keychainAccount(forHome: home) }

    /// Same key Codex derives: "cli|" plus the first 16 hex digits of SHA-256 over the canonical home path.
    static func keychainAccount(forHome home: URL) -> String {
        let canonical = home.resolvingSymlinksInPath().path
        let hex = SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
        return "cli|" + String(hex.prefix(16))
    }

    static func read() -> MainLogin? {
        let data: Data?
        switch storeMode {
        case .file: data = try? Data(contentsOf: authFile)
        case .keyring: data = Keychain.readCached(service: keychainService, account: keychainAccount)
        case .auto: data = Keychain.readCached(service: keychainService, account: keychainAccount) ?? (try? Data(contentsOf: authFile))
        case .ephemeral: data = nil
        }
        guard let data, let creds = CodexCredentials(payload: data), let email = creds.email else { return nil }
        return MainLogin(email: email, payload: data)
    }

    static func write(_ payload: Data) throws {
        guard CodexCredentials(payload: payload) != nil else { throw AuthError.badPayload }
        switch storeMode {
        case .keyring, .auto:
            try Keychain.write(service: keychainService, account: keychainAccount, value: String(decoding: payload, as: UTF8.self))
            try? FileManager.default.removeItem(at: authFile)
        case .file, .ephemeral:
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try payload.write(to: authFile, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authFile.path)
        }
    }
}

enum GrokMain {
    static let authFile = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".grok/auth.json")

    static func read() -> MainLogin? {
        guard let data = try? Data(contentsOf: authFile),
              let creds = GrokCredentials(payload: data), let email = creds.email else { return nil }
        return MainLogin(email: email, payload: data)
    }

    static func write(_ payload: Data) throws {
        guard GrokCredentials(payload: payload) != nil else { throw AuthError.badPayload }
        try payload.write(to: authFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authFile.path)
    }
}

enum AuthError: Error { case badPayload, keychain(String) }

// MARK: - Vault: every saved login, owned by this app

enum Vault {
    static let service = "dev.samuel.vibejuice.vault"
    private static let indexFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/VibeJuice/accounts.json")

    private static let legacyService = "dev.samuel.quotabench.vault"
    private static let legacyIndexFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/QuotaBench/accounts.json")

    private static func readIndex() -> [String] {
        let fm = FileManager.default
        if !fm.fileExists(atPath: indexFile.path), fm.fileExists(atPath: legacyIndexFile.path) {
            try? fm.createDirectory(at: indexFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.moveItem(at: legacyIndexFile, to: indexFile)
        }
        guard let data = try? Data(contentsOf: indexFile),
              let list = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return list
    }

    /// Leaves the file alone when it already says the same thing.
    private static func writeIndex(_ list: [String]) {
        guard let data = try? JSONEncoder().encode(Array(Set(list)).sorted()),
              data != (try? Data(contentsOf: indexFile)) else { return }
        try? FileManager.default.createDirectory(at: indexFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: indexFile, options: .atomic)
    }

    /// Payloads already read, each with the item's modification date at the time. A list reads
    /// an item again only once that date moves, so an unchanged vault costs no `security` call.
    private struct Cached: Sendable { let modified: Date; let payload: Data }
    private static let cache = Mutex<[String: Cached]>([:])

    /// The bytes the Keychain ends up holding for `payload` (see `Keychain.write`).
    static func stored(_ payload: Data) -> Data {
        Data(Keychain.singleLine(String(decoding: payload, as: UTF8.self)).utf8)
    }

    /// Same login content. Compared as JSON when both parse, since the vault keeps a compacted
    /// copy of the CLI's file and key order carries no meaning; bytes otherwise.
    static func same(_ a: Data, _ b: Data) -> Bool {
        if a == b { return true }
        guard let x = try? JSONSerialization.jsonObject(with: a), let y = try? JSONSerialization.jsonObject(with: b) else { return false }
        return (x as AnyObject).isEqual(y)
    }

    private static let legacyChecked = Mutex(false)

    /// Lists vault item names by attributes only (no data, so no permission dialog) and merges
    /// them into the index. Items still stored under the app's previous name are moved over once
    /// per launch. Returns the merged index and each current item's modification date.
    static func syncIndexWithKeychain() -> (names: [String], modified: [String: Date]) {
        var names: [String] = []
        var modified: [String: Date] = [:]
        let checkLegacy = legacyChecked.withLock { checked -> Bool in
            if checked { return false }
            checked = true
            return true
        }
        for svc in (checkLegacy ? [service, legacyService] : [service]) {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: svc,
                kSecReturnAttributes as String: true,
                kSecMatchLimit as String: kSecMatchLimitAll,
            ]
            var result: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
                  let items = result as? [[String: Any]] else { continue }
            let found = items.compactMap { $0[kSecAttrAccount as String] as? String }
            if svc == legacyService {
                for name in found {
                    guard let data = Keychain.read(service: legacyService, account: name) else { continue }
                    try? Keychain.write(service: service, account: name, value: String(decoding: data, as: UTF8.self))
                    Keychain.delete(service: legacyService, account: name)
                    Log.line("vault.migrate \(name.prefix(6))… ok")
                }
            } else {
                for item in items {
                    if let name = item[kSecAttrAccount as String] as? String, let date = item[kSecAttrModificationDate as String] as? Date {
                        modified[name] = date
                    }
                }
            }
            names += found
        }
        let existing = readIndex()
        let merged = Array(Set(existing + names)).sorted()
        if merged != existing { writeIndex(merged) }
        return (merged, modified)
    }

    /// Account names live in a small index file; the credential blobs live in the Keychain.
    static func list() -> [(Provider, String, Data)] {
        let (names, modified) = syncIndexWithKeychain()
        var reads = 0
        let out: [(Provider, String, Data)] = names.compactMap { acct in
            guard let sep = acct.firstIndex(of: ":"),
                  let provider = Provider(rawValue: String(acct[..<sep])) else { return nil }
            let date = modified[acct]
            if let date, let hit = cache.withLock({ $0[acct] }), hit.modified == date {
                return (provider, String(acct[acct.index(after: sep)...]), hit.payload)
            }
            reads += 1
            let data = Keychain.read(service: service, account: acct)
            guard let data else { cache.withLock { $0[acct] = nil }; return nil }
            cache.withLock { $0[acct] = date.map { Cached(modified: $0, payload: data) } }
            return (provider, String(acct[acct.index(after: sep)...]), data)
        }
        Log.line("vault.list count=\(names.count) read=\(reads)")
        return out
    }

    static func save(_ provider: Provider, email: String, payload: Data) throws {
        let account = "\(provider.rawValue):\(email.lowercased())"
        // Whatever the outcome, the next list reads this item afresh.
        defer { cache.withLock { $0[account] = nil } }
        do {
            try Keychain.write(service: service, account: account, value: String(decoding: payload, as: UTF8.self))
            writeIndex(readIndex() + [account])
            Log.line("vault.save \(provider.rawValue) ok")
        } catch {
            Log.line("vault.save \(provider.rawValue) failed: \(error)")
            throw error
        }
    }

    /// Throws when the item is still there afterwards; the index then keeps the account so a
    /// later sync cannot quietly resurrect it behind the user's back.
    static func delete(_ provider: Provider, email: String) throws {
        let account = "\(provider.rawValue):\(email.lowercased())"
        defer { cache.withLock { $0[account] = nil } }
        guard Keychain.delete(service: service, account: account) else { throw AuthError.keychain("could not delete \(provider.rawValue) login") }
        writeIndex(readIndex().filter { $0 != account })
    }
}

// MARK: - Helpers

/// Every Keychain operation goes through /usr/bin/security. Claude Code creates its item with that
/// tool, so the tool is on the item's access list and reads never show the permission dialog,
/// even after Claude Code rewrites the item on a token refresh.
enum Keychain {
    private struct CacheKey: Hashable, Sendable {
        let service: String
        let account: String
    }
    private struct CachedItem: Sendable {
        let modified: Date
        let data: Data
    }
    private static let cache = Mutex<[CacheKey: CachedItem]>([:])

    enum LookupResult: Equatable, Sendable {
        case missing
        case modified(Date)
        case unknown
    }

    /// Reads an item's modification date by attributes only (no secret data, so no permission
    /// dialog and no `/usr/bin/security` subprocess).
    static func lookupModificationDate(service: String, account: String) -> LookupResult {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return .missing }
        guard status == errSecSuccess,
              let attrs = result as? [String: Any],
              let date = attrs[kSecAttrModificationDate as String] as? Date else { return .unknown }
        return .modified(date)
    }

    /// Reads a Keychain item, returning the cached bytes while its modification date has not
    /// moved and returning `nil` immediately when absent — zero `/usr/bin/security` spawns on
    /// unchanged reloads.
    static func readCached(service: String, account: String) -> Data? {
        readCached(service: service, account: account, lookup: lookupModificationDate, fetch: read)
    }

    static func readCached(
        service: String,
        account: String,
        lookup: (String, String) -> LookupResult,
        fetch: (String, String) -> Data?
    ) -> Data? {
        let key = CacheKey(service: service, account: account)
        switch lookup(service, account) {
        case .missing:
            cache.withLock { $0[key] = nil }
            return nil
        case .modified(let date):
            if let hit = cache.withLock({ $0[key] }), hit.modified == date {
                return hit.data
            }
            let data = fetch(service, account)
            cache.withLock { $0[key] = data.map { CachedItem(modified: date, data: $0) } }
            return data
        case .unknown:
            cache.withLock { $0[key] = nil }
            return fetch(service, account)
        }
    }

    static func invalidateCache(service: String, account: String) {
        cache.withLock { $0[CacheKey(service: service, account: account)] = nil }
    }

    static func read(service: String, account: String) -> Data? {
        let r = run(["find-generic-password", "-a", account, "-s", service, "-w"])
        Log.line("keychain.read \(service) status=\(r.status) bytes=\(r.stdout.count)")
        guard r.status == 0 else { return nil }
        var text = String(decoding: r.stdout, as: UTF8.self)
        if text.hasSuffix("\n") { text.removeLast() }
        // `-w` prints values that aren't plain text as hex; JSON is plain, but handle both.
        if !text.hasPrefix("{"), let hex = Data(hex: text) { return hex }
        return Data(text.utf8)
    }

    /// Update in place when the item exists (no access-list change, so no dialog); create it with
    /// /usr/bin/security on the access list when it doesn't. Passing `-T` on an update rewrites
    /// the access list and that is what triggers the permission dialog every time.
    /// `security -i` reads one command per line and truncates lines past about 4 KB.
    static let interactiveLineLimit = 3900

    /// The secret travels on `security -i`'s stdin, never in argv, where any process of the same
    /// user could read it. Payloads too long for one interactive line (Codex carries JWTs) fall
    /// back to argv, the exposure being that user's own processes for a few milliseconds.
    static func write(service: String, account: String, value: String) throws {
        defer { invalidateCache(service: service, account: account) }
        let exists = run(["find-generic-password", "-a", account, "-s", service]).status == 0
        let flat = singleLine(value)
        var line = "add-generic-password \(exists ? "-U " : "")-a \(quoted(account)) -s \(quoted(service)) -w \(quoted(flat))"
        if !exists { line += " -T /usr/bin/security" }
        let r: Shell.Result
        if line.utf8.count <= interactiveLineLimit {
            r = run(["-i"], stdin: Data((line + "\n").utf8))
        } else {
            var args = ["add-generic-password"] + (exists ? ["-U"] : []) + ["-a", account, "-s", service, "-w", flat]
            if !exists { args += ["-T", "/usr/bin/security"] }
            r = run(args)
        }
        // stderr of `-i` echoes the command, so only the status is reported.
        if r.status != 0 { throw AuthError.keychain("security exited \(r.status)") }
    }

    /// JSON with newlines re-serialized compactly (whitespace between tokens carries no meaning);
    /// anything else with newlines is left alone and will fail loudly.
    static func singleLine(_ value: String) -> String {
        guard value.contains("\n"), let obj = try? JSONSerialization.jsonObject(with: Data(value.utf8)),
              let data = try? JSONSerialization.data(withJSONObject: obj) else { return value }
        return String(decoding: data, as: UTF8.self)
    }

    /// Double-quoted token for `security -i`, which unescapes backslashes and quotes.
    static func quoted(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    @discardableResult
    static func delete(service: String, account: String) -> Bool {
        defer { invalidateCache(service: service, account: account) }
        let r = run(["delete-generic-password", "-a", account, "-s", service])
        Log.line("keychain.delete \(service) status=\(r.status)")
        return r.status == 0
    }

    private static func run(_ args: [String], stdin input: Data? = nil) -> Shell.Result {
        Shell.run("/usr/bin/security", args, stdin: input)
    }
}

extension Data {
    init?(hex: String) {
        let chars = Array(hex)
        guard !chars.isEmpty, chars.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let b = UInt8(String(chars[i...i + 1]), radix: 16) else { return nil }
            bytes.append(b)
            i += 2
        }
        self.init(bytes)
    }
}

enum JWT {
    static func payload(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

/// Appended diagnostics, status codes and counts only.
enum Log {
    static let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/VibeJuice/app.log")
    /// One serial queue: the caller (often the main actor) never waits on the file.
    private static let queue = DispatchQueue(label: "dev.samuel.vibejuice.log", qos: .utility)

    /// A short, fixed-shape description for the log: no response bodies, no userInfo dumps.
    static func describe(_ error: Error) -> String {
        if let u = error as? URLError { return "network \(u.code.rawValue)" }
        if let e = error as? UsageError { return e.description }
        if let e = error as? LocalizedError, let d = e.errorDescription { return d }
        return String(describing: type(of: error))
    }

    static func line(_ text: String) {
        let stamp = Date().formatted(.dateTime.hour().minute().second())
        let data = Data("\(stamp) \(text)\n".utf8)
        queue.async {
            prepare()
            if let h = try? FileHandle(forWritingTo: file) {
                let writtenSize: UInt64?
                if let end = try? h.seekToEnd(), (try? h.write(contentsOf: data)) != nil {
                    writtenSize = end + UInt64(data.count)
                } else {
                    writtenSize = nil
                }
                try? h.close()
                if let size = writtenSize, size > rotateBytes, rotate(file, over: rotateBytes) { CrashLog.reopen() }
            } else { try? data.write(to: file) }
        }
    }

    /// Past this size the log moves to app.log.1, replacing the previous one, so the two stay
    /// around 2 MB however long the app runs.
    static let rotateBytes: UInt64 = 1_000_000

    /// Rotates an oversized log left by the last run, once, before the first line and before
    /// CrashLog opens the file.
    private static let launched: Void = {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        rotate(file, over: rotateBytes)
    }()

    static func prepare() { launched }

    /// Moves `file` to `<file>.1` when it is larger than `limit`. Returns whether it moved.
    @discardableResult
    static func rotate(_ file: URL, over limit: UInt64) -> Bool {
        let fm = FileManager.default
        guard let size = (try? fm.attributesOfItem(atPath: file.path))?[.size] as? NSNumber, size.uint64Value > limit else { return false }
        let old = file.appendingPathExtension("1")
        try? fm.removeItem(at: old)
        return (try? fm.moveItem(at: file, to: old)) != nil
    }
}
