import AppKit
import Combine
import ServiceManagement
import SwiftUI

/// Owns the menu bar item, the panel that drops down from it and the keep-or-revert window.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let store = DisplayStore()
    private(set) var panel: NSPanel?
    private(set) var confirmWindow: NSPanel?
    private var statusItem: NSStatusItem?
    private var observers: Set<AnyCancellable> = []
    private var outsideClicks: Any?
    private var closedAt = Date.distantPast
    /// The keep-or-revert window normally takes the keyboard, so Return and Escape answer it.
    /// A self-test turns this off so it does not take keystrokes from whoever is using the Mac.
    var confirmTakesKeyboard = true

    var isPanelShown: Bool { panel?.isVisible ?? false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let image = NSImage(systemSymbolName: "slider.horizontal.below.rectangle", accessibilityDescription: "Displays")
            ?? NSImage(systemSymbolName: "display", accessibilityDescription: "Displays")
        image?.isTemplate = true
        item.button?.image = image
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        item.button?.setAccessibilityLabel("Displays")
        statusItem = item

        // The panel's height follows its content, which changes as brightness arrives or a list grows.
        store.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.placePanel() }
            .store(in: &observers)
        store.$pending
            .map { $0 != nil }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] waiting in
                if waiting { self?.showConfirmWindow() } else { self?.hideConfirmWindow() }
            }
            .store(in: &observers)
        NotificationCenter.default
            .publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.centerConfirmWindow() }
            .store(in: &observers)
    }

    /// An unconfirmed change must not outlive the app that would have undone it.
    func applicationWillTerminate(_ notification: Notification) {
        store.revertPending()
    }

    // MARK: Panel

    @objc func togglePanel() {
        if isPanelShown {
            closePanel()
        } else if Date().timeIntervalSince(closedAt) > 0.25, store.pending == nil {
            // A click on the menu bar item first takes focus from the open panel, which
            // closes it; without the pause that same click would open it again.
            openPanel()
        }
    }

    private func openPanel() {
        guard let button = statusItem?.button else { return }
        store.refresh()
        let panel = self.panel ?? makePanel()
        self.panel = panel
        placePanel(force: true)
        button.highlight(true)
        panel.makeKeyAndOrderFront(nil)
        outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.closePanel() }
        }
    }

    private func placePanel(force: Bool = false) {
        guard let panel, force || panel.isVisible,
              let button = statusItem?.button, let anchor = button.window?.frame else { return }
        let size = panel.contentView?.fittingSize ?? NSSize(width: 340, height: 420)
        let screen = button.window?.screen?.visibleFrame ?? .zero
        var x = anchor.midX - size.width / 2
        x = min(max(x, screen.minX + 8), max(screen.minX + 8, screen.maxX - size.width - 8))
        let frame = NSRect(x: x, y: anchor.minY - size.height - 6, width: size.width, height: size.height)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    func closePanel() {
        guard isPanelShown else { return }
        panel?.orderOut(nil)
        closedAt = Date()
        statusItem?.button?.highlight(false)
        if let outsideClicks { NSEvent.removeMonitor(outsideClicks) }
        outsideClicks = nil
    }

    func windowDidResignKey(_ notification: Notification) {
        if (notification.object as? NSWindow) === panel { closePanel() }
    }

    private func makePanel() -> NSPanel {
        let panel = KeyPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered, defer: true)
        panel.onCancel = { [weak self] in self?.closePanel() }
        panel.level = .popUpMenu
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.delegate = self
        panel.contentView = Self.glass(around: PanelContent().environmentObject(store), radius: 14)
        return panel
    }

    // MARK: Keep or revert

    private func showConfirmWindow() {
        closePanel()
        let window = confirmWindow ?? makeConfirmWindow()
        confirmWindow = window
        centerConfirmWindow()
        if confirmTakesKeyboard {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFrontRegardless()
        }
    }

    private func hideConfirmWindow() {
        confirmWindow?.orderOut(nil)
    }

    /// The display's size has usually just changed, so this runs again whenever the screens do.
    private func centerConfirmWindow() {
        guard let window = confirmWindow, let change = store.pending else { return }
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == change.displayID
        } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        let size = window.contentView?.fittingSize ?? window.frame.size
        window.setFrame(
            NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2 + area.height * 0.08, width: size.width, height: size.height),
            display: true)
    }

    private func makeConfirmWindow() -> NSPanel {
        let window = KeyPanel(
            contentRect: .zero, styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered, defer: true)
        window.onCancel = { [weak self] in self?.store.revertPending() }
        window.level = .modalPanel
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.hidesOnDeactivate = false
        window.contentView = Self.glass(around: ConfirmContent().environmentObject(store), radius: 18)
        return window
    }

    private static func glass(around content: some View, radius: CGFloat) -> NSView {
        let background = NSVisualEffectView()
        background.material = .popover
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = radius
        background.layer?.cornerCurve = .continuous
        background.layer?.masksToBounds = true

        let hosted = NSHostingView(rootView: content)
        hosted.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(hosted)
        NSLayoutConstraint.activate([
            hosted.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            hosted.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            hosted.topAnchor.constraint(equalTo: background.topAnchor),
            hosted.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        ])
        return background
    }
}

