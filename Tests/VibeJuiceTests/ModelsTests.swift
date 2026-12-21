import Foundation
import Testing
@testable import VibeJuice

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private func hours(_ h: Double) -> Date { now.addingTimeInterval(h * 3600) }
private func window(_ id: String, _ label: String, used: Double, resets: Date? = nil, secondary: Bool = false) -> QuotaWindow {
    QuotaWindow(id: id, label: label, usedPercent: used, resetsAt: resets, secondary: secondary)
}
private func account(_ provider: Provider = .claude, _ email: String = "a@b.c", windows: [QuotaWindow], active: Bool = false) -> Account {
    var a = Account(provider: provider, email: email, payload: Data())
    a.status = .ok(windows)
    a.isActive = active
    return a
}

@Suite struct VersionTests {
    @Test func compares() {
        #expect(Version.isNewer("0.3.8", than: "0.3.7"))
        #expect(Version.isNewer("0.10.0", than: "0.9.9"))
        #expect(Version.isNewer("1.0", than: "0.99.99"))
        #expect(!Version.isNewer("0.3.8", than: "0.3.8"))
        #expect(!Version.isNewer("0.3", than: "0.3.0"))
        #expect(!Version.isNewer("0.3.7", than: "0.3.8"))
    }

    @Test func stripsTagPrefix() {
        #expect(Version.number(fromTag: "v0.3.8") == "0.3.8")
        #expect(Version.number(fromTag: "0.3.8") == "0.3.8")
    }
}

@Suite struct RelativeTests {
    @Test func future() {
        #expect(Relative.text(to: hours(-1), now: now) == "now")
        #expect(Relative.text(to: now.addingTimeInterval(30), now: now) == "in 1 min")
        #expect(Relative.text(to: now.addingTimeInterval(25 * 60), now: now) == "in 25 min")
        #expect(Relative.text(to: hours(3.4), now: now) == "in 3 h")
        #expect(Relative.text(to: hours(35), now: now) == "in 35 h")
        #expect(Relative.text(to: hours(6 * 24), now: now) == "in 6 days")
    }

    @Test func past() {
        #expect(Relative.text(from: now.addingTimeInterval(-10), now: now) == "just now")
        #expect(Relative.text(from: now.addingTimeInterval(-5 * 60), now: now) == "5 min ago")
        #expect(Relative.text(from: hours(-17), now: now) == "17 h ago")
    }
}

@Suite struct AccountTests {
    @Test func shortNameCutsAtFifteen() {
        #expect(account(.claude, "sixteen.chars@xy", windows: []).shortName == "sixteen.chars@xy")
        #expect(account(.claude, "seventeen.chars@x", windows: []).shortName == "seventeen.chars…")
        #expect(account(.claude, "alex", windows: []).shortName == "alex")
    }

    @Test func idIsProviderAndLowercasedEmail() {
        #expect(Account.id(.codex, "Alex@Example.com") == "codex:alex@example.com")
        #expect(account(.grok, "X@Y.Z", windows: []).id == "grok:x@y.z")
    }

    @Test func headroomIsSmallestLeft() {
        let a = account(windows: [window("session", "Session", used: 14), window("weekly_all", "Week, all models", used: 3)])
        #expect(a.headroom == 86)
        #expect(!a.spent)
        #expect(account(windows: []).headroom == nil)
    }

    @Test func spentWhenAnyWindowExhausted() {
        let a = account(windows: [window("session", "Session", used: 99.6, resets: hours(2)), window("weekly_all", "Week, all models", used: 40, resets: hours(48))])
        #expect(a.spent)
        #expect(a.headroom == 0)
        #expect(a.soonestReset == hours(2))
        #expect(a.nextReset == hours(2))
    }

