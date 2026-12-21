import Foundation
import AppKit
import ServiceManagement

/// UI state and orchestration for the popover. Keychain and file IO (`Logins`), process scans
/// (`Sessions`) and usage requests (`UsageClient`) all run off the main actor; only their
/// results land here, so the popover never stalls on a `security` call or an `lsof`.
@MainActor
@Observable
final class Store {
    var accounts: [Account] = []
    var refreshing = false
    var lastRefresh: Date?
    var notice: String?
    /// Sessions that were running when the login changed; they keep the old account until restarted.
    var pendingRestart: PendingRestart?
    var autoSwitch: Bool = UserDefaults.standard.bool(forKey: "autoSwitch") {
        didSet {
            UserDefaults.standard.set(autoSwitch, forKey: "autoSwitch")
            if autoSwitch { Task { await autoSwitchIfNeeded() } }
        }
    }
    /// Shows the smallest active headroom as text next to the menu bar glass.
    var showPercent: Bool = UserDefaults.standard.bool(forKey: "showPercent") {
        didSet { UserDefaults.standard.set(showPercent, forKey: "showPercent") }
    }
    /// Newer GitHub release than the running build, if any.
    var update: Update?
    /// Whether this app is registered as a login item. Stored so the menu toggle updates.
    var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled
    /// The login most recently forgotten, kept while its notice is up so it can be restored.
    var undoable: Account?

    struct Update { let version: String; let url: URL }

    /// Automatic refreshes leave an active account alone this long after its last fetch, so
    /// it is fetched on every 5-minute pass.
    nonisolated static let activeRefreshAge: TimeInterval = 60
    /// Nobody is spending an inactive account's quota from this Mac, so every half hour will do.
    /// Just under 30 minutes, so the sixth 5-minute pass catches it rather than the seventh.
    nonisolated static let inactiveRefreshAge: TimeInterval = 29 * 60
    /// Grok's subscription tier rarely changes; fetching it daily (and on manual refresh) cuts
    /// automatic Grok requests in half.
    nonisolated static let planRefreshAge: TimeInterval = 24 * 3600

    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var updateTimer: Timer?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var pendingReloadForce: Bool?
    @ObservationIgnored private var wakeTask: Task<Void, Never>?