/// A borderless panel refuses keyboard focus unless told otherwise; both windows need it,
/// for Escape and Return and to notice when focus leaves.
private final class KeyPanel: NSPanel {
    var onCancel: (() -> Void)?

    override init(contentRect: NSRect, styleMask style: NSWindow.StyleMask, backing: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: style, backing: backing, defer: flag)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

@main
enum Main {
    @MainActor
    static func main() {
        let arguments = CommandLine.arguments
        func value(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), arguments.count > index + 1 else { return nil }
            return arguments[index + 1]
        }
        let display = value(after: "--display").flatMap(UInt32.init) ?? CGMainDisplayID()

        if let choice = value(after: "--login-item") {
            Diagnostics.loginItem(choice)
        } else if arguments.contains("--dump") {
            runThenExit { Diagnostics.dump() }
        } else if arguments.contains("--modes") {
            runThenExit { Diagnostics.listModes(of: display) }
        } else if arguments.contains("--current") {
            runThenExit { print(Diagnostics.describeCurrent(display)) }
        } else if let number = value(after: "--try-mode").flatMap(Int32.init) {
            runThenExit {
                await Diagnostics.tryMode(
                    number, on: display, then: value(after: "--then") ?? "revert",
                    hold: value(after: "--hold").flatMap(Double.init) ?? 2)
            }
        } else if arguments.contains("--selftest-ddc") {
            runThenExit { await Diagnostics.brightnessRoundTrip(on: display) }
        } else {
            let delegate = AppDelegate()
            if let picture = value(after: "--selftest-panel") {
                Diagnostics.openPanelThenCapture(delegate, to: picture, allModes: arguments.contains("--all-modes"))
            } else if let picture = value(after: "--selftest-confirm") {
                Diagnostics.confirmThenTimeOut(delegate, picture: picture)
            }
            let app = NSApplication.shared
            app.delegate = delegate
            app.setActivationPolicy(.accessory)
            app.run()
        }
    }

    @MainActor
    private static func runThenExit(_ work: @escaping @MainActor () async -> Void) {
        _ = NSApplication.shared
        Task { @MainActor in
            await work()
            exit(0)
        }
        RunLoop.main.run()
    }
}

/// Command-line modes, for checking the app without a pointer. All take `--display ID` (default: main).
/// `--dump` prints every display as JSON; `--modes` lists one display's modes; `--current` prints its mode.
/// `--try-mode N --then keep|revert|timeout|exit [--hold S]` switches to mode N on trial the way the
/// panel does, waits S seconds, then keeps it, reverts it, lets the countdown undo it, or just exits.
/// `--selftest-ddc` nudges an external display's brightness by one step and puts it back.
/// `--selftest-panel PNG [--all-modes]` starts normally, clicks its own menu bar item and saves a picture.
/// `--selftest-confirm PNG` shows the keep-or-revert window for a pretend change and lets it time out.
/// `--login-item on|off|status` controls whether macOS starts the app at login.
@MainActor
enum Diagnostics {
    static func loginItem(_ choice: String) {
        let service = SMAppService.mainApp
        do {
            switch choice {
            case "on": try service.register()
            case "off": try service.unregister()
            default: break
            }
        } catch {
            print("FAIL: \(error.localizedDescription)")
            exit(1)
        }
        let status: String
        switch service.status {
        case .enabled: status = "enabled"
        case .notRegistered: status = "not registered"
        case .requiresApproval: status = "needs approval in System Settings > General > Login Items"
        case .notFound: status = "not found"
        @unknown default: status = "unknown"
        }
        print("start at login: \(status) (\(Bundle.main.bundlePath))")
        exit(0)
    }