    @Test func tokenMaxNeedsWeeklyUnderHalfResettingWithinADay() {
        let due = account(windows: [window("scoped-0", "Week, Fable", used: 31, resets: hours(8.6))])
        #expect(due.tokenMax(now: now)?.hours == 9)
        #expect(due.tokenMax(now: now)?.window.id == "scoped-0")

        let tooUsed = account(windows: [window("weekly_all", "Week, all models", used: 50, resets: hours(8))])
        #expect(tooUsed.tokenMax(now: now) == nil)

        let tooFar = account(windows: [window("weekly_all", "Week, all models", used: 10, resets: hours(25))])
        #expect(tooFar.tokenMax(now: now) == nil)

        let notWeekly = account(windows: [window("session", "Session", used: 10, resets: hours(2))])
        #expect(notWeekly.tokenMax(now: now) == nil)

        let passed = account(windows: [window("weekly_all", "Week, all models", used: 10, resets: hours(-1))])
        #expect(passed.tokenMax(now: now) == nil)
    }

    @Test func tokenMaxPicksTheEarliestReset() {
        let a = account(windows: [
            window("scoped-0", "Week, Fable", used: 20, resets: hours(20)),
            window("weekly_all", "Week, all models", used: 20, resets: hours(5), secondary: true),
        ])
        #expect(a.tokenMax(now: now)?.window.id == "weekly_all")
    }

    @Test func tokenMaxKeyIsWindowAndReset() {
        let n = TokenMaxNudge(window: window("weekly_all", "Week, all models", used: 1, resets: hours(1)), hours: 1)
        #expect(n.key == "weekly_all|\(Int(hours(1).timeIntervalSince1970))")
    }
}

@Suite struct QuotaWindowTests {
    @Test func weeklyHeuristics() {
        #expect(window("weekly_all", "Week, all models", used: 0).isWeekly)
        #expect(window("scoped-0", "Week, Fable", used: 0).isWeekly)
        #expect(window("secondary", "Weekly", used: 0).isWeekly)
        #expect(window("extra-x-wk", "x week", used: 0).isWeekly)
        #expect(!window("session", "Session", used: 0).isWeekly)
        #expect(!window("primary", "5-hour", used: 0).isWeekly)
    }

    @Test func leftAndExhausted() {
        #expect(window("s", "Session", used: 99.5).exhausted)
        #expect(!window("s", "Session", used: 99.4).exhausted)
        #expect(window("s", "Session", used: 120).leftPercent == 0)
        #expect(window("s", "Session", used: 25).leftPercent == 75)
    }
}

private func acct(_ p: Provider, _ email: String, used: Double? = nil, active: Bool = false, updated: Date? = nil) -> Account {
    var a = Account(provider: p, email: email, payload: Data())
    a.isActive = active
    a.updatedAt = updated
    if let used { a.status = .ok([QuotaWindow(id: "w", label: "Week", usedPercent: used, resetsAt: nil, secondary: false)]) }
    return a
}

@Suite struct VisibleProvidersTests {
    @Test func installedOrLoggedInShow() {
        #expect(Provider.visible(installed: [.claude], accounts: [acct(.grok, "g")]) == [.claude, .grok])
        #expect(Provider.visible(installed: [.claude, .codex, .grok], accounts: []) == Provider.allCases)
    }

    @Test func nothingAtAllShowsEverythingSoSignInIsPossible() {
        #expect(Provider.visible(installed: [], accounts: []) == Provider.allCases)
    }
}

@Suite struct AutoSwitchTests {
    @Test func movesFromSpentActiveToMostHeadroom() {
        let move = AutoSwitch.move(among: [acct(.claude, "a", used: 100, active: true), acct(.claude, "b", used: 60), acct(.claude, "c", used: 20)])
        #expect(move?.from.email == "a")
        #expect(move?.to.email == "c")
    }

    @Test func staysPutWhenActiveHasHeadroomOrNobodyElseDoes() {
        #expect(AutoSwitch.move(among: [acct(.claude, "a", used: 50, active: true), acct(.claude, "b", used: 0)]) == nil)
        #expect(AutoSwitch.move(among: [acct(.claude, "a", used: 100, active: true), acct(.claude, "b", used: 100)]) == nil)
        #expect(AutoSwitch.move(among: [acct(.claude, "a", used: 100, active: true), acct(.claude, "b")]) == nil)
    }
}

