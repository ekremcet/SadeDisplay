import AppKit
import Combine
import CoreGraphics

enum HDRState: Equatable {
    case unsupported
    /// Apple's XDR panels show HDR content all the time; there is nothing to switch.
    case alwaysOn
    case off
    case on
}

struct DisplayInfo: Identifiable {
    let id: CGDirectDisplayID
    var name: String
    var isBuiltin: Bool
    var isMain: Bool
    var isMirrored: Bool
    var modes: [DisplayMode]
    var currentNumber: Int32?
    var rotation: Int
    var canRotate: Bool
    var hdr: HDRState
    var brightness: BrightnessReading?

    var currentMode: DisplayMode? { modes.first { $0.number == currentNumber } }

    var summary: String {
        guard let mode = currentMode else { return "No signal" }
        return "\(mode.resolution.title) · \(Format.hertz(mode.refresh)) Hz"
    }

    /// One row per distinct size, largest first. Unless `all` is set, only the sizes that suit
    /// the panel: its own shape, and sharp (HiDPI) when the display has HiDPI modes at all.
    func resolutions(all: Bool) -> [Resolution] {
        let usable = modes.filter(\.isUsable)
        var choices = Set(usable.map(\.resolution))
        if !all {
            let native = usable.first(where: \.isNative) ?? currentMode
            let shape = native.map { Double($0.width) / Double($0.height) }
            let preferHiDPI = choices.contains(where: \.isHiDPI)
            choices = choices.filter { choice in
                let sameShape = shape.map { abs(Double(choice.width) / Double(choice.height) - $0) < 0.02 } ?? true
                return sameShape && (choice.isHiDPI || !preferHiDPI) && choice.width >= 960
            }
        }
        if let current = currentMode { choices.insert(current.resolution) }
        return choices.sorted { ($0.width, $0.height, $0.isHiDPI ? 1 : 0) > ($1.width, $1.height, $1.isHiDPI ? 1 : 0) }
    }

    /// Refresh rates the current size can run at.
    var refreshRates: [Double] {
        guard let current = currentMode else { return [] }
        let rates = modes.filter { $0.isUsable && $0.resolution == current.resolution }.map { ($0.refresh * 100).rounded() / 100 }
        return Set(rates).sorted()
    }

    /// The mode to use for a size and, optionally, a rate: the current rate when the size has it,
    /// otherwise its fastest. Several modes can look the same; take the system's default among them.
    func mode(for resolution: Resolution, refresh: Double? = nil) -> DisplayMode? {
        let candidates = modes.filter { $0.isUsable && $0.resolution == resolution }
        let wanted = refresh ?? currentMode?.refresh
        let sameRate = candidates.filter { rate in wanted.map { abs(rate.refresh - $0) < 0.01 } ?? false }
        let pool: [DisplayMode]
        if !sameRate.isEmpty {
            pool = sameRate
        } else if refresh == nil, let fastest = candidates.map(\.refresh).max() {
            pool = candidates.filter { abs($0.refresh - fastest) < 0.01 }
        } else {
            return nil
        }
        return pool.first { $0.number == currentNumber } ?? pool.first(where: \.isDefault) ?? pool.min { $0.number < $1.number }
    }
}

/// A change that has been made but not yet agreed to. It is undone when the countdown runs out.
struct PendingChange {
    let displayID: CGDirectDisplayID
    let headline: String
    let detail: String
    var secondsLeft: Int
    let keep: () -> Void
    let revert: () -> Void
}

@MainActor
final class DisplayStore: ObservableObject {
    @Published private(set) var displays: [DisplayInfo] = []
    @Published var selectedID: CGDirectDisplayID?
    @Published var showAllModes = false
    @Published private(set) var pending: PendingChange?
    @Published private(set) var message: String?

    /// How long an unconfirmed change stays before it is undone.
    var confirmationSeconds = 15

    private var countdown: Task<Void, Never>?
    private var brightnessTargets: [CGDirectDisplayID: Double] = [:]
    private var brightnessWriters: Set<CGDirectDisplayID> = []
    private var screenChanges: AnyCancellable?