    static func dump() {
        let started = Date()
        let store = DisplayStore(watching: false)
        let milliseconds = Date().timeIntervalSince(started) * 1000
        let displays: [[String: Any]] = store.displays.map { display in
            let ddc = display.isBuiltin ? nil : DDC.brightness(of: display.id)
            let brightness = display.brightness ?? ddc
            var entry: [String: Any] = [
                "id": Int(display.id),
                "name": display.name,
                "builtIn": display.isBuiltin,
                "main": display.isMain,
                "mirrored": display.isMirrored,
                "current": display.currentMode.map { describe($0) } ?? "none",
                "modeCount": display.modes.count,
                "usableModeCount": display.modes.filter(\.isUsable).count,
                "hiDPIModeCount": display.modes.filter { $0.isUsable && $0.isHiDPI }.count,
                "resolutionsShown": display.resolutions(all: false).map(\.title),
                "resolutionsShownWithAllModes": display.resolutions(all: true).count,
                "refreshRates": display.refreshRates,
                "rotation": display.rotation,
                "canRotate": display.canRotate,
                "hdr": "\(display.hdr)",
            ]
            if let brightness {
                entry["brightnessPercent"] = Int((brightness.fraction * 100).rounded())
                if case .ddc = brightness.channel { entry["brightnessChannel"] = "DDC" } else { entry["brightnessChannel"] = "system" }
            } else {
                entry["brightnessChannel"] = "none"
            }
            return entry
        }
        let report: [String: Any] = [
            "displays": displays,
            "fullModeTable": ModeTable.hasFullTable,
            "readMilliseconds": (milliseconds * 10).rounded() / 10,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            print(String(decoding: data, as: UTF8.self))
        }
    }

    static func listModes(of display: CGDirectDisplayID) {
        let current = ModeTable.currentNumber(of: display)
        for mode in ModeTable.modes(of: display) {
            print("\(mode.number == current ? "*" : " ") \(describe(mode))\(mode.isUsable ? "" : " (not for desktop use)")")
        }
    }

    static func describeCurrent(_ display: CGDirectDisplayID) -> String {
        let number = ModeTable.currentNumber(of: display)
        let mode = ModeTable.modes(of: display).first { $0.number == number }
        // The second half comes from public CoreGraphics alone, as an independent reading.
        let independent = CGDisplayCopyDisplayMode(display).map {
            "CoreGraphics says mode \($0.ioDisplayModeID), \($0.width)x\($0.height) points, \($0.pixelWidth)x\($0.pixelHeight) pixels, \(Format.hertz($0.refreshRate)) Hz"
        } ?? "CoreGraphics has no mode"
        return "display \(display): \(mode.map { describe($0) } ?? "mode \(number.map(String.init) ?? "?")") | \(independent)"
    }

    private static func describe(_ mode: DisplayMode) -> String {
        "mode \(mode.number): \(mode.width)x\(mode.height) points, \(mode.pixelWidth)x\(mode.pixelHeight) pixels, \(Format.hertz(mode.refresh)) Hz\(mode.isHiDPI ? ", HiDPI" : "")\(mode.isNative ? ", native" : "")"
    }