    init() {
        TokenRefresh.sweep()
        reload()
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.reload() }
        }
        // Neither needs to fire on the dot; tolerance lets macOS batch the wakeup with others.
        timer?.tolerance = 30
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.scheduleWakeReload() }
        }
        Task { await checkForUpdate() }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 86400, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.checkForUpdate() }
        }
        updateTimer?.tolerance = 3600
    }

    /// Waits briefly after wake so Wi-Fi can associate before fetching usage, avoiding spurious
    /// offline errors and letting an overdue timer pass settle first.
    private func scheduleWakeReload() {
        wakeTask?.cancel()
        wakeTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            reload()
        }
    }

    func accounts(for provider: Provider) -> [Account] {
        accounts.filter { $0.provider == provider }.sorted { a, b in
            if a.isActive != b.isActive { return a.isActive }
            return a.email.lowercased() < b.email.lowercased()
        }
    }

    /// CLIs found on this Mac; every provider until the first scan reports.
    var installed: Set<Provider> = Set(Provider.allCases)

    /// Sections worth showing: a provider with a saved login or an installed CLI. With none of
    /// either, all three stay visible so there is still a way to sign in.
    var visibleProviders: [Provider] { Provider.visible(installed: installed, accounts: accounts) }

    func activeAccount(for provider: Provider) -> Account? {
        accounts.first { $0.provider == provider && $0.isActive }
    }

    // MARK: Load

    /// Captures whatever is signed in right now into the vault, lists the vault, then refreshes
    /// usage. Overlapping calls are coalesced into one follow-up pass so simultaneous timer/wake
    /// triggers never run duplicate rescans. Automatic reloads (launch, timer, wake) fetch only
    /// the accounts that are `due`; a user's click (`force`) always fetches everything.
    func reload(force: Bool = false) {
        if reloadTask != nil {
            pendingReloadForce = (pendingReloadForce ?? false) || force
            return
        }
        reloadTask = Task {
            var currentForce = force
            while true {
                pendingReloadForce = nil
                await rescan()
                await refreshAll(force: currentForce)
                guard let nextForce = pendingReloadForce else { break }
                currentForce = nextForce
            }
            reloadTask = nil
        }
    }

    /// Reads the logins off the main actor and rebuilds `accounts`, keeping known usage.
    private func rescan() async {
        let scan = await Logins.scan()
        var next: [Account] = []
        for entry in scan.vault {
            let id = Account.id(entry.provider, entry.email)
            let existing = accounts.first { $0.id == id }
            let isActive = scan.active[entry.provider] == entry.email.lowercased()
            next.append(Store.mergeAccount(existing: existing, entry: entry, isActive: isActive))
        }
        if accounts != next { accounts = next }
        if installed != scan.installed { installed = scan.installed }
        Log.line("reload done accounts=\(next.count) active=\(scan.active.count) installed=\(scan.installed.map(\.rawValue).sorted())")
    }

    /// Merges a scanned vault entry into its existing account (if any). When the credential
    /// payload changed (fresh sign-in or token rotation), stale error/expiry/backoff state is
    /// cleared so the new credentials are fetched on the next pass.
    nonisolated static func mergeAccount(existing: Account?, entry: Logins.Entry, isActive: Bool) -> Account {
        let payloadChanged = existing.map { $0.payload != entry.payload } ?? true
        var a = existing ?? Account(provider: entry.provider, email: entry.email, payload: entry.payload)
        a.isActive = isActive
        if payloadChanged {
            a.payload = entry.payload
            if existing != nil {
                if case .ok = a.status {} else { a.status = .loading }
                a.updatedAt = nil
                a.rateLimitedUntil = nil
                a.rateLimitStrikes = 0
                a.errorBackoffUntil = nil
                a.errorStrikes = 0
                a.manualResetsUnsupported = false
                a.planCheckedAt = nil
            }
            if let label = Logins.planLabel(entry.provider, entry.payload) { a.plan = label }
            if entry.provider == .codex { a.renewsAt = CodexCredentials(payload: entry.payload)?.renewsAt }
        } else if a.plan == nil {
            a.plan = Logins.planLabel(entry.provider, entry.payload)
        }
        return a
    }

    /// Refreshes every account. A call while one is already running is skipped, and `refreshing`
    /// is always cleared on exit, so the flag (and the spinner it drives) can never stick. Each
    /// request has a 30-second resource timeout, so this cannot hang across sleep.
    func refreshAll(force: Bool = false) async {
        // A call during a running pass is not dropped: it is folded into one more pass afterwards,
        // so a click during the timer's refresh, or the refresh after an auto-switch, still lands.
        if refreshing { pendingPass = (pendingPass ?? false) || force; return }
        var force = force
        defer { if refreshing { refreshing = false } }
        repeat {
            pendingPass = nil
            let due = Store.due(accounts, force: force)
            guard !due.isEmpty else {
                force = pendingPass ?? false
                continue
            }
            if !refreshing { refreshing = true }
            Log.line("refresh start accounts=\(due.count)/\(accounts.count)")
            let forced = force
            await withTaskGroup(of: Void.self) { group in
                for a in due { group.addTask { await self.refresh(a.id, force: forced) } }
            }
            lastRefresh = Date()
            Log.line("refresh done")
            if autoSwitch { await autoSwitchIfNeeded() }
            sendAlerts()
            force = pendingPass ?? false
        } while pendingPass != nil
    }

    @ObservationIgnored private var pendingPass: Bool?

    /// Accounts a pass fetches. A forced pass takes all of them; an automatic one skips accounts
    /// that cannot make progress without a new login (`.signedOut`, `.renewing`, non-renewable
    /// `.expired`), those backing off a 429 or repeated server errors, and those fetched more
    /// recently than their refresh age.
    nonisolated static func due(_ accounts: [Account], force: Bool, now: Date = Date()) -> [Account] {
        if force { return accounts }
        return accounts.filter { a in
            switch a.status {
            case .signedOut, .renewing: return false
            case .expired where !a.provider.canRenewToken: return false
            default: break
            }
            if let until = a.rateLimitedUntil, until > now { return false }
            if let until = a.errorBackoffUntil, until > now { return false }
            let age = a.updatedAt.map { now.timeIntervalSince($0) } ?? .infinity
            return age >= (a.isActive ? activeRefreshAge : inactiveRefreshAge)
        }
    }

    /// How long automatic passes skip an account after its `strikes`-th 429 in a row: 10
    /// minutes doubling up to 2 hours, or the server's Retry-After when longer (capped at 6 hours
    /// so a bogus header cannot silence an account for days).
    nonisolated static func rateLimitBackoff(strikes: Int, retryAfter: TimeInterval?) -> TimeInterval {
        let doubling = min(600 * pow(2, Double(max(0, strikes - 1))), 7200)
        return max(doubling, min(retryAfter ?? 0, 6 * 3600))
    }

    /// How long automatic passes back off after `strikes` consecutive server/payload errors:
    /// 5 minutes doubling up to 1 hour. Network errors are not backed off so offline recovery
    /// happens on the next pass.
    nonisolated static func errorBackoff(strikes: Int) -> TimeInterval {
        min(300 * pow(2, Double(max(0, strikes - 1))), 3600)
    }

    /// Whether a refresh should call Grok's secondary `/user?include=subscription` endpoint.
    nonisolated static func shouldFetchGrokPlan(_ account: Account, force: Bool, now: Date = Date()) -> Bool {
        if force { return true }
        guard let checked = account.planCheckedAt else { return true }
        return now.timeIntervalSince(checked) >= planRefreshAge
    }

    /// Whether a refresh should probe Codex's secondary `wham/rate-limit-reset-credits` endpoint.
    nonisolated static func shouldFetchCodexManualResets(_ account: Account, force: Bool) -> Bool {
        force || !account.manualResetsUnsupported
    }

    /// Posts the notifications that are due and records them so each goes out once.
    private func sendAlerts() {
        let defaults = UserDefaults.standard
        let seenTokenMax = defaults.stringArray(forKey: Alerts.tokenMaxKey) ?? []
        let seenLowQuota = defaults.stringArray(forKey: Alerts.lowQuotaKey) ?? []
        let dueTokenMax = Alerts.tokenMax(accounts, seen: seenTokenMax)
        let dueLowQuota = Alerts.lowQuota(accounts, seen: seenLowQuota)
        if !dueTokenMax.isEmpty {
            dueTokenMax.forEach(Notifier.post)
            defaults.set(Alerts.remember(seenTokenMax, sent: dueTokenMax), forKey: Alerts.tokenMaxKey)
        }
        if !dueLowQuota.isEmpty {
            dueLowQuota.forEach(Notifier.post)
            defaults.set(Alerts.remember(seenLowQuota, sent: dueLowQuota), forKey: Alerts.lowQuotaKey)
        }
    }

    func refresh(_ id: String, force: Bool = false) async {
        guard let idx = accounts.firstIndex(where: { $0.id == id }) else { return }
        let account = accounts[idx]
        let result: Result<UsageResult, Error>
        switch account.provider {
        case .claude:
            guard let creds = ClaudeCredentials(payload: account.payload) else { update(id) { $0.status = .signedOut }; return }
            if deadSessions[id] == account.payload { update(id) { $0.status = .signedOut }; return }
            let alreadyExpired: Bool = if case .expired = account.status { true } else { false }
            if (creds.expiresAt.map { $0 < Date() } ?? false) || (!force && alreadyExpired) {
                update(id) { $0.plan = creds.planLabel }
                renewToken(account)
                return
            }
            do { result = .success(try await UsageClient.claude(creds)) } catch { result = .failure(error) }
        case .codex:
            guard let creds = CodexCredentials(payload: account.payload) else { update(id) { $0.status = .signedOut }; return }
            // Codex can't be renewed from here; an expired access token needs no request to know.
            if let exp = creds.expiresAt, exp < Date() { update(id) { $0.status = .expired }; return }
            let fetchResets = Store.shouldFetchCodexManualResets(account, force: force)
            do { result = .success(try await UsageClient.codex(creds, fetchManualResets: fetchResets)) } catch { result = .failure(error) }
        case .grok:
            guard let creds = GrokCredentials(payload: account.payload) else { update(id) { $0.status = .signedOut }; return }
            if let exp = creds.expiresAt, exp < Date() { update(id) { $0.status = .expired }; return }
            let fetchPlan = Store.shouldFetchGrokPlan(account, force: force)
            do { result = .success(try await UsageClient.grok(creds, fetchPlan: fetchPlan)) } catch { result = .failure(error) }
        }
        update(id) { a in
            switch result {
            case .success(let r):
                a.status = .ok(r.windows)
                if r.planChecked {
                    a.plan = r.plan
                    a.planCheckedAt = Date()
                } else if let p = r.plan {
                    a.plan = p
                }
                if r.manualResetsUnsupported {
                    a.manualResetsUnsupported = true
                    a.manualResets = nil
                } else if let resets = r.manualResets {
                    a.manualResets = resets
                    a.manualResetsUnsupported = false
                } else if !a.manualResetsUnsupported {
                    a.manualResets = nil
                }
                a.updatedAt = Date()
                a.rateLimitedUntil = nil
                a.rateLimitStrikes = 0
                a.errorBackoffUntil = nil
                a.errorStrikes = 0
            case .failure(let e):
                Log.line("refresh \(a.provider.rawValue) failed: \(Log.describe(e))")
                if case UsageError.unauthorized = e {
                    a.status = .expired
                    a.errorBackoffUntil = nil
                    a.errorStrikes = 0
                }
                else if case UsageError.rateLimited(let retryAfter) = e {
                    // Keep the last good meters, they are still true, and back off: asking again
                    // on the next pass only earns another 429.
                    a.rateLimitStrikes += 1
                    let wait = Store.rateLimitBackoff(strikes: a.rateLimitStrikes, retryAfter: retryAfter)
                    a.rateLimitedUntil = Date().addingTimeInterval(wait)
                    Log.line("refresh \(a.provider.rawValue) backs off \(Int(wait))s")
                    if case .ok = a.status {} else { a.status = .error("Rate limited, retrying later") }
                }
                else if case UsageError.http(let code, _) = e {
                    a.errorStrikes += 1
                    let wait = Store.errorBackoff(strikes: a.errorStrikes)
                    a.errorBackoffUntil = Date().addingTimeInterval(wait)
                    a.status = .error("HTTP \(code)")
                }
                else if case UsageError.badPayload = e {
                    a.errorStrikes += 1
                    let wait = Store.errorBackoff(strikes: a.errorStrikes)
                    a.errorBackoffUntil = Date().addingTimeInterval(wait)
                    a.status = .error("Request failed")
                }
                else { a.status = .error((e as? URLError)?.localizedDescription ?? "Request failed") }
            }
        }
        // A 401 before the stored expiry means the access token was replaced or revoked; the
        // CLI can usually get a new one (throttled like any automatic renewal).
        if account.provider == .claude, case .failure(let e) = result, case UsageError.unauthorized = e { renewToken(account) }
    }

    // MARK: Token refresh

    @ObservationIgnored private var renewing: Set<String> = []
    @ObservationIgnored private var renewAttempts: [String: Date] = [:]
    /// Payloads whose refresh token Claude Code rejected. Never retried automatically; a new
    /// sign-in changes the payload and clears the entry by mismatch.
    @ObservationIgnored private var deadSessions: [String: Data] = [:]

    /// Has Claude Code refresh an expired login (see `TokenRefresh`). Automatic attempts happen at
    /// most once an hour per account; `force` is the user's right-click.
    func renewToken(_ account: Account, force: Bool = false) {
        let id = account.id
        guard account.provider == .claude, !renewing.contains(id) else { return }
        guard force || renewAttempts[id].map({ Date().timeIntervalSince($0) > 3600 }) ?? true else {
            let until = renewAttempts[id]?.addingTimeInterval(3600)
            update(id) { $0.status = .expired; $0.errorBackoffUntil = until }
            return
        }
        renewing.insert(id)
        renewAttempts[id] = Date()
        update(id) { $0.status = .renewing }
        Log.line("token refresh start active=\(account.isActive)")
        let payload = account.payload, active = account.isActive
        Task {
            defer { renewing.remove(id) }
            do {
                let fresh = try await TokenRefresh.claude(payload: payload, accountId: id)
                // Forgotten while renewing: do not put it back.
                guard accounts.contains(where: { $0.id == id }) else { return }
                try await Logins.restore(account.provider, email: account.email, payload: fresh)
                // The CLI's own slot gets the renewed login too, so a stub it left after a failed
                // refresh of its own is replaced and the next `claude` works again.
                if active { try await Logins.activate(account.provider, payload: fresh) }
                update(id) {
                    $0.payload = fresh
                    $0.status = .loading
                    $0.errorBackoffUntil = nil
                    $0.errorStrikes = 0
                }
                await rescan()
                await refresh(id)
            } catch TokenRefresh.Failure.sessionExpired {
                Log.line("token refresh failed: session expired")
                deadSessions[id] = payload
                update(id) { $0.status = .signedOut; $0.errorBackoffUntil = nil }
                if force { show("\(account.displayName) needs a new sign-in. Its saved login can no longer be renewed.") }
            } catch {
                Log.line("token refresh failed: \(Log.describe(error))")
                update(id) { $0.status = .expired; $0.errorBackoffUntil = Date().addingTimeInterval(3600) }
                // Automatic attempts fail quietly; the row already says what is wrong.
                if force { show("Couldn't refresh \(account.displayName): \(error.localizedDescription)") }
            }
        }
    }

    private func update(_ id: String, _ body: (inout Account) -> Void) {
        guard let idx = accounts.firstIndex(where: { $0.id == id }) else { return }
        body(&accounts[idx])
    }

    // MARK: Switching

    @ObservationIgnored private var switching: Set<Provider> = []

    /// Same effect as running /login and picking this account: the main login changes and
    /// every new `claude` / `codex` uses it. Claude Code sessions pick it up live; Codex and
    /// Grok sessions keep theirs until restarted, so those get a restart offer.
    func activate(_ account: Account) {
        guard !account.isActive else { return }
        Task { _ = await performActivate(account) }
    }

    @discardableResult
    private func performActivate(_ account: Account) async -> Bool {
        guard !account.isActive, !switching.contains(account.provider) else { return false }
        switching.insert(account.provider)
        defer { switching.remove(account.provider) }
        do { try await Logins.activate(account.provider, payload: account.payload) }
        catch { show("Switch failed: \(error)"); return false }
        await rescan()
        let provider = account.provider
        let running = provider.adoptsLoginLive ? [] : await Task.detached { Sessions.running(for: provider) }.value
        pendingRestart = running.isEmpty ? nil : PendingRestart(provider: provider, account: account.displayName, sessions: running)
        let tail = provider.adoptsLoginLive
            ? " Running sessions switch on their next request."
            : running.isEmpty ? "" : " \(running.count) running session\(running.count == 1 ? "" : "s") still use the old account."
        show("\(provider.tool) is now signed in as \(account.displayName).\(tail)")
        await refreshAll()
        return true
    }

    func dismissRestart() {
        pendingRestart = nil
        notice = nil
        undoable = nil
    }

    func restartPendingSessions() {
        guard let pending = pendingRestart else { return }
        pendingRestart = nil
        noticeTask?.cancel(); notice = nil
        Task {
            await Task.detached { await Sessions.restart(pending) }.value
            show("Restarted \(pending.sessions.count) \(pending.provider.tool) session\(pending.sessions.count == 1 ? "" : "s") as \(pending.account).")
        }
    }

    /// When the active account is spent, move to the account with the most headroom.
    func autoSwitchIfNeeded() async {
        for p in Provider.allCases {
            guard let (current, best) = AutoSwitch.move(among: accounts(for: p)) else { continue }
            guard await performActivate(best) else { continue }
            Notifier.post(title: "\(p.tool) switched account",
                          body: "\(current.displayName) hit its limit. Signed in as \(best.displayName)."
                                + (p.adoptsLoginLive ? "" : " Restart open sessions to pick it up."))
        }
    }

    /// Removes a saved login. Undoable while the notice is up, so no confirmation dialog.
    func forget(_ account: Account) {
        guard !account.isActive else { show("Sign in to another account first, then forget this one."); return }
        accounts.removeAll { $0.id == account.id }
        show("Forgot \(account.displayName).")
        undoable = account
        Task {
            do { try await Logins.forget(account.provider, email: account.email) }
            catch {
                if !accounts.contains(where: { $0.id == account.id }) { accounts.append(account) }
                undoable = nil
                show("Couldn't forget \(account.displayName): \(error.localizedDescription)")
            }
        }
    }

    func undoForget() {
        guard let account = undoable else { return }
        if !accounts.contains(where: { $0.id == account.id }) { accounts.append(account) }
        show("Restored \(account.displayName).")
        Task {
            do { try await Logins.restore(account.provider, email: account.email, payload: account.payload) }
            catch { show("Couldn't restore \(account.displayName): \(error.localizedDescription)") }
        }
    }

    func consumeReset(_ account: Account) async {
        guard account.provider == .codex, let creds = CodexCredentials(payload: account.payload) else { return }
        do {
            try await UsageClient.codexConsumeReset(creds)
            show("Reset requested for \(account.displayName).")
            await refresh(account.id, force: true)
        } catch {
            show("Reset failed: \(error.localizedDescription)")
        }
    }

    /// Resets apply to the login the CLI is using, so only the active account offers one.
    func useLimitReset(_ account: Account) {
        guard account.isActive, let command = account.provider.limitResetCommand else { return }
        Task.detached { Terminal.run(command, cwd: NSHomeDirectory()) }
    }

    // MARK: Adding

    /// Snapshot the current login, then let the CLI's own sign-in replace it.
    /// The next reload captures the new account into the vault automatically.
    func addAccount(_ provider: Provider) {
        reload()
        Task.detached { Terminal.run(provider.loginCommand, cwd: NSHomeDirectory()) }
        show("Sign in to the other \(provider.title) account in the terminal, then hit refresh here.")
    }

    func open(_ provider: Provider) {
        Task.detached { Terminal.run(provider.binary, cwd: NSHomeDirectory()) }
    }

    // MARK: Launch at login

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            Log.line("login item: \(error)")
            show("Could not change the login item: \(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: Updates

    /// Compares the latest GitHub release with the running version. Dev builds without a
    /// numeric version skip the check.
    func checkForUpdate() async {
        guard let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
              current.first?.isNumber == true else { return }
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/samuelpatro/vibejuice/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let (data, _) = try? await UsageClient.session.data(for: req),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String,
              let page = (json["html_url"] as? String).flatMap(URL.init) else { return }
        let latest = Version.number(fromTag: tag)
        update = Version.isNewer(latest, than: current) ? Update(version: latest, url: page) : nil
        Log.line("update check current=\(current) latest=\(latest)")
    }

    // MARK: Notice

    func show(_ text: String) {
        notice = text
        undoable = nil
        noticeTask?.cancel()
        noticeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            // Keep the notice up while a restart offer is attached to it.
            if !Task.isCancelled && pendingRestart == nil { notice = nil; undoable = nil }
        }
    }
}