    init(watching: Bool = true) {
        refresh()
        guard watching else { return }
        screenChanges = NotificationCenter.default
            .publisher(for: NSApplication.didChangeScreenParametersNotification)
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                DDC.queue.async { DDC.forgetServices() }
                self?.refresh()
            }
    }

    var selected: DisplayInfo? {
        displays.first { $0.id == selectedID } ?? displays.first
    }

    // MARK: Reading

    func refresh() {
        let panels = MonitorPanel.displays()
        let screens = Dictionary(
            NSScreen.screens.compactMap { screen -> (CGDirectDisplayID, NSScreen)? in
                guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
                return (number.uint32Value, screen)
            }, uniquingKeysWith: { first, _ in first })
        let previous = Dictionary(displays.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        displays = onlineDisplays().map { id in
            let panel = panels[id]
            let screen = screens[id]
            let hdr: HDRState
            if let panel, MonitorPanel.flag("hasHDRModes", of: panel) {
                hdr = MonitorPanel.flag("preferHDRModes", of: panel) ? .on : .off
            } else if CGDisplayIsBuiltin(id) != 0, (screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1) > 1 {
                hdr = .alwaysOn
            } else {
                hdr = .unsupported
            }
            let name = screen?.localizedName
                ?? (panel?.responds(to: NSSelectorFromString("displayName")) == true ? panel?.value(forKey: "displayName") as? String : nil)
                ?? (CGDisplayIsBuiltin(id) != 0 ? "Built-in Display" : "Display \(id)")
            return DisplayInfo(
                id: id, name: name,
                isBuiltin: CGDisplayIsBuiltin(id) != 0,
                isMain: CGDisplayIsMain(id) != 0,
                isMirrored: CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay,
                modes: ModeTable.modes(of: id),
                currentNumber: ModeTable.currentNumber(of: id),
                rotation: Int(CGDisplayRotation(id).rounded()),
                canRotate: panel.map { MonitorPanel.flag("canChangeOrientation", of: $0) } ?? false,
                hdr: hdr,
                brightness: SystemBrightness.read(id) ?? previous[id]?.brightness)
        }
        if selectedID == nil || !displays.contains(where: { $0.id == selectedID }) {
            selectedID = displays.first(where: \.isMain)?.id ?? displays.first?.id
        }
        readExternalBrightness()
    }

    private func readExternalBrightness() {
        for display in displays where !display.isBuiltin && !brightnessWriters.contains(display.id) {
            if case .system? = display.brightness?.channel { continue }
            let id = display.id
            DDC.queue.async { [weak self] in
                let reading = DDC.brightness(of: id)
                Task { @MainActor in self?.took(reading, for: id) }
            }
        }
    }

    private func took(_ reading: BrightnessReading?, for id: CGDirectDisplayID) {
        guard !brightnessWriters.contains(id), let index = displays.firstIndex(where: { $0.id == id }) else { return }
        // A monitor that answered before and is silent now is usually just busy: keep the last value.
        if reading != nil || displays[index].brightness == nil { displays[index].brightness = reading }
    }

    // MARK: Resolution and refresh rate

    /// Switches a display to a mode on trial: the change is undone unless `keepPending()` is
    /// called before the countdown ends, and also if this app stops running first.
    @discardableResult
    func tryMode(_ mode: DisplayMode, on displayID: CGDirectDisplayID) -> Bool {
        guard pending == nil, let display = displays.first(where: { $0.id == displayID }) else { return false }
        guard let original = display.currentNumber, original != mode.number else { return false }
        message = nil

        guard ModeTable.apply(mode.number, to: displayID, scope: .forAppOnly),
              ModeTable.currentNumber(of: displayID) == mode.number else {
            // Some modes in the table are ones the display or the cable cannot actually carry.
            _ = ModeTable.apply(original, to: displayID, scope: .permanently)
            message = "\(display.name) did not accept \(mode.summary)."
            refresh()
            return false
        }
        refresh()
        begin(PendingChange(
            displayID: displayID,
            headline: "Keep this resolution?",
            detail: "\(display.name) is now \(mode.summary).",
            secondsLeft: confirmationSeconds,
            keep: { [weak self] in
                // Saying it again, permanently, is what makes the trial outlive this app.
                if !ModeTable.apply(mode.number, to: displayID, scope: .permanently) {
                    self?.message = "The change is active but could not be saved; it will be undone when SadeDisplay quits."
                }
            },
            revert: { _ = ModeTable.apply(original, to: displayID, scope: .permanently) }))
        return true
    }

    func choose(_ resolution: Resolution, on display: DisplayInfo) {
        guard let mode = display.mode(for: resolution) else { return }
        tryMode(mode, on: display.id)
    }

    func choose(refresh: Double, on display: DisplayInfo) {
        guard let current = display.currentMode, let mode = display.mode(for: current.resolution, refresh: refresh) else { return }
        tryMode(mode, on: display.id)
    }

    // MARK: Confirmation

    func begin(_ change: PendingChange) {
        countdown?.cancel()
        pending = change
        countdown = Task { [weak self] in
            var left = change.secondsLeft
            while left > 0 {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
                left -= 1
                self?.pending?.secondsLeft = left
            }
            self?.revertPending()
        }
    }

    func keepPending() {
        guard let change = pending else { return }
        finishPending()
        change.keep()
        refresh()
    }

    func revertPending() {
        guard let change = pending else { return }
        finishPending()
        change.revert()
        refresh()
    }

    private func finishPending() {
        countdown?.cancel()
        countdown = nil
        pending = nil
    }

    // MARK: HDR, rotation, main display

    func setHDR(_ on: Bool, for displayID: CGDirectDisplayID) {
        message = nil
        guard let panel = MonitorPanel.displays()[displayID],
              MonitorPanel.flag("hasHDRModes", of: panel),
              MonitorPanel.set("preferHDRModes", to: NSNumber(value: on), on: panel) else {
            message = "This display has no HDR mode to switch."
            return
        }
        if let index = displays.firstIndex(where: { $0.id == displayID }) { displays[index].hdr = on ? .on : .off }
        // The display re-syncs when HDR changes; read the real state once it has settled.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.refresh()
        }
    }

    func tryRotation(_ degrees: Int, on displayID: CGDirectDisplayID) {
        guard pending == nil, let display = displays.first(where: { $0.id == displayID }), display.rotation != degrees else { return }
        message = nil
        let original = display.rotation
        guard let panel = MonitorPanel.displays()[displayID],
              MonitorPanel.set("orientation", to: NSNumber(value: Int32(degrees)), on: panel) else {
            message = "\(display.name) cannot be rotated from here."
            return
        }
        let change = PendingChange(
            displayID: displayID,
            headline: "Keep this rotation?",
            detail: "\(display.name) is now rotated \(degrees)°.",
            secondsLeft: confirmationSeconds,
            keep: {},
            revert: {
                if let panel = MonitorPanel.displays()[displayID] {
                    _ = MonitorPanel.set("orientation", to: NSNumber(value: Int32(original)), on: panel)
                }
            })
        // Only ask to keep a rotation that the display really took; give it a moment to turn.
        Task { [weak self] in
            for _ in 0..<10 where Int(CGDisplayRotation(displayID).rounded()) != degrees {
                try? await Task.sleep(for: .milliseconds(200))
            }
            guard let self else { return }
            self.refresh()
            if Int(CGDisplayRotation(displayID).rounded()) == degrees, self.pending == nil {
                self.begin(change)
            } else {
                self.message = "\(display.name) did not rotate."
            }
        }
    }

    func makeMain(_ displayID: CGDirectDisplayID) {
        message = Arrangement.makeMain(displayID) ? nil : "Could not change the main display."
        refresh()
    }

    // MARK: Brightness

    func isSendingBrightness(to displayID: CGDirectDisplayID) -> Bool { brightnessWriters.contains(displayID) }

    private func settleBrightness(wanted: Int, actual: Int?, maximum: Int, for displayID: CGDirectDisplayID) {
        guard let actual, let index = displays.firstIndex(where: { $0.id == displayID }) else { return }
        displays[index].brightness?.fraction = Double(actual) / Double(maximum)
        if abs(actual - wanted) > 1 {
            message = "\(displays[index].name) did not change its brightness. Its own automatic brightness may be in charge; check the monitor's menu."
        } else if message?.contains("brightness") == true {
            message = nil
        }
    }

    /// Moves the slider at once and sends the newest value to the display in the background;
    /// values that arrive while one is being sent replace each other, so dragging never queues up.
    func setBrightness(_ fraction: Double, for displayID: CGDirectDisplayID) {
        guard let index = displays.firstIndex(where: { $0.id == displayID }), let reading = displays[index].brightness else { return }
        displays[index].brightness?.fraction = fraction
        switch reading.channel {
        case .system:
            _ = SystemBrightness.write(fraction, to: displayID)
        case .ddc(let maximum):
            brightnessTargets[displayID] = fraction
            guard brightnessWriters.insert(displayID).inserted else { return }
            Task { [weak self] in
                while true {
                    var sent: Int?
                    while let target = self?.brightnessTargets.removeValue(forKey: displayID) {
                        let value = Int((target * Double(maximum)).rounded())
                        sent = value
                        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                            DDC.queue.async {
                                _ = DDC.write(DDC.brightnessCode, value: value, to: displayID)
                                done.resume()
                            }
                        }
                    }
                    guard let wanted = sent else { break }
                    // A monitor can accept the message and still not act on it, so ask what it did.
                    let actual: Int? = await withCheckedContinuation { done in
                        DDC.queue.async {
                            usleep(200_000)
                            done.resume(returning: DDC.read(DDC.brightnessCode, from: displayID)?.current)
                        }
                    }
                    guard let self else { return }
                    // The slider may have moved again while the monitor was answering.
                    if self.brightnessTargets[displayID] != nil { continue }
                    self.brightnessWriters.remove(displayID)
                    self.settleBrightness(wanted: wanted, actual: actual, maximum: maximum, for: displayID)
                    return
                }
                self?.brightnessWriters.remove(displayID)
            }
        }
    }
}