    /// A trial switch through the same store calls the panel's rows make.
    static func tryMode(_ number: Int32, on display: CGDirectDisplayID, then ending: String, hold: Double) async {
        let store = DisplayStore(watching: false)
        store.confirmationSeconds = ending == "timeout" ? max(2, Int(hold)) : 600
        guard let info = store.displays.first(where: { $0.id == display }),
              let mode = info.modes.first(where: { $0.number == number }) else {
            print("FAIL: display \(display) has no mode \(number)")
            exit(1)
        }
        let original = info.currentNumber
        print("before:  \(describeCurrent(display))")
        guard store.tryMode(mode, on: display) else {
            print("FAIL: not switched. \(store.message ?? "")\nnow:     \(describeCurrent(display))")
            exit(1)
        }
        print("trial:   \(describeCurrent(display))")
        let switched = ModeTable.currentNumber(of: display) == number && store.pending != nil

        switch ending {
        case "keep":
            try? await Task.sleep(for: .seconds(hold))
            store.keepPending()
            print("kept:    \(describeCurrent(display))")
            let ok = switched && ModeTable.currentNumber(of: display) == number
            print(ok ? "PASS: switched and kept; check again from a new process that it outlived this one" : "FAIL")
        case "timeout":
            while store.pending != nil { try? await Task.sleep(for: .milliseconds(200)) }
            print("after countdown: \(describeCurrent(display))")
            print(switched && ModeTable.currentNumber(of: display) == original ? "PASS: switched, then undone by the countdown" : "FAIL")
        case "exit":
            try? await Task.sleep(for: .seconds(hold))
            print(switched ? "exiting with the trial unconfirmed; a new process should find the original mode" : "FAIL")
        default:
            try? await Task.sleep(for: .seconds(hold))
            store.revertPending()
            print("reverted: \(describeCurrent(display))")
            print(switched && ModeTable.currentNumber(of: display) == original ? "PASS: switched and reverted" : "FAIL")
        }
    }

    /// Moves an external display's brightness one step, reads it back, and restores it. Does the
    /// same with contrast, which tells a monitor that refuses brightness from a channel that cannot write.
    static func brightnessRoundTrip(on display: CGDirectDisplayID) async {
        let outcome: String = await withCheckedContinuation { done in
            DDC.queue.async {
                func roundTrip(_ name: String, _ code: UInt8) -> (line: String, ok: Bool) {
                    guard let before = DDC.read(code, from: display) else { return ("\(name): no DDC reply", false) }
                    let target = before.current < before.maximum ? before.current + 1 : before.current - 1
                    let wrote = DDC.write(code, value: target, to: display)
                    usleep(200_000)
                    let changed = DDC.read(code, from: display)
                    let restored = DDC.write(code, value: before.current, to: display)
                    usleep(200_000)
                    let after = DDC.read(code, from: display)
                    let ok = wrote && restored && changed?.current == target && after?.current == before.current
                    return ("\(name) \(before.current)/\(before.maximum) -> wrote \(target), read \(changed.map { String($0.current) } ?? "nothing") -> restored, read \(after.map { String($0.current) } ?? "nothing")", ok)
                }
                let brightness = roundTrip("brightness", DDC.brightnessCode)
                let contrast = roundTrip("contrast", 0x12)
                let verdict: String
                switch (brightness.ok, contrast.ok) {
                case (true, _): verdict = "PASS: DDC brightness writes and reads back"
                case (false, true): verdict = "PARTIAL: DDC writes work (contrast changed and was restored) but this monitor did not act on brightness"
                case (false, false): verdict = "FAIL: DDC writes are not taking effect"
                }
                done.resume(returning: [brightness.line, contrast.line, verdict].joined(separator: "\n"))
            }
        }
        print(outcome)

        // The same nudge through the store, which is what the slider calls.
        let store = DisplayStore(watching: false)
        for _ in 0..<20 where store.displays.first(where: { $0.id == display })?.brightness == nil {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let before = store.displays.first(where: { $0.id == display })?.brightness?.fraction else {
            print("slider path: no brightness reading")
            return
        }
        let target = before < 0.9 ? before + 0.05 : before - 0.05
        store.setBrightness(target, for: display)
        repeat { try? await Task.sleep(for: .milliseconds(100)) } while store.isSendingBrightness(to: display)
        let took = store.displays.first(where: { $0.id == display })?.brightness?.fraction ?? -1
        print("slider path: asked for \(Int((target * 100).rounded()))%, monitor is at \(Int((took * 100).rounded()))%\(store.message.map { "; told the user: \($0)" } ?? "")")
        if abs(took - target) < 0.011 {
            store.setBrightness(before, for: display)
            repeat { try? await Task.sleep(for: .milliseconds(100)) } while store.isSendingBrightness(to: display)
            print("slider path: restored to \(Int(((store.displays.first(where: { $0.id == display })?.brightness?.fraction ?? -1) * 100).rounded()))%")
        }
    }

    /// Runs alongside the real app: clicks the menu bar item through its own action, waits
    /// for brightness to arrive, captures the panel's window, then closes it again.
    static func openPanelThenCapture(_ delegate: AppDelegate, to path: String, allModes: Bool) {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard let button = NSApp.windows.lazy.compactMap({ statusButton(in: $0.contentView) }).first else {
                print("FAIL: no menu bar item found")
                exit(1)
            }
            delegate.store.showAllModes = allModes
            // The panel closes on any click elsewhere, so on a Mac in use it may not
            // stay up for long: capture early, and try again if it was dismissed.
            var window: NSWindow?
            for _ in 0..<5 where window == nil {
                if !delegate.isPanelShown { button.performClick(nil) }
                try? await Task.sleep(for: .milliseconds(1500))
                if delegate.isPanelShown { window = delegate.panel }
            }
            guard let window else {
                print("FAIL: the panel did not stay open")
                exit(1)
            }
            capture(window, to: path)
            let store = delegate.store
            print("panel open \(Int(window.frame.width))x\(Int(window.frame.height)); displays=\(store.displays.count); rows=\(store.selected?.resolutions(all: allModes).count ?? 0); brightness=\(store.selected?.brightness.map { "\(Int(($0.fraction * 100).rounded()))%" } ?? "none")")
            if delegate.isPanelShown { button.performClick(nil) }
            try? await Task.sleep(for: .milliseconds(600))
            let closed = !delegate.isPanelShown
            print(closed && !store.displays.isEmpty ? "PASS: opens, lists displays, closes" : "FAIL: closed=\(closed)")
            exit(closed ? 0 : 1)
        }
    }

