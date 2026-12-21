import SwiftUI

@main
struct VibeJuiceApp: App {
    @State private var store = Store()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    init() {
        // Menu bar only, no Dock icon, also when run via `swift run`.
        NSApplication.shared.setActivationPolicy(.accessory)
        Log.line("launch \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev")")
        NSSetUncaughtExceptionHandler { Log.line("uncaught exception: \($0.name.rawValue) \($0.reason ?? "")") }
        CrashLog.install()
    }

    var body: some Scene {
        MenuBarExtra {
            PopoverView().environment(store)
        } label: {
            MenuBarLabel(store: store)
        }
        .menuBarExtraStyle(.window)

        Window("About VibeJuice", id: "about") {
            AboutView()
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
        .defaultLaunchBehavior(.suppressed)

        // VIBEJUICE_DEBUG_WINDOW=1 also shows the popover as a plain window (screenshots, dev).
        Window("VibeJuice", id: "debug") {
            // A plain window has no system glass behind it, unlike the menu bar panel.
            PopoverView().environment(store).background(.regularMaterial)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(debugWindow ? .presented : .suppressed)
    }

    private let debugWindow = ProcessInfo.processInfo.environment["VIBEJUICE_DEBUG_WINDOW"] != nil
}

/// The app icon's glass, drawn as a color image with one band per provider filled to that active
/// account's headroom, and a bolt while unused weekly quota is about to reset (tokenmax).
/// MenuBarExtra labels only draw text and images, so everything is baked into one image.
struct MenuBarLabel: View {
    var store: Store
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        // Trigger a re-render on system Light/Dark switches even when `store.accounts` is unchanged.
        let _ = colorScheme
        // One glass; inside it one colored band per provider with an active account, filled
        // to that account's headroom. So the cup says both how much and whose.
        let levels: [(Provider, Double)] = Provider.allCases.compactMap { p in
            store.activeAccount(for: p)?.headroom.map { (p, $0 / 100) }
        }
        HStack(spacing: 4) {
            Image(nsImage: MenuBarIcon.image(levels: levels, bolt: store.accounts.contains { $0.tokenMax != nil }))
            if store.showPercent, let lowest = levels.map(\.1).min() {
                Text("\(Int((lowest * 100).rounded()))%")
            }
        }
    }
}

enum MenuBarIcon {
    /// Provider colors for the columns inside the glass, echoing the icon's juice bands.
    static func tint(_ p: Provider) -> NSColor {
        switch p {
        case .claude: NSColor(red: 1.0, green: 0.62, blue: 0.28, alpha: 1)   // orange
        case .codex: NSColor(red: 0.30, green: 0.80, blue: 0.60, alpha: 1)   // green
        case .grok: NSColor(red: 0.55, green: 0.65, blue: 1.0, alpha: 1)     // blue
        }
    }

    /// One glass with stacked colored bands, one per provider (0…1 fill), then a purple bolt. A color
    /// image, not a template, so the outline is drawn in the menu bar's current label color.
    /// The label re-renders on every account change, several times per refresh pass. Handing back
    /// the same image while the glass looks the same spares the status item a redraw each time.
    @MainActor private static var cached: (key: String, image: NSImage)?

    @MainActor static func image(levels: [(Provider, Double)], bolt: Bool) -> NSImage {
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        // Whole percents: a finer change is below a pixel at this size.
        let key = "\(dark) \(bolt) " + levels.map { "\($0.0.rawValue)=\(Int(($0.1 * 100).rounded()))" }.joined(separator: ",")
        if let cached, cached.key == key { return cached.image }
        let img = draw(levels: levels, bolt: bolt, dark: dark)
        cached = (key, img)
        return img
    }