@Suite struct RefreshThrottleTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func minutesAgo(_ m: Double) -> Date { now.addingTimeInterval(-m * 60) }

    @Test func activeAccountsRefreshEveryPassInactiveOnesEveryHalfHour() {
        let accounts = [
            acct(.claude, "active-fresh", active: true, updated: now.addingTimeInterval(-10)),
            acct(.claude, "active-last-pass", active: true, updated: minutesAgo(5)),
            acct(.claude, "inactive-last-pass", updated: minutesAgo(5)),
            acct(.claude, "inactive-sixth-pass", updated: minutesAgo(30).addingTimeInterval(5)),
            acct(.claude, "never"),
        ]
        #expect(Store.due(accounts, force: false, now: now).map(\.email) == ["active-last-pass", "inactive-sixth-pass", "never"])
        #expect(Store.due(accounts, force: true, now: now).count == 5)
    }

    @Test func rateLimitedAccountWaitsOutItsBackoffUnlessForced() {
        var limited = acct(.claude, "limited", active: true, updated: minutesAgo(60))
        limited.rateLimitedUntil = now.addingTimeInterval(60)
        #expect(Store.due([limited], force: false, now: now).isEmpty)
        #expect(Store.due([limited], force: true, now: now).count == 1)
        #expect(Store.due([limited], force: false, now: now.addingTimeInterval(61)).count == 1)
    }

    @Test func backoffGrowsAndHonorsRetryAfter() {
        #expect(Store.rateLimitBackoff(strikes: 1, retryAfter: nil) == 600)
        #expect(Store.rateLimitBackoff(strikes: 2, retryAfter: nil) == 1200)
        #expect(Store.rateLimitBackoff(strikes: 10, retryAfter: nil) == 7200)
        #expect(Store.rateLimitBackoff(strikes: 1, retryAfter: 3000) == 3000)
        #expect(Store.rateLimitBackoff(strikes: 1, retryAfter: 30) == 600)
        #expect(Store.rateLimitBackoff(strikes: 1, retryAfter: 1e9) == 6 * 3600)
    }

    @Test func deadExpiredAndRenewingAccountsAreSkippedAutomatically() {
        var signedOut = acct(.claude, "dead", active: true)
        signedOut.status = .signedOut
        var renewing = acct(.claude, "renewing", active: true)
        renewing.status = .renewing
        var expiredCodex = acct(.codex, "exp-codex", active: true)
        expiredCodex.status = .expired
        var expiredGrok = acct(.grok, "exp-grok", active: true)
        expiredGrok.status = .expired
        var expiredClaude = acct(.claude, "exp-claude", active: true)
        expiredClaude.status = .expired
        var backedOff = acct(.claude, "err-backoff", active: true)
        backedOff.status = .error("HTTP 503")
        backedOff.errorBackoffUntil = now.addingTimeInterval(300)

        let all = [signedOut, renewing, expiredCodex, expiredGrok, expiredClaude, backedOff]
        // Only renewable expired Claude without an active backoff is due automatically.
        #expect(Store.due(all, force: false, now: now).map(\.email) == ["exp-claude"])
        // Manual refresh still includes every account.
        #expect(Store.due(all, force: true, now: now).count == 6)
        // Once errorBackoffUntil passes, the errored account is due again.
        #expect(Store.due([backedOff], force: false, now: now.addingTimeInterval(301)).count == 1)
    }

    @Test func serverErrorBackoffDoublesUpToOneHour() {
        #expect(Store.errorBackoff(strikes: 1) == 300)
        #expect(Store.errorBackoff(strikes: 2) == 600)
        #expect(Store.errorBackoff(strikes: 3) == 1200)
        #expect(Store.errorBackoff(strikes: 10) == 3600)
    }

    @Test func mergeAccountResetsStaleStateWhenPayloadChanges() {
        let oldPayload = Data("{\"claudeAiOauth\":{\"accessToken\":\"old\",\"subscriptionType\":\"pro\"}}".utf8)
        let newPayload = Data("{\"claudeAiOauth\":{\"accessToken\":\"new\",\"subscriptionType\":\"max\",\"rateLimitTier\":\"default_claude_max_20x\"}}".utf8)

        var existing = Account(provider: .claude, email: "a@b.c", payload: oldPayload)
        existing.status = .signedOut
        existing.plan = "Pro"
        existing.updatedAt = now
        existing.rateLimitedUntil = now.addingTimeInterval(3600)
        existing.rateLimitStrikes = 3
        existing.errorBackoffUntil = now.addingTimeInterval(600)
        existing.errorStrikes = 2

        // Same payload preserves existing state.
        let same = Store.mergeAccount(existing: existing, entry: Logins.Entry(provider: .claude, email: "a@b.c", payload: oldPayload), isActive: true)
        #expect(same.status == .signedOut)
        #expect(same.rateLimitedUntil == existing.rateLimitedUntil)
        #expect(same.errorBackoffUntil == existing.errorBackoffUntil)
        #expect(same.isActive)
        // Unchanged isActive + payload produces an equal Account so rescan skips @Observable writes.
        let unchanged = Store.mergeAccount(existing: existing, entry: Logins.Entry(provider: .claude, email: "a@b.c", payload: oldPayload), isActive: false)
        #expect(unchanged == existing)

        // New payload clears stale failure/backoff state and refreshes plan.
        let rotated = Store.mergeAccount(existing: existing, entry: Logins.Entry(provider: .claude, email: "a@b.c", payload: newPayload), isActive: true)
        if case .loading = rotated.status {} else { Issue.record("new payload should reset signedOut to loading") }
        #expect(rotated.updatedAt == nil)
        #expect(rotated.rateLimitedUntil == nil)
        #expect(rotated.rateLimitStrikes == 0)
        #expect(rotated.errorBackoffUntil == nil)
        #expect(rotated.errorStrikes == 0)
        #expect(rotated.plan == "Max 20x")

        // Rotating a healthy account's token keeps good meters visible while clearing updatedAt so it refreshes.
        var healthy = Account(provider: .claude, email: "a@b.c", payload: oldPayload)
        healthy.status = .ok([QuotaWindow(id: "session", label: "Session", usedPercent: 20, resetsAt: nil, secondary: false)])
        healthy.updatedAt = now
        let rotatedHealthy = Store.mergeAccount(existing: healthy, entry: Logins.Entry(provider: .claude, email: "a@b.c", payload: newPayload), isActive: true)
        if case .ok(let w) = rotatedHealthy.status { #expect(w.count == 1) } else { Issue.record("healthy meters should stay visible") }
        #expect(rotatedHealthy.updatedAt == nil)
    }

    @Test func secondaryMetadataEndpointsAreThrottledOrSkippedWhenUnsupported() {
        var grok = acct(.grok, "g@x.y", active: true)
        #expect(Store.shouldFetchGrokPlan(grok, force: false, now: now))
        grok.planCheckedAt = now.addingTimeInterval(-3600)
        #expect(!Store.shouldFetchGrokPlan(grok, force: false, now: now))
        #expect(Store.shouldFetchGrokPlan(grok, force: true, now: now))
        #expect(Store.shouldFetchGrokPlan(grok, force: false, now: now.addingTimeInterval(24 * 3600)))

        var codex = acct(.codex, "c@x.y", active: true)
        #expect(Store.shouldFetchCodexManualResets(codex, force: false))
        codex.manualResetsUnsupported = true
        #expect(!Store.shouldFetchCodexManualResets(codex, force: false))
        #expect(Store.shouldFetchCodexManualResets(codex, force: true))
    }
}

@Suite struct WindowLengthTests {
    @Test func lengthFromLabel() {
        func w(_ id: String, _ label: String) -> QuotaWindow { QuotaWindow(id: id, label: label, usedPercent: 0, resetsAt: nil, secondary: false) }
        #expect(w("session", "Session").length == 18000.0)
        #expect(w("primary", "5-hour").length == 18000.0)
        #expect(w("weekly_all", "Week, all models").length == 604800.0)
        #expect(w("grok-week", "Weekly limit").length == 604800.0)
        #expect(w("extra-x-5h", "GPT 5h").length == 18000.0)
        #expect(w("x", "Limit").length == nil)
    }
}