    /// Shows the keep-or-revert window for a change that touches nothing, captures it, and
    /// checks that doing nothing calls the revert and puts the window away.
    static func confirmThenTimeOut(_ delegate: AppDelegate, picture: String) {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            let store = delegate.store
            delegate.confirmTakesKeyboard = false
            var kept = false, reverted = false
            store.begin(PendingChange(
                displayID: CGMainDisplayID(),
                headline: "Keep this resolution?",
                detail: "\(store.selected?.name ?? "Display") is now 2560 × 1440 HiDPI at 120 Hz.",
                secondsLeft: 4,
                keep: {
                    kept = true
                    // Nothing in the test presses Keep, so say what did.
                    let event = NSApp.currentEvent
                    print("Keep was pressed by: \(event.map { "event type \($0.type.rawValue) at \($0.locationInWindow) in window \($0.windowNumber)" } ?? "no event"); pointer at \(NSEvent.mouseLocation); app active=\(NSApp.isActive)")
                },
                revert: { reverted = true }))
            try? await Task.sleep(for: .milliseconds(1200))
            let shown = delegate.confirmWindow?.isVisible ?? false
            if let window = delegate.confirmWindow, shown { capture(window, to: picture) }
            while store.pending != nil { try? await Task.sleep(for: .milliseconds(200)) }
            try? await Task.sleep(for: .milliseconds(400))
            let hidden = !(delegate.confirmWindow?.isVisible ?? false)
            print("window shown=\(shown); after countdown: reverted=\(reverted) kept=\(kept) hidden=\(hidden)")
            let ok = shown && reverted && !kept && hidden
            print(ok ? "PASS: asks, counts down, reverts on its own" : "FAIL")
            exit(ok ? 0 : 1)
        }
    }

    private static func capture(_ window: NSWindow, to path: String) {
        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", path]
        try? capture.run()
        capture.waitUntilExit()
    }

    private static func statusButton(in view: NSView?) -> NSStatusBarButton? {
        guard let view else { return nil }
        if let button = view as? NSStatusBarButton { return button }
        return view.subviews.lazy.compactMap { statusButton(in: $0) }.first
    }
}
