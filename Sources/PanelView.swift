import AppKit
import ServiceManagement
import SwiftUI

// MARK: - Panel

struct PanelContent: View {
    @EnvironmentObject private var store: DisplayStore

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 2) {
                ForEach(store.displays) { DisplayRow(display: $0, selectable: store.displays.count > 1) }
            }
            .padding(6)

            if let display = store.selected {
                Divider()
                ResolutionSection(display: display)
                Divider()
                ControlsSection(display: display)
            } else {
                Text("No displays are connected.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(24)
            }

            if let message = store.message {
                Divider()
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .symbolRenderingMode(.multicolor)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
            }

            Divider()
            Footer()
        }
        .frame(width: 340)
        .disabled(store.pending != nil)
    }
}

// MARK: - Display rows

private struct DisplayRow: View {
    @EnvironmentObject private var store: DisplayStore
    let display: DisplayInfo
    let selectable: Bool

    private var isSelected: Bool { selectable && store.selected?.id == display.id }

    var body: some View {
        Button {
            store.selectedID = display.id
        } label: {
            HStack(spacing: 10) {
                Image(systemName: display.isBuiltin ? "laptopcomputer" : "display")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(isSelected ? Color.white : Color.accentColor)
                    .frame(width: 36, height: 36)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color.accentColor.opacity(0.14))))

                VStack(alignment: .leading, spacing: 1) {
                    Text(display.name)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Text(display.summary)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                if display.isMirrored { Badge(text: "Mirrored") }
                if display.isMain { Badge(text: "Main") }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isSelected ? Color.primary.opacity(0.07) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(selectable)
        .accessibilityLabel("\(display.name), \(display.summary)\(display.isMain ? ", main display" : "")")
    }
}

private struct Badge: View {
    let text: String
    var prominent = false

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(prominent ? Color.accentColor : .secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(prominent ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.08)))
    }
}

private struct SectionTitle: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
    }
}

// MARK: - Resolution and refresh rate

private struct ResolutionSection: View {
    @EnvironmentObject private var store: DisplayStore
    let display: DisplayInfo

    private static let rowHeight: CGFloat = 28
    private static let visibleRows = 7

    var body: some View {
        let choices = display.resolutions(all: store.showAllModes)
        let current = display.currentMode?.resolution

        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SectionTitle(text: "Resolution")
                Spacer()
                Toggle("All modes", isOn: $store.showAllModes)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Also list sizes that are not sharp (HiDPI) or do not match the shape of this display")
            }
            .padding(.horizontal, 14)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(choices, id: \.self) { choice in
                            ResolutionRow(
                                resolution: choice,
                                isCurrent: choice == current,
                                isNative: !choice.isHiDPI && display.modes.contains { $0.isNative && $0.resolution == choice }
                            ) {
                                store.choose(choice, on: display)
                            }
                            .frame(height: Self.rowHeight)
                            .id(choice)
                        }
                    }
                    .padding(.horizontal, 6)
                }
                .frame(height: Self.rowHeight * CGFloat(min(max(choices.count, 1), Self.visibleRows)))
                .onAppear { if let current { proxy.scrollTo(current, anchor: .center) } }
                .onChange(of: store.showAllModes) { _, _ in
                    if let current { proxy.scrollTo(current, anchor: .center) }
                }
            }

            let rates = display.refreshRates
            if rates.count > 1, let mode = display.currentMode {
                HStack(spacing: 6) {
                    SectionTitle(text: "Refresh rate")
                    Spacer()
                    ForEach(rates, id: \.self) { rate in
                        RateChip(rate: rate, isCurrent: abs(rate - mode.refresh) < 0.01) {
                            store.choose(refresh: rate, on: display)
                        }
                    }
                    Text("Hz")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 10)
    }
}

private struct ResolutionRow: View {
    let resolution: Resolution
    let isCurrent: Bool
    let isNative: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.accentColor)
                    .opacity(isCurrent ? 1 : 0)
                    .frame(width: 14)
                Text(resolution.size)
                    .font(.system(size: 13, weight: isCurrent ? .semibold : .regular))
                    .monospacedDigit()
                if resolution.isHiDPI { Badge(text: "HiDPI", prominent: isCurrent) }
                if isNative { Badge(text: "Native", prominent: isCurrent) }
                Spacer()
            }
            .padding(.horizontal, 8)
            .frame(maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(isHovered && !isCurrent ? 0.07 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(!isCurrent)
        .onHover { isHovered = $0 }
        .accessibilityLabel(resolution.title + (isNative ? ", native" : "") + (isCurrent ? ", current" : ""))
    }
}