    private static func draw(levels: [(Provider, Double)], bolt: Bool, dark: Bool) -> NSImage {
        let gw: CGFloat = 12, gh: CGFloat = 13, inset: CGFloat = 1.5
        let width = inset * 2 + gw + (bolt ? 12 : 0)
        let ink = dark ? NSColor.white : NSColor.black
        let img = NSImage(size: NSSize(width: width, height: 18), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            // Same tumbler as scripts/make-icon.swift, scaled to a menu bar glyph.
            let gx = inset, gy = inset
            let glass = CGMutablePath()
            glass.move(to: CGPoint(x: gx, y: gy + gh))
            glass.addLine(to: CGPoint(x: gx + gw * 0.10, y: gy + gh * 0.06))
            glass.addQuadCurve(to: CGPoint(x: gx + gw * 0.18, y: gy), control: CGPoint(x: gx + gw * 0.11, y: gy))
            glass.addLine(to: CGPoint(x: gx + gw * 0.82, y: gy))
            glass.addQuadCurve(to: CGPoint(x: gx + gw * 0.90, y: gy + gh * 0.06), control: CGPoint(x: gx + gw * 0.89, y: gy))
            glass.addLine(to: CGPoint(x: gx + gw, y: gy + gh))
            glass.closeSubpath()

            // Juice: full-width bands stacked bottom-up like the app icon's layers. Each provider
            // owns an equal share of the glass and its band fills that share to its headroom, so
            // the overall level is the total headroom and the colors say whose it is.
            if !levels.isEmpty {
                ctx.saveGState()
                ctx.addPath(glass); ctx.clip()
                let n = CGFloat(levels.count), gap: CGFloat = 1
                let share = (gh * 0.88 - gap * (n - 1)) / n
                var y = gy
                for (provider, level) in levels {
                    let h = share * CGFloat(max(0, min(1, level)))
                    ctx.setFillColor(tint(provider).cgColor)
                    ctx.fill(CGRect(x: gx, y: y, width: gw, height: h))
                    y += h + (h > 0 ? gap : 0)
                }
                ctx.restoreGState()
            }

            ctx.setStrokeColor(ink.cgColor)
            ctx.setLineJoin(.round)
            ctx.setLineCap(.round)
            ctx.setLineWidth(1.4)
            ctx.addPath(glass)
            ctx.strokePath()
            // Straw.
            ctx.move(to: CGPoint(x: gx + gw * 0.62, y: gy + gh * 0.55))
            ctx.addLine(to: CGPoint(x: gx + gw * 0.92, y: gy + gh * 1.25))
            ctx.strokePath()

            // Same purple as the tokenmax chip in the popover, so the two read as one signal. A
            // template symbol ignores the current fill color, so the tint goes in via the palette.
            if bolt, let symbol = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .bold).applying(.init(paletteColors: [.systemPurple]))) {
                let s = symbol.size
                symbol.draw(in: CGRect(x: rect.maxX - s.width - 1, y: rect.midY - s.height / 2, width: s.width, height: s.height),
                            from: .zero, operation: .sourceOver, fraction: 1)
            }
            return true
        }
        img.isTemplate = false
        return img
    }
}

/// Marks clean exits in the log, so a missing marker after the last line means a crash or kill.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillTerminate(_ notification: Notification) {
        Log.line("terminate (quit)")
    }
}

/// Writes the signal and a backtrace to the app log on a crash. This Mac keeps no crash
/// reports, so this is the only trace a crash leaves. Only async-signal-safe calls: the file is
/// opened up front and the handler uses write(2) and backtrace_symbols_fd, never Foundation.
enum CrashLog {
    // Written at install and after a log rotation, read only inside the signal handler.
    nonisolated(unsafe) private static var fd: Int32 = -1
    nonisolated(unsafe) private static let frames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 64)
    // Pre-allocated header buffer ("CRASH signal " + up to 11 digits + "\n") so the signal
    // handler never calls malloc or Swift string/array allocators.
    nonisolated(unsafe) static let msgBuf: UnsafeMutablePointer<UInt8> = {
        let p = UnsafeMutablePointer<UInt8>.allocate(capacity: 32)
        let prefix: StaticString = "CRASH signal "
        prefix.withUTF8Buffer { src in
            for i in 0..<src.count { p[i] = src[i] }
        }
        return p
    }()
    private static let prefixLen = 13

    static func install() {
        // An oversized log from the last run is rotated first, so the crash trace lands in the new one.
        Log.prepare()
        // Force static buffer initialization up front so dispatch_once/malloc never run in a signal handler.
        _ = frames
        _ = msgBuf
        fd = open(Log.file.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        for sig in [SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGTRAP, SIGFPE] {
            signal(sig) { s in
                let out = CrashLog.fd
                if out >= 0 {
                    let len = CrashLog.formatSignal(s, into: CrashLog.msgBuf)
                    _ = write(out, CrashLog.msgBuf, len)
                    let n = backtrace(CrashLog.frames, 64)
                    backtrace_symbols_fd(CrashLog.frames, n, out)
                }
                signal(s, SIG_DFL)
                raise(s)
            }
        }
    }

    /// Formats `<sig>\n` right after `"CRASH signal "` with zero heap allocations.
    static func formatSignal(_ s: Int32, into buf: UnsafeMutablePointer<UInt8>) -> Int {
        var pos = prefixLen
        var v = s < 0 ? 0 : Int(s)
        if v == 0 {
            buf[pos] = 48 // '0'
            pos += 1
        } else {
            let start = pos
            while v > 0 && pos < 30 {
                buf[pos] = UInt8(48 + (v % 10))
                v /= 10
                pos += 1
            }
            var lo = start, hi = pos - 1
            while lo < hi {
                let tmp = buf[lo]
                buf[lo] = buf[hi]
                buf[hi] = tmp
                lo += 1
                hi -= 1
            }
        }
        buf[pos] = 10 // '\n'
        return pos + 1
    }

    /// Follows `Log` to the fresh file after a rotation; the old descriptor points at app.log.1.
    static func reopen() {
        guard fd >= 0 else { return }
        let newFd = open(Log.file.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard newFd >= 0 else { return }
        let old = fd
        fd = newFd
        close(old)
    }
}