private struct RateChip: View {
    let rate: Double
    let isCurrent: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(Format.hertz(rate))
                .font(.system(size: 11, weight: isCurrent ? .semibold : .regular))
                .monospacedDigit()
                .foregroundStyle(isCurrent ? Color.white : .primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule().fill(isCurrent ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color.primary.opacity(isHovered ? 0.14 : 0.08))))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(!isCurrent)
        .onHover { isHovered = $0 }
        .accessibilityLabel("\(Format.hertz(rate)) hertz" + (isCurrent ? ", current" : ""))
    }
}

// MARK: - Brightness, HDR, rotation

private struct ControlsSection: View {
    @EnvironmentObject private var store: DisplayStore
    let display: DisplayInfo

    var body: some View {
        VStack(spacing: 10) {
            if let brightness = display.brightness {
                HStack(spacing: 8) {
                    Image(systemName: "sun.min.fill")
                        .foregroundStyle(.secondary)
                    Slider(
                        value: Binding(
                            get: { brightness.fraction },
                            set: { store.setBrightness($0, for: display.id) }),
                        in: 0...1)
                        .controlSize(.small)
                        .accessibilityLabel("Brightness")
                    Image(systemName: "sun.max.fill")
                        .foregroundStyle(.secondary)
                    Text("\(Int((brightness.fraction * 100).rounded()))%")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 34, alignment: .trailing)
                }
            }

            ControlRow(title: "HDR", symbol: "sparkles.tv") {
                switch display.hdr {
                case .unsupported:
                    Note(text: "Not offered by this display")
                case .alwaysOn:
                    Note(text: "Always on")
                case .on, .off:
                    Toggle(
                        "HDR",
                        isOn: Binding(
                            get: { display.hdr == .on },
                            set: { store.setHDR($0, for: display.id) }))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
            }

            if display.canRotate {
                ControlRow(title: "Rotation", symbol: "rotate.right") {
                    Picker(
                        "Rotation",
                        selection: Binding(
                            get: { display.rotation },
                            set: { store.tryRotation($0, on: display.id) })
                    ) {
                        ForEach([0, 90, 180, 270], id: \.self) { Text("\($0)°").tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .frame(width: 176)
                }
            }

            if store.displays.count > 1, !display.isMain, !display.isMirrored {
                ControlRow(title: "Menu bar and Dock", symbol: "menubar.rectangle") {
                    Button("Make Main Display") { store.makeMain(display.id) }
                        .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

private struct ControlRow<Control: View>: View {
    let title: String
    let symbol: String
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Text(title)
                .font(.system(size: 13))
            Spacer(minLength: 8)
            control
        }
        .frame(minHeight: 22)
    }
}

private struct Note: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}

// MARK: - Footer

private struct Footer: View {
    @State private var startsAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        HStack {
            Toggle("Start at login", isOn: Binding(
                get: { startsAtLogin },
                set: { wanted in
                    do {
                        if wanted { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                    } catch {
                        NSSound.beep()
                    }
                    startsAtLogin = SMAppService.mainApp.status == .enabled
                }))
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .font(.caption)
            Spacer()
            Button("Quit") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}

// MARK: - Keep or revert

/// Shown after a change that could leave the screen unusable. Doing nothing undoes the change.
struct ConfirmContent: View {
    @EnvironmentObject private var store: DisplayStore

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "display.trianglebadge.exclamationmark")
                .font(.system(size: 34))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color.accentColor)
            VStack(spacing: 5) {
                Text(store.pending?.headline ?? "Keep this change?")
                    .font(.headline)
                Text(store.pending?.detail ?? "")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Reverting in \(store.pending?.secondsLeft ?? 0) s")
                    .font(.callout.weight(.medium))
                    .monospacedDigit()
                    .padding(.top, 2)
            }
            HStack(spacing: 10) {
                Button("Revert") { store.revertPending() }
                    .keyboardShortcut(.cancelAction)
                Button("Keep") { store.keepPending() }
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        }
        .padding(.horizontal, 26)
        .padding(.top, 22)
        .padding(.bottom, 20)
        .frame(width: 360)
    }
}
