import Cocoa
import SwiftUI

// MARK: - Settings surfaces

private struct GlassCardSurface: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: .rect(cornerRadius: 12))
        } else {
            content.background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            }
        }
    }
}

private struct GlassCardContainer: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 4) { content }
        } else {
            content
        }
    }
}

struct FrostedGroupBox<Content: View, Trailing: View>: View {
    let title: String
    var icon: String?
    @ViewBuilder let content: Content
    @ViewBuilder let trailing: Trailing
    @State private var isExpanded = true

    private var expansionBinding: Binding<Bool> {
        Binding(
            get: { isExpanded },
            set: { expanded in
                // Animate the state mutation itself so the DisclosureGroup and
                // every section below it move in the same layout transaction.
                withAnimation(.spring(response: 0.28, dampingFraction: 0.92)) {
                    isExpanded = expanded
                }
            }
        )
    }

    var body: some View {
        DisclosureGroup(isExpanded: expansionBinding) {
            content
                // DisclosureGroup adds an 8 pt leading inset. Reserve 16 pt
                // inside its layout so the content stays centered in the card.
                .frame(width: 376, alignment: .leading)
                .padding(.trailing, 16)
                .padding(.top, 10)
        } label: {
            HStack(spacing: 8) {
                if let icon = icon {
                    Image(systemName: icon)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.accentColor)
                }
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                trailing
            }
            .frame(width: 392, alignment: .leading)
            // The whole header row toggles, not just the disclosure arrow.
            // Controls in `trailing` still take their own clicks first.
            .contentShape(Rectangle())
            .onTapGesture { expansionBinding.wrappedValue.toggle() }
        }
        .frame(width: 392, alignment: .leading)
        .padding(14)
        .frame(width: 420, alignment: .leading)
        .modifier(GlassCardSurface())
    }
}

extension FrostedGroupBox where Trailing == EmptyView {
    init(title: String, icon: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.content = content()
        self.trailing = EmptyView()
    }
}

/// Avoid the native segmented control's intrinsic-width expansion during
/// selection updates. Each segment receives an equal, fixed layout share.
struct StableSegmentedPicker<Selection: Hashable>: View {
    @Binding var selection: Selection
    let choices: [(String, Selection)]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(choices.indices, id: \.self) { index in
                Button { selection = choices[index].1 } label: {
                    Text(choices[index].0)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .foregroundColor(selection == choices[index].1 ? .white : .primary)
                        .background(selection == choices[index].1 ? Color.accentColor : Color.clear)
                        .cornerRadius(5)
                        // A plain Button otherwise hit-tests only the text
                        // when its unselected background is transparent.
                        .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityValue(selection == choices[index].1 ? "Selected" : "Not selected")
            }
        }
        .padding(3)
        .background(Color.primary.opacity(0.06))
        .cornerRadius(7)
    }
}

/// Pointer input changes the value only through a primary-button press or drag.
/// Accessibility clients can also set it; wheel events only scroll the page.
private final class MouseOnlySliderView: NSView {
    var value = 0.0 { didSet { needsDisplay = true } }
    var range: ClosedRange<Double> = 0...100
    var step = 1.0
    var onValueChange: ((Double) -> Void)?
    var sliderLabel = ""
    private var isDraggingWithLeftButton = false

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 22) }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let travel = max(1, bounds.width - 20)
        let fraction = range.upperBound > range.lowerBound
            ? min(1, max(0, (value - range.lowerBound) / (range.upperBound - range.lowerBound))) : 0
        let track = NSRect(x: 10, y: bounds.midY - 2, width: travel, height: 4)
        NSColor.labelColor.withAlphaComponent(0.30).setFill()
        NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()

        let thumb = NSRect(x: 10 + travel * CGFloat(fraction) - 10, y: bounds.midY - 10,
                           width: 20, height: 20)
        NSColor.controlAccentColor.setFill()
        NSBezierPath(ovalIn: thumb).fill()
        NSColor.white.withAlphaComponent(0.5).setStroke()
        NSBezierPath(ovalIn: thumb.insetBy(dx: 0.5, dy: 0.5)).stroke()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private func updateValue(from event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        let fraction = min(1, max(0, (x - 10) / max(1, bounds.width - 20)))
        let raw = range.lowerBound + Double(fraction) * (range.upperBound - range.lowerBound)
        let snapped = range.lowerBound + ((raw - range.lowerBound) / step).rounded() * step
        let nextValue = min(range.upperBound, max(range.lowerBound, snapped))
        guard nextValue != value else { return }
        value = nextValue
        onValueChange?(nextValue)
    }

    override func mouseDown(with event: NSEvent) {
        guard event.type == .leftMouseDown, event.buttonNumber == 0 else { return }
        isDraggingWithLeftButton = true
        updateValue(from: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDraggingWithLeftButton, event.type == .leftMouseDragged,
              event.buttonNumber == 0 else { return }
        updateValue(from: event)
    }

    override func mouseUp(with event: NSEvent) {
        isDraggingWithLeftButton = false
    }

    override func scrollWheel(with event: NSEvent) {
        if let scrollView = enclosingScrollView {
            scrollView.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .slider }
    override func accessibilityLabel() -> String? { sliderLabel }
    override func accessibilityValue() -> Any? { NSNumber(value: value) }
    override func accessibilityMinValue() -> Any? { NSNumber(value: range.lowerBound) }
    override func accessibilityMaxValue() -> Any? { NSNumber(value: range.upperBound) }

    override func setAccessibilityValue(_ newValue: Any?) {
        guard let number = newValue as? NSNumber else { return }
        let snapped = range.lowerBound +
            ((number.doubleValue - range.lowerBound) / step).rounded() * step
        let clamped = min(range.upperBound, max(range.lowerBound, snapped))
        guard clamped != value else { return }
        value = clamped
        onValueChange?(clamped)
    }
}

private struct MouseOnlySlider: NSViewRepresentable {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let label: String

    func makeNSView(context: Context) -> MouseOnlySliderView { MouseOnlySliderView() }

    func updateNSView(_ view: MouseOnlySliderView, context: Context) {
        view.range = range
        view.step = step
        view.sliderLabel = label
        view.value = value
        view.onValueChange = { value = $0 }
    }
}

private struct WheelSafeSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let label: String

    var body: some View {
        MouseOnlySlider(value: $value, range: range, step: step, label: label)
            .frame(height: 22)
    }
}

// MARK: - Settings View

struct SettingsView: View {
    @ObservedObject var settings: DisplaySettings
    @State private var selectedDisplayIndex = 0
    @State private var showPermissionAlert = false
    @State private var showResetConfirmation = false
    @AppStorage(StreamingServer.prefersEightBitKey) private var prefersEightBit = false
    // Plain strings for the custom resolution fields: TextField(value:format:)
    // only commits on Return/focus-loss, so clicking Apply read stale values,
    // and .number formatting injected locale grouping separators ("1,200").
    @State private var customWidthText = ""
    @State private var customHeightText = ""
    @State private var daemonEnabled = false

    private var selectedProfile: DisplayProfile { settings.profile(for: selectedDisplayIndex) }
    private var wirelessDisplayPorts: [(index: Int, port: UInt16)] { settings.wirelessPorts() }
    private func profileBinding<Value>(_ keyPath: WritableKeyPath<DisplayProfile, Value>) -> Binding<Value> {
        Binding(
            get: { settings.profile(for: selectedDisplayIndex)[keyPath: keyPath] },
            set: { settings.setProfileValue(keyPath, $0, for: selectedDisplayIndex) }
        )
    }

    private func syncCustomResolutionFields() {
        let profile = selectedProfile
        customWidthText = String(profile.customWidth)
        customHeightText = String(profile.customHeight)
    }

    private var customWidthValue: Int? { Int(customWidthText.trimmingCharacters(in: .whitespaces)) }
    private var customHeightValue: Int? { Int(customHeightText.trimmingCharacters(in: .whitespaces)) }
    private var customResolutionValid: Bool {
        guard let w = customWidthValue, let h = customHeightValue else { return false }
        return DisplaySettings.isValidCustomResolution(width: w, height: h)
    }

    var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
                .ignoresSafeArea()
            LinearGradient(
                colors: [Color.accentColor.opacity(0.10), .clear, Color.accentColor.opacity(0.05)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                // Header with frosted glass
                HStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(LinearGradient(
                                colors: [Color.accentColor, Color.accentColor.opacity(0.7)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ))
                            .frame(width: 48, height: 48)
                            .shadow(color: Color.accentColor.opacity(0.3), radius: 8, y: 4)

                        Image(systemName: "rectangle.on.rectangle")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundColor(.white)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text("Side Screen")
                            .font(.system(size: 20, weight: .bold, design: .rounded))
                        Text("Turn your tablet into a second display")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.secondary)
                    }

                    Spacer()

                    Button(action: { showResetConfirmation = true }) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .frame(width: 28, height: 28)
                            .background {
                                Circle().fill(Color(nsColor: .controlBackgroundColor))
                            }
                    }
                    .buttonStyle(.plain)
                    .help("Reset settings")
                    .alert("Reset Settings", isPresented: $showResetConfirmation) {
                        Button("Cancel", role: .cancel) { }
                        Button("Reset", role: .destructive) {
                            settings.resetToDefaults()
                            if let window = NSApp.windows.first(where: { $0.title == "Side Screen" }) {
                                window.center()
                            }
                        }
                    } message: {
                        Text("This will reset all settings to default values.")
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 18)
                .background(Color(nsColor: .controlBackgroundColor))

                Rectangle()
                    .fill(Color.primary.opacity(0.06))
                    .frame(height: 1)

                // Pinned: the display count, which display the cards below
                // configure, and its connection mode, so switching never needs
                // a scroll.
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Text("Virtual Displays")
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        Picker("Virtual Displays", selection: $settings.displayCount) {
                            ForEach(1...DisplaySettings.maxDisplayCount, id: \.self) { count in
                                Text("\(count)").tag(count)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 84)
                    }
                    if settings.displayCount > 1 {
                        HStack(spacing: 8) {
                            Text("Configure")
                                .font(.system(size: 12, weight: .medium))
                            Spacer()
                            StableSegmentedPicker(
                                selection: $selectedDisplayIndex,
                                choices: (0..<settings.displayCount).map { ("Display \($0 + 1)", $0) }
                            )
                            .frame(width: 280)
                        }
                    }
                    HStack(spacing: 8) {
                        Text("Display \(selectedDisplayIndex + 1) Connection")
                            .font(.system(size: 12, weight: .medium))
                        if settings.isRunning {
                            let isConnected = settings.connectedDisplayIndices.contains(selectedDisplayIndex)
                            Circle()
                                .fill(isConnected ? Color.green : Color.orange)
                                .frame(width: 6, height: 6)
                            Text(isConnected ? "Connected" : "Waiting")
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        StableSegmentedPicker(
                            selection: Binding(
                                get: { settings.mode(for: selectedDisplayIndex) },
                                set: { settings.setMode($0, for: selectedDisplayIndex) }
                            ),
                            choices: [("USB", ConnectionMode.usb),
                                      ("Wireless", ConnectionMode.wireless)]
                        )
                        .frame(width: 180)
                    }
                    if settings.isRunning {
                        Text(selectedDisplayIndex == 0
                             ? "Changing Display 1 reconnects all streams."
                             : "Changing Display \(selectedDisplayIndex + 1) reconnects only that display.")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                }
                .frame(width: 392)
                .padding(14)
                .frame(width: 420)
                .modifier(GlassCardSurface())
                .padding(.vertical, 10)

                Rectangle()
                    .fill(Color.primary.opacity(0.06))
                    .frame(height: 1)

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        // Pairing first: it is what a wireless tablet needs to connect.
                        // Pairs the display chosen under Configure, when it is Wireless.
                        if settings.mode(for: selectedDisplayIndex) == .wireless {
                            SettingsSectionHeader(title: "Pairing")
                            WirelessSection(settings: settings,
                                            pairedDeviceStore: (NSApp.delegate as? AppDelegate)?.pairedDeviceStore ?? PairedDeviceStore(),
                                            displayIndex: selectedDisplayIndex)

                            // Only Wireless connections expose a network port to users.
                            FrostedGroupBox(title: "Display \(selectedDisplayIndex + 1) · Network Settings", icon: "network") {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack {
                                        Text("Display \(selectedDisplayIndex + 1) Port")
                                            .font(.system(size: 11))
                                            .foregroundColor(.secondary)
                                        Spacer()
                                        Text(DisplaySettings.port(base: settings.port, displayIndex: selectedDisplayIndex)
                                             .map(String.init) ?? "Unavailable")
                                            .font(.system(size: 11, design: .monospaced))
                                    }
                                    HStack {
                                        Text("Base Port")
                                            .font(.system(size: 11))
                                            .foregroundColor(.secondary)
                                        Spacer()
                                        TextField("Port", value: $settings.port, format: .number)
                                            .textFieldStyle(.roundedBorder)
                                            .frame(width: 80)
                                            .disabled(settings.isRunning)
                                    }
                                    Text(settings.isRunning
                                         ? "Stop server to change port"
                                         : "Display N uses the base port + 4 × (N − 1). Changing it invalidates existing pairings — re-scan the QR on each tablet.")
                                        .font(.system(size: 10))
                                        .foregroundColor(settings.isRunning ? .orange : .secondary)
                                }
                            }
                        }

                        SettingsSectionHeader(title: "Display \(selectedDisplayIndex + 1) settings")

                        // Display Configuration
                        FrostedGroupBox(title: "Display \(selectedDisplayIndex + 1) · Configuration", icon: "display") {
                            VStack(alignment: .leading, spacing: 16) {
                                // Resolution
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack {
                                        Text("Resolution")
                                            .font(.system(size: 11))
                                            .foregroundColor(.secondary)
                                        Spacer()
                                        Toggle("Custom", isOn: profileBinding(\.showAllResolutions))
                                            .toggleStyle(.switch)
                                            .controlSize(.mini)
                                    }

                                    ScrollView {
                                        VStack(alignment: .leading, spacing: 0) {
                                            // Custom (Apply) values and presets of older versions
                                            // aren't listed — keep the selection visible.
                                            if !DisplaySettings.allResolutions.contains(selectedProfile.resolution) {
                                                HStack(spacing: 6) {
                                                    Text("Custom")
                                                        .font(.system(size: 11, weight: .semibold))
                                                    Text("User defined")
                                                        .font(.system(size: 10))
                                                        .foregroundColor(.secondary)
                                                }
                                                .padding(.horizontal, 12)
                                                .padding(.vertical, 6)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .background(Color.primary.opacity(0.03))

                                                ResolutionRow(resolution: selectedProfile.resolution, isSelected: true) {}
                                            }
                                            ForEach(DisplaySettings.resolutionGroups) { group in
                                                HStack(spacing: 6) {
                                                    Text(group.name)
                                                        .font(.system(size: 11, weight: .semibold))
                                                    Text(group.ratio)
                                                        .font(.system(size: 10))
                                                        .foregroundColor(.secondary)
                                                }
                                                .padding(.horizontal, 12)
                                                .padding(.vertical, 6)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .background(Color.primary.opacity(0.03))

                                                ForEach(group.resolutions, id: \.self) { res in
                                                    ResolutionRow(resolution: res, isSelected: selectedProfile.resolution == res,
                                                                  note: DisplaySettings.hiDPIPanels[res] ?? DisplaySettings.largeHiDPINotes[res]) {
                                                        settings.setProfileValue(\.resolution, res, for: selectedDisplayIndex)
                                                    }
                                                }
                                            }
                                        }
                                    }
                                    .frame(height: 180)
                                    .background(Color(nsColor: .controlBackgroundColor))
                                    .cornerRadius(8)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8)
                                            .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
                                    )

                                    if selectedProfile.showAllResolutions {
                                        HStack(spacing: 8) {
                                            TextField("W", text: $customWidthText)
                                                .textFieldStyle(.roundedBorder)
                                                .frame(width: 70)
                                            Text("x")
                                                .foregroundColor(.secondary)
                                            TextField("H", text: $customHeightText)
                                                .textFieldStyle(.roundedBorder)
                                                .frame(width: 70)
                                            Button("Apply") {
                                                guard customResolutionValid,
                                                      let w = customWidthValue,
                                                      let h = customHeightValue else { return }
                                                settings.setProfileValue(\.customWidth, w, for: selectedDisplayIndex)
                                                settings.setProfileValue(\.customHeight, h, for: selectedDisplayIndex)
                                                settings.setProfileValue(\.resolution, "\(w)x\(h)", for: selectedDisplayIndex)
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                            .disabled(!customResolutionValid)
                                        }
                                        .onAppear {
                                            syncCustomResolutionFields()
                                        }
                                        if !customResolutionValid {
                                            Text("Supported range: 640–7680 × 480–4320")
                                                .font(.system(size: 10))
                                                .foregroundColor(.orange)
                                        }
                                    }
                                }

                                // HiDPI (Retina)
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("HiDPI (Retina)")
                                            .font(.system(size: 11))
                                            .foregroundColor(.secondary)
                                        Text("Renders at 2× resolution for sharper text. Increases bandwidth.")
                                            .font(.system(size: 10))
                                            .foregroundColor(.secondary.opacity(0.7))
                                    }
                                    Spacer()
                                    Toggle("", isOn: profileBinding(\.hiDPI))
                                        .toggleStyle(.switch)
                                        .controlSize(.mini)
                                        .disabled(settings.isRunning)
                                }

                                // 8-bit (all displays, next connection)
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Prefer 8-bit")
                                            .font(.system(size: 11))
                                            .foregroundColor(.secondary)
                                        Text("Less GPU work and heat than 10-bit. Dark gradients may band. All displays, from the next connection.")
                                            .font(.system(size: 10))
                                            .foregroundColor(.secondary.opacity(0.7))
                                    }
                                    Spacer()
                                    Toggle("", isOn: $prefersEightBit)
                                        .toggleStyle(.switch)
                                        .controlSize(.mini)
                                }

                                // Rotation
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("Rotation")
                                        .font(.system(size: 11))
                                        .foregroundColor(.secondary)

                                    HStack(spacing: 12) {
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 4)
                                                .stroke(Color.accentColor.opacity(0.5), lineWidth: 1)
                                                .frame(width: 80, height: 50)
                                                .rotationEffect(.degrees(Double(selectedProfile.rotation)))

                                            Text(selectedProfile.rotation == 90 || selectedProfile.rotation == 270 ? "Portrait" : "Landscape")
                                                .font(.system(size: 8))
                                                .foregroundColor(.secondary)
                                        }
                                        .frame(width: 100, height: 80)

                                        VStack(spacing: 6) {
                                            HStack(spacing: 6) {
                                                RotationButton(degrees: 270, label: "270", isSelected: selectedProfile.rotation == 270) {
                                                    settings.setProfileValue(\.rotation, 270, for: selectedDisplayIndex)
                                                }
                                                RotationButton(degrees: 0, label: "0", isSelected: selectedProfile.rotation == 0) {
                                                    settings.setProfileValue(\.rotation, 0, for: selectedDisplayIndex)
                                                }
                                                RotationButton(degrees: 90, label: "90", isSelected: selectedProfile.rotation == 90) {
                                                    settings.setProfileValue(\.rotation, 90, for: selectedDisplayIndex)
                                                }
                                            }
                                            HStack(spacing: 6) {
                                                Spacer()
                                                RotationButton(degrees: 180, label: "180", isSelected: selectedProfile.rotation == 180) {
                                                    settings.setProfileValue(\.rotation, 180, for: selectedDisplayIndex)
                                                }
                                                Spacer()
                                            }
                                        }
                                    }

                                    if selectedProfile.rotation == 90 || selectedProfile.rotation == 270 {
                                        Text("Display will be in portrait mode")
                                            .font(.system(size: 10))
                                            .foregroundColor(.accentColor)
                                    }

                                    HStack {
                                        Spacer()
                                        Button(action: {
                                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.displays?displayArrangement")!)
                                        }) {
                                            HStack(spacing: 4) {
                                                Image(systemName: "rectangle.connected.to.line.below")
                                                Text("Arrange Displays…")
                                            }
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    }
                                    .padding(.top, 10)
                                }

                            }
                        }

                        // Refresh Rate (own block)
                        FrostedGroupBox(title: "Display \(selectedDisplayIndex + 1) · Refresh Rate", icon: "speedometer") {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text("Frame Rate")
                                        .font(.system(size: 11))
                                        .foregroundColor(.secondary)
                                    Spacer()
                                    Text("\(selectedProfile.refreshRate) Hz")
                                        .font(.system(size: 11, weight: .medium))
                                }

                                HStack(spacing: 6) {
                                    ForEach([30, 60, 90, 120], id: \.self) { rate in
                                        BitrateButton(
                                            label: "\(rate)",
                                            value: rate,
                                            currentValue: selectedProfile.refreshRate,
                                            disabled: false
                                        ) {
                                            settings.setProfileValue(\.refreshRate, rate, for: selectedDisplayIndex)
                                        }
                                    }
                                }

                                if selectedProfile.refreshRate >= 90 {
                                    Text("High refresh rate for smooth experience")
                                        .font(.system(size: 10))
                                        .foregroundColor(.green)
                                }
                            }
                        }

                        // Streaming Settings
                        FrostedGroupBox(title: "Display \(selectedDisplayIndex + 1) · Streaming Settings", icon: "antenna.radiowaves.left.and.right") {
                            VStack(alignment: .leading, spacing: 16) {
                                if settings.deviceIDs[selectedDisplayIndex] != nil {
                                    HStack {
                                        Text("Tablet profile").font(.caption)
                                        Button("Save profile") { settings.saveDeviceProfile(for: selectedDisplayIndex) }
                                        Button("Restore profile") { settings.restoreDeviceProfile(for: selectedDisplayIndex) }
                                            .disabled(settings.isRunning || !settings.hasDeviceProfile(for: selectedDisplayIndex))
                                            .help("Stop the service before restoring display geometry")
                                    }
                                }
                                Toggle("Auto bitrate for connected tablets", isOn: $settings.automaticBitrate)
                                Text("Adjusts bitrate within your limit using decoder feedback. Resolution and FPS stay unchanged. Applies to all displays.")
                                    .font(.system(size: 11)).foregroundColor(.secondary)
                                Button("Sharp text · 60 Hz") {
                                    settings.applySharpTextProfile(for: selectedDisplayIndex)
                                }
                                .disabled(settings.isRunning)
                                Text("Stop streaming to apply HiDPI, High quality, 60 Hz and 40 Mbps. Output stays within the tablet's reported display and decoder limits.")
                                    .font(.system(size: 10)).foregroundColor(.secondary)
                                // Bitrate
                                VStack(alignment: .leading, spacing: 10) {
                                    HStack {
                                        Text("Bitrate")
                                            .font(.system(size: 11))
                                            .foregroundColor(.secondary)
                                        Spacer()
                                        Text("\(selectedProfile.effectiveBitrate) Mbps")
                                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                            .foregroundColor(.accentColor)
                                    }

                                    // The set value is targeted as-is (no hidden caps).
                                    // Reference points: WiFi carries ~30-40 usable,
                                    // adb-over-USB ~150-250.
                                    HStack(spacing: 6) {
                                        BitrateButton(label: "35", value: 35, currentValue: selectedProfile.bitrate, disabled: false) {
                                            settings.setProfileValue(\.bitrate, 35, for: selectedDisplayIndex)
                                        }
                                        BitrateButton(label: "60", value: 60, currentValue: selectedProfile.bitrate, disabled: false) {
                                            settings.setProfileValue(\.bitrate, 60, for: selectedDisplayIndex)
                                        }
                                        BitrateButton(label: "100", value: 100, currentValue: selectedProfile.bitrate, disabled: false) {
                                            settings.setProfileValue(\.bitrate, 100, for: selectedDisplayIndex)
                                        }
                                        BitrateButton(label: "150", value: 150, currentValue: selectedProfile.bitrate, disabled: false) {
                                            settings.setProfileValue(\.bitrate, 150, for: selectedDisplayIndex)
                                        }
                                        BitrateButton(label: "300", value: 300, currentValue: selectedProfile.bitrate, disabled: false) {
                                            settings.setProfileValue(\.bitrate, 300, for: selectedDisplayIndex)
                                        }
                                    }

                                    WheelSafeSlider(value: Binding(
                                        get: { Double(min(selectedProfile.bitrate, 300)) },
                                        set: { settings.setProfileValue(\.bitrate, Int($0), for: selectedDisplayIndex) }
                                    ), range: 10...300, step: 5, label: "Bitrate")

                                    Text("If lag rises, the link is saturated — lower the bitrate")
                                        .font(.system(size: 9))
                                        .foregroundColor(.secondary)
                                }

                                // Quality
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("Quality Preset")
                                        .font(.system(size: 11))
                                        .foregroundColor(.secondary)

                                    StableSegmentedPicker(selection: profileBinding(\.quality),
                                        choices: [("Ultra Low", "ultralow"), ("Low", "low"),
                                                  ("Medium", "medium"), ("High", "high"), ("Maximum", "lossless")])
                                    .disabled(selectedProfile.gamingBoost)

                                    if selectedProfile.gamingBoost {
                                        Text("Quality locked to Ultra Low in Gaming Boost mode")
                                            .font(.system(size: 10))
                                            .foregroundColor(.orange)
                                    } else if selectedProfile.quality == "ultralow" {
                                        Text("Fastest encoding, lowest latency")
                                            .font(.system(size: 10))
                                            .foregroundColor(.green)
                                    } else if selectedProfile.quality == "medium" || selectedProfile.quality == "high" {
                                        Text("Preserves subtle shading and dark-scene detail. High may use more bandwidth and encoding time.")
                                            .font(.system(size: 10))
                                            .foregroundColor(.secondary)
                                    } else if selectedProfile.quality == "lossless" {
                                        Text("Maximum encoder quality at your selected bitrate, bounded by the tablet renderer and decoder. Uses 4:2:0; this is not lossless RGB.")
                                            .font(.system(size: 10))
                                            .foregroundColor(.orange)
                                    }
                                }
                            }
                        }

                        FrostedGroupBox(title: "Display \(selectedDisplayIndex + 1) · Shadow Detail", icon: "sun.min") {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Enable Shadow Lift")
                                            .font(.system(size: 12, weight: .medium))
                                        Text("Off skips shadow processing on this display entirely")
                                            .font(.system(size: 10))
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    Toggle("", isOn: profileBinding(\.shadowLiftEnabled))
                                        .labelsHidden()
                                }
                                Group {
                                    HStack {
                                        Text("Shadow Lift")
                                        Spacer()
                                        Text(selectedProfile.shadowLift == 0 ? "0%" : "\(Int(selectedProfile.shadowLift))%")
                                            .monospacedDigit()
                                            .frame(width: 44, alignment: .trailing)
                                        Button("Reset") { settings.setProfileValue(\.shadowLift, 0, for: selectedDisplayIndex) }
                                            .disabled(selectedProfile.shadowLift == 0)
                                    }
                                    WheelSafeSlider(value: profileBinding(\.shadowLift),
                                                    range: 0...100, step: 1, label: "Shadow Lift")
                                }
                                .disabled(!selectedProfile.shadowLiftEnabled)
                                .opacity(selectedProfile.shadowLiftEnabled ? 1 : 0.45)
                                Text("Adjusts dark areas only; midtones and highlights stay unchanged. Reduces weak shadow noise and block edges before brightening. Start around 20–30%.")
                                    .font(.system(size: 10))
                                    .foregroundColor(.secondary)
                            }
                        }

                        // Touch Control
                        FrostedGroupBox(title: "Display \(selectedDisplayIndex + 1) · Touch Control", icon: "hand.tap") {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Enable Touch Input")
                                            .font(.system(size: 12, weight: .medium))
                                        Text("Control Mac from tablet touch")
                                            .font(.system(size: 10))
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    Toggle("", isOn: profileBinding(\.touchEnabled))
                                        .labelsHidden()
                                }

                                if !selectedProfile.touchEnabled {
                                    Text("Touch input is disabled — tablet is display-only")
                                        .font(.system(size: 10))
                                        .foregroundColor(.orange)
                                }
                            }
                        }

                        // Gaming Boost
                        FrostedGroupBox(title: "Display \(selectedDisplayIndex + 1) · Gaming Boost", icon: selectedProfile.gamingBoost ? "bolt.fill" : "bolt") {
                            VStack(alignment: .leading, spacing: 16) {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Enable Gaming Mode")
                                            .font(.system(size: 12, weight: .medium))
                                        Text("Optimized for competitive gaming")
                                            .font(.system(size: 10))
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    Toggle("", isOn: profileBinding(\.gamingBoost))
                                        .labelsHidden()
                                }

                                if selectedProfile.gamingBoost {
                                    VStack(alignment: .leading, spacing: 6) {
                                        HStack(spacing: 4) {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundColor(.green)
                                                .font(.system(size: 10))
                                            Text("Uses your configured bitrate")
                                                .font(.system(size: 11))
                                        }
                                        HStack(spacing: 4) {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundColor(.green)
                                                .font(.system(size: 10))
                                            Text("120 Hz refresh rate")
                                                .font(.system(size: 11))
                                        }
                                        HStack(spacing: 4) {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundColor(.green)
                                                .font(.system(size: 10))
                                            Text("Ultra-low latency encoding")
                                                .font(.system(size: 11))
                                        }
                                    }
                                    .padding(.leading, 4)
                                    .foregroundColor(.secondary)
                                }
                            }
                        }

                        // Status
                        FrostedGroupBox(title: "Display \(selectedDisplayIndex + 1) · Status", icon: "checkmark.circle") {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("Display \(selectedDisplayIndex + 1) · \(settings.mode(for: selectedDisplayIndex).rawValue.capitalized)" +
                                     (settings.mode(for: selectedDisplayIndex) == .wireless
                                      ? " · Port \(DisplaySettings.port(base: settings.port, displayIndex: selectedDisplayIndex).map(String.init) ?? "—")"
                                      : ""))
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(.secondary)
                                StatusRow(title: "Virtual Display",
                                          status: settings.createdDisplayIndices.contains(selectedDisplayIndex) ? "Active" : "Inactive",
                                          color: settings.createdDisplayIndices.contains(selectedDisplayIndex) ? .green : .secondary,
                                          hint: "The macOS virtual display we render into. Created when you click Start; the tablet streams its pixels.")
                                StatusRow(title: "Client Connected",
                                          status: settings.connectedDisplayIndices.contains(selectedDisplayIndex) ? "Yes" : "No",
                                          color: settings.connectedDisplayIndices.contains(selectedDisplayIndex) ? .green : .secondary,
                                          hint: "Whether the Android client app currently has an active stream session.")
                                StatusRow(
                                    title: ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 ? "Screen & System Audio" : "Screen Recording",
                                    status: settings.hasScreenRecordingPermission ? "Granted" : "Required",
                                    color: settings.hasScreenRecordingPermission ? .green : .red,
                                    hint: "macOS privacy permission required to capture the virtual display. Grant in System Settings → Privacy & Security → Screen Recording."
                                )
                                StatusRow(title: "Accessibility",
                                          status: settings.hasAccessibilityPermission ? "Granted" : "Optional",
                                          color: settings.hasAccessibilityPermission ? .green : .orange,
                                          hint: "Optional permission. Required only if you want touch/tap input from the tablet to control the Mac. Streaming works without it.")
                                if settings.isRunning {
                                    StatusRow(title: "Capture Method",
                                              status: settings.captureMethodsByDisplay[selectedDisplayIndex] ?? "Initializing...",
                                              color: (settings.captureMethodsByDisplay[selectedDisplayIndex] ?? "").contains("fallback") ? .orange : .green,
                                              hint: "Which macOS API is currently capturing the virtual display. SCStream is the modern path; CGDisplayStream fallback activates if SCStream fails (e.g. on certain virtual display configs).")
                                }

                                // Mode-aware contextual rows
                                Divider().padding(.vertical, 4)
                                if settings.mode(for: selectedDisplayIndex) == .usb {
                                    StatusRow(title: "ADB server",
                                              status: settings.adbInstalled ? "Running" : "Not running",
                                              color: settings.adbInstalled ? .green : .red,
                                              hint: "USB uses the local ADB server. SideScreen does not launch external tools or request external disk access. Start the server once in Terminal before using USB.")
                                    if !settings.adbInstalled {
                                        Text("Run in Terminal: adb start-server")
                                            .font(.system(size: 10, design: .monospaced))
                                            .padding(6)
                                            .background(Color.black.opacity(0.08))
                                            .cornerRadius(4)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .textSelection(.enabled)
                                    }
                                    StatusRow(title: "ADB reverse",
                                              status: settings.adbReverseConfiguredPorts.contains(
                                                  DisplaySettings.port(base: settings.port, displayIndex: selectedDisplayIndex) ?? 0
                                              ) ? "OK" : "Pending",
                                              color: settings.adbReverseConfiguredPorts.contains(
                                                  DisplaySettings.port(base: settings.port, displayIndex: selectedDisplayIndex) ?? 0
                                              ) ? .green : .orange,
                                              hint: "Whether ADB reverse is configured for every USB desktop's video and control ports. The Mac app sets these up automatically after the tablet is plugged in and authorized.")
                                    StatusRow(title: "USB device",
                                              status: settings.usbDeviceConnected ? "Detected" : "Not detected",
                                              color: settings.usbDeviceConnected ? .green : .red,
                                              hint: "An Android device authorized for ADB and visible to your Mac. Plug in via USB-C and tap Allow on the device's USB debugging prompt.")
                                }
                                if settings.mode(for: selectedDisplayIndex) == .wireless {
                                    StatusRow(title: "WiFi",
                                              status: settings.wifiConnected ? "Connected" : "Disconnected",
                                              color: settings.wifiConnected ? .green : .red,
                                              hint: "Whether the Mac currently has a working internet route. Wireless mode requires the Mac to be on a WiFi (or Ethernet) network — the same network the tablet is on.")
                                    StatusRow(title: "Listening on",
                                              status: settings.listeningAddress.flatMap { address in
                                                  DisplaySettings.port(base: settings.port, displayIndex: selectedDisplayIndex).map { "\(address):\($0)" }
                                              } ?? "—",
                                              color: settings.listeningAddress != nil ? .green : .secondary,
                                              hint: "The LAN address the tablet must reach. The QR code embeds this exact host:port — if it changes (e.g. you switch WiFi), re-scan the new QR on the tablet.")
                                }

                                if !settings.hasScreenRecordingPermission {
                                    VStack(alignment: .leading, spacing: 8) {
                                        HStack(spacing: 6) {
                                            Image(systemName: "exclamationmark.triangle.fill")
                                                .foregroundColor(.orange)
                                            Text(ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 ? "Screen & System Audio Recording Required" : "Screen Recording Required")
                                                .font(.system(size: 12, weight: .medium))
                                        }
                                        Text(ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26
                                            ? "Required to capture the virtual display. Go to System Settings > Privacy & Security > Screen & System Audio Recording."
                                            : "Required to capture the virtual display.")
                                            .font(.system(size: 11))
                                            .foregroundColor(.secondary)
                                        Button(action: {
                                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                                        }) {
                                            HStack {
                                                Image(systemName: "gear")
                                                Text("Open System Settings")
                                            }
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)
                                    }
                                    .padding(10)
                                    .background(Color.orange.opacity(0.1))
                                    .cornerRadius(8)
                                }

                                if !settings.hasAccessibilityPermission {
                                    VStack(alignment: .leading, spacing: 8) {
                                        HStack(spacing: 6) {
                                            Image(systemName: "hand.tap.fill")
                                                .foregroundColor(.blue)
                                            Text("Enable Touch Control")
                                                .font(.system(size: 12, weight: .medium))
                                        }
                                        Text("Control your Mac from your tablet.")
                                            .font(.system(size: 11))
                                            .foregroundColor(.secondary)
                                        Button(action: {
                                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                                        }) {
                                            HStack {
                                                Image(systemName: "gear")
                                                Text("Open Settings")
                                            }
                                            .frame(maxWidth: .infinity)
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)
                                    }
                                    .padding(10)
                                    .background(Color.blue.opacity(0.08))
                                    .cornerRadius(8)
                                }
                            }
                        }

                        // Performance (when connected)
                        if settings.connectedDisplayIndices.contains(selectedDisplayIndex) {
                            FrostedGroupBox(title: "Performance", icon: "speedometer") {
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text("FPS")
                                            .font(.system(size: 10))
                                            .foregroundColor(.secondary)
                                        Text(String(format: "%.1f", settings.fpsByDisplay[selectedDisplayIndex] ?? 0))
                                            .font(.system(size: 16, weight: .semibold))
                                            .foregroundColor(.green)
                                    }
                                    Spacer()
                                    VStack(alignment: .leading) {
                                        Text("Bitrate")
                                            .font(.system(size: 10))
                                            .foregroundColor(.secondary)
                                        Text(String(format: "%.1f Mbps", settings.bitrateByDisplay[selectedDisplayIndex] ?? 0))
                                            .font(.system(size: 16, weight: .semibold))
                                            .foregroundColor(.accentColor)
                                    }
                                }
                            }
                        }

                        SettingsSectionHeader(title: "General")

                        // Startup / headless behaviour
                        FrostedGroupBox(title: "Startup", icon: "power") {
                            VStack(alignment: .leading, spacing: 12) {
                                if #available(macOS 13.0, *) {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("Launch at Login")
                                                .font(.system(size: 12, weight: .medium))
                                            Text("Run SideScreen in the background automatically after you log in.")
                                                .font(.system(size: 10))
                                                .foregroundColor(.secondary)
                                        }
                                        Spacer()
                                        Toggle("", isOn: Binding(
                                            get: { daemonEnabled },
                                            set: { newValue in
                                                do {
                                                    if newValue {
                                                        try DaemonManager.shared.enable()
                                                    } else {
                                                        try DaemonManager.shared.disable()
                                                    }
                                                } catch {
                                                    print("Daemon toggle failed: \(error)")
                                                }
                                                daemonEnabled = DaemonManager.shared.isEnabled
                                            }
                                        ))
                                        .labelsHidden()
                                    }
                                    Divider()
                                }

                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Auto-start streaming on launch")
                                            .font(.system(size: 12, weight: .medium))
                                        Text("Start the server automatically when the app opens, so the tablet can connect without touching the Mac.")
                                            .font(.system(size: 10))
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    Toggle("", isOn: $settings.autoStartStreamingOnLaunch)
                                        .labelsHidden()
                                }

                                Divider()

                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Startup mode for Display 1")
                                            .font(.system(size: 12, weight: .medium))
                                        Text("Other displays keep their saved USB/Wireless modes.")
                                            .font(.system(size: 10))
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    StableSegmentedPicker(selection: $settings.startupMode,
                                        choices: [("USB", ConnectionMode.usb), ("Wireless", ConnectionMode.wireless)])
                                    .frame(width: 150)
                                    .disabled(!settings.autoStartStreamingOnLaunch)
                                }
                            }
                        }
                        .onAppear {
                            if #available(macOS 13.0, *) {
                                daemonEnabled = DaemonManager.shared.isEnabled
                            }
                        }
                    }
                    // Reserve room for the legacy macOS scrollbar as well as
                    // overlay scrollers. Control updates must not negotiate a
                    // wider ideal width and then shrink back to the viewport.
                    .frame(width: 420, alignment: .leading)
                    .modifier(GlassCardContainer())
                    .padding(20)
                }

                // Footer
                VStack(spacing: 0) {
                    Rectangle()
                        .fill(Color.primary.opacity(0.06))
                        .frame(height: 1)

                    HStack(spacing: 12) {
                        Button(action: {
                            settings.toggleServer()
                        }) {
                            HStack(spacing: 6) {
                                Image(systemName: settings.isRunning ? "stop.fill" : "play.fill")
                                    .font(.system(size: 12))
                                Text(settings.isRunning ? "Stop" : "Start")
                                    .font(.system(size: 13, weight: .medium))
                            }
                            .frame(width: 90)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(settings.isRunning ? .red : .accentColor)
                        .controlSize(.large)
                        .disabled(!settings.hasScreenRecordingPermission || settings.isTransitioning)

                        if settings.isRunning {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(Color.green)
                                    .frame(width: 8, height: 8)
                                    .overlay {
                                        Circle()
                                            .stroke(Color.green.opacity(0.3), lineWidth: 2)
                                            .scaleEffect(1.5)
                                    }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Running")
                                        .font(.system(size: 12, weight: .medium))
                                    if !wirelessDisplayPorts.isEmpty {
                                        Text(wirelessDisplayPorts.map { "D\($0.index + 1):\($0.port)" }.joined(separator: "  ·  "))
                                            .font(.system(size: 10, design: .monospaced))
                                            .lineLimit(2)
                                    }
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background {
                                Capsule().fill(Color(nsColor: .controlBackgroundColor))
                                    .overlay {
                                        Capsule().strokeBorder(Color.green.opacity(0.2), lineWidth: 1)
                                    }
                            }
                            .transition(.scale.combined(with: .opacity))
                        }

                        Spacer()

                        // Restart button
                        Button(action: {
                            restartApp()
                        }) {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(.secondary)
                                .frame(width: 32, height: 32)
                                .background {
                                    Circle().fill(Color(nsColor: .controlBackgroundColor))
                                        .overlay {
                                            Circle().strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
                                        }
                                }
                        }
                        .buttonStyle(.plain)
                        .help("Restart App")

                        // Quit button
                        Button(action: {
                            NSApp.terminate(nil)
                        }) {
                            Image(systemName: "power")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(.secondary)
                                .frame(width: 32, height: 32)
                                .background {
                                    Circle().fill(Color(nsColor: .controlBackgroundColor))
                                        .overlay {
                                            Circle().strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
                                        }
                                }
                        }
                        .buttonStyle(.plain)
                        .help("Quit Side Screen (⌘Q)")
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
                    .background(Color(nsColor: .controlBackgroundColor))
                }
            }
        }
        .frame(width: 480, height: 780)
        .onChange(of: selectedDisplayIndex) { _ in syncCustomResolutionFields() }
        .onChange(of: settings.displayCount) { count in
            selectedDisplayIndex = min(selectedDisplayIndex, max(0, count - 1))
        }
    }

    /// Restart the app by launching a new instance and terminating current one
    private func restartApp() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { app, error in
            DispatchQueue.main.async {
                if app != nil { NSApp.terminate(nil) }
                else { debugLog("Could not restart SideScreen: \(String(describing: error))") }
            }
        }
    }
}

// MARK: - Supporting Views

/// Labels a run of cards: the selected display's, shared connections, general.
private struct SettingsSectionHeader: View {
    let title: String
    var body: some View {
        Text(title.uppercased())
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(.secondary)
            .padding(.leading, 6)
            .padding(.top, 6)
    }
}

struct StatusRow: View {
    let title: String
    let status: String
    let color: Color
    var hint: String?
    @State private var showHint = false
    @State private var hovering = false

    var body: some View {
        HStack {
            Text(title)
                .font(.system(size: 12))
            if let hint = hint {
                Button(action: { showHint.toggle() }) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 11))
                        .foregroundColor(hovering ? .accentColor : .secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering = $0 }
                .help(hint)
                .popover(isPresented: $showHint, arrowEdge: .top) {
                    Text(hint)
                        .font(.system(size: 12))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: 280, alignment: .leading)
                        .padding(12)
                }
            }
            Spacer()
            HStack(spacing: 6) {
                Circle()
                    .fill(color)
                    .frame(width: 6, height: 6)
                Text(status)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(color)
            }
        }
    }
}

struct ResolutionRow: View {
    let resolution: String
    let isSelected: Bool
    var note: String? = nil
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack {
                Text(resolution.replacingOccurrences(of: "x", with: " x "))
                    .font(.system(size: 12))
                if let note {
                    Text(note)
                        .font(.system(size: 10))
                        .foregroundColor(isSelected ? .white.opacity(0.8) : .secondary)
                }
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.white)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(isSelected ? Color.accentColor : (isHovered ? Color.primary.opacity(0.05) : Color.clear))
            .foregroundColor(isSelected ? .white : .primary)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

struct BitrateButton: View {
    let label: String
    let value: Int
    let currentValue: Int
    let disabled: Bool
    let action: () -> Void
    @State private var isHovered = false

    var isSelected: Bool { currentValue == value }

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.accentColor)
                    } else {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color(nsColor: .controlBackgroundColor))
                            .overlay {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
                            }
                    }
                }
                .foregroundColor(isSelected ? .white : (disabled ? .secondary : .primary))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
        .onHover { isHovered = $0 }
    }
}

struct RotationButton: View {
    let degrees: Int
    let label: String
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                RoundedRectangle(cornerRadius: 2)
                    .stroke(isSelected ? Color.accentColor : Color.secondary.opacity(0.5), lineWidth: 1)
                    .frame(width: degrees == 90 || degrees == 270 ? 16 : 24, height: degrees == 90 || degrees == 270 ? 24 : 16)

                Text("\(label)")
                    .font(.system(size: 9))
                    .foregroundColor(isSelected ? .accentColor : .secondary)
            }
            .frame(width: 50, height: 40)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.accentColor.opacity(0.15))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.accentColor, lineWidth: 1)
                        }
                } else {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
                        }
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Display Settings

struct DisplayProfile: Codable, Equatable {
    var resolution: String
    var refreshRate: Int
    var hiDPI: Bool
    var rotation: Int
    var touchEnabled: Bool
    var bitrate: Int
    var quality: String
    var gamingBoost: Bool
    var shadowLift: Double
    /// Off skips shadow processing for this display; `shadowLift` is kept.
    var shadowLiftEnabled: Bool = true
    var showAllResolutions: Bool
    var customWidth: Int
    var customHeight: Int

    var effectiveBitrate: Int { max(bitrate, 5) }
    /// Percent handed to the encoders; 0 means no processing at all.
    var effectiveShadowLift: Double { shadowLiftEnabled ? shadowLift : 0 }
    var effectiveQuality: String { gamingBoost ? "ultralow" : quality }
    var effectiveRefreshRate: Int { gamingBoost ? 120 : refreshRate }
    var resolutionSize: (width: Int, height: Int) {
        let components = resolution.split(separator: "x")
        let width = components.first.flatMap { Int($0) } ?? 1920
        let height = components.dropFirst().first.flatMap { Int($0) } ?? 1200
        return rotation == 90 || rotation == 270 ? (height, width) : (width, height)
    }
}

extension DisplayProfile {
    /// Profiles saved before the Shadow Lift switch have no `shadowLiftEnabled`:
    /// treat a non-zero amount as on so existing setups keep their look.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        resolution = try c.decode(String.self, forKey: .resolution)
        refreshRate = try c.decode(Int.self, forKey: .refreshRate)
        hiDPI = try c.decode(Bool.self, forKey: .hiDPI)
        rotation = try c.decode(Int.self, forKey: .rotation)
        touchEnabled = try c.decode(Bool.self, forKey: .touchEnabled)
        bitrate = try c.decode(Int.self, forKey: .bitrate)
        quality = try c.decode(String.self, forKey: .quality)
        gamingBoost = try c.decode(Bool.self, forKey: .gamingBoost)
        shadowLift = try c.decode(Double.self, forKey: .shadowLift)
        shadowLiftEnabled = try c.decodeIfPresent(Bool.self, forKey: .shadowLiftEnabled) ?? (shadowLift > 0)
        showAllResolutions = try c.decode(Bool.self, forKey: .showAllResolutions)
        customWidth = try c.decode(Int.self, forKey: .customWidth)
        customHeight = try c.decode(Int.self, forKey: .customHeight)
    }
}

class DisplaySettings: ObservableObject {
    static let maxDisplayCount = 4
    private let defaults: UserDefaults
    private let keyPrefix = "SideScreen_"

    @Published var resolution: String {
        didSet { save("resolution", resolution) }
    }
    @Published var displayCount: Int {
        didSet { save("displayCount", displayCount) }
    }
    @Published var refreshRate: Int {
        didSet { save("refreshRate", refreshRate) }
    }
    @Published var hiDPI: Bool {
        didSet { save("hiDPI", hiDPI) }
    }
    @Published var deviceIDs: [Int: String] = Dictionary(uniqueKeysWithValues:
        (UserDefaults.standard.dictionary(forKey: "SideScreen_deviceBindings") as? [String: String] ?? [:])
            .compactMap { key, value -> (Int, String)? in
                guard let index = Int(key), (0..<4).contains(index), UUID(uuidString: value) != nil else { return nil }
                return (index, value)
            })

    func rememberDevice(_ id: String, for index: Int) {
        guard UUID(uuidString: id) != nil else { return }
        deviceIDs[index] = id
        UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: deviceIDs.map { (String($0.key), $0.value) }),
                                  forKey: "SideScreen_deviceBindings")
    }
    func hasDeviceProfile(for index: Int) -> Bool {
        guard let id = deviceIDs[index] else { return false }
        return UserDefaults.standard.data(forKey: "SideScreen_deviceProfile_\(id)") != nil
    }
    func saveDeviceProfile(for index: Int) {
        guard let id = deviceIDs[index], let data = try? JSONEncoder().encode(profile(for: index)) else { return }
        objectWillChange.send()
        UserDefaults.standard.set(data, forKey: "SideScreen_deviceProfile_\(id)")
    }
    func restoreDeviceProfile(for index: Int) {
        // Restoring display geometry while connected would restart the other
        // tablet too. Make this an explicit stopped-service operation.
        guard !isRunning, let id = deviceIDs[index],
              let data = UserDefaults.standard.data(forKey: "SideScreen_deviceProfile_\(id)"),
              let p = try? JSONDecoder().decode(DisplayProfile.self, from: data) else { return }
        setProfileValue(\.resolution, p.resolution, for: index)
        setProfileValue(\.refreshRate, p.refreshRate, for: index)
        setProfileValue(\.hiDPI, p.hiDPI, for: index)
        setProfileValue(\.rotation, p.rotation, for: index)
        setProfileValue(\.touchEnabled, p.touchEnabled, for: index)
        setProfileValue(\.bitrate, p.bitrate, for: index)
        setProfileValue(\.quality, p.quality, for: index)
        setProfileValue(\.gamingBoost, p.gamingBoost, for: index)
        setProfileValue(\.shadowLift, p.shadowLift, for: index)
        setProfileValue(\.shadowLiftEnabled, p.shadowLiftEnabled, for: index)
        setProfileValue(\.showAllResolutions, p.showAllResolutions, for: index)
        setProfileValue(\.customWidth, p.customWidth, for: index)
        setProfileValue(\.customHeight, p.customHeight, for: index)
    }

    @Published var automaticBitrate: Bool {
        didSet { save("automaticBitrate", automaticBitrate) }
    }
    @Published var bitrate: Int {
        didSet { save("bitrate", bitrate) }
    }
    @Published var quality: String {
        didSet { save("quality", quality) }
    }
    @Published var shadowLift: Double {
        didSet {
            ShadowLiftControl.amount = profile(for: 0).effectiveShadowLift / 100
            save("shadowLift", min(100, max(0, shadowLift)))
        }
    }
    @Published var shadowLiftEnabled: Bool {
        didSet {
            ShadowLiftControl.amount = profile(for: 0).effectiveShadowLift / 100
            save("shadowLiftEnabled", shadowLiftEnabled)
        }
    }
    @Published var gamingBoost: Bool {
        didSet { save("gamingBoost", gamingBoost) }
    }
    @Published var port: UInt16 {
        didSet { save("port", Int(port)) }
    }
    @Published var rotation: Int {
        didSet { save("rotation", rotation) }
    }
    @Published var showAllResolutions: Bool {
        didSet { save("showAllResolutions", showAllResolutions) }
    }
    @Published var customWidth: Int {
        didSet { save("customWidth", customWidth) }
    }
    @Published var customHeight: Int {
        didSet { save("customHeight", customHeight) }
    }
    @Published var touchEnabled: Bool {
        didSet { save("touchEnabled", touchEnabled) }
    }
    @Published var connectionMode: ConnectionMode {
        didSet { save("connectionMode", connectionMode.rawValue) }
    }
    @Published var additionalConnectionModes: [ConnectionMode] {
        didSet { save("additionalConnectionModes", additionalConnectionModes.map(\.rawValue)) }
    }
    @Published var additionalProfiles: [DisplayProfile] = [] {
        didSet {
            if let data = try? JSONEncoder().encode(additionalProfiles) {
                save("additionalProfiles", data)
            }
        }
    }
    @Published var autoStartStreamingOnLaunch: Bool {
        didSet { save("autoStartStreamingOnLaunch", autoStartStreamingOnLaunch) }
    }
    @Published var startupMode: ConnectionMode {
        didSet { save("startupMode", startupMode.rawValue) }
    }

    // Runtime state (not persisted)
    @Published var displayCreated = false
    @Published var clientConnected = false
    @Published var connectedDisplayIndices: Set<Int> = []
    @Published var createdDisplayIndices: Set<Int> = []
    @Published var captureMethodsByDisplay: [Int: String] = [:]
    @Published var fpsByDisplay: [Int: Double] = [:]
    @Published var bitrateByDisplay: [Int: Double] = [:]
    /// Device name of the wireless client currently streaming (nil when none).
    /// WirelessSection reads this to show a "Connected" badge on the matching row.
    @Published var currentWirelessDevice: String?
    @Published var additionalWirelessDevices: Set<String> = []
    @Published var hasScreenRecordingPermission = false
    @Published var hasAccessibilityPermission = false
    @Published var adbInstalled = false
    @Published var adbReverseConfigured = false
    @Published var adbReverseConfiguredPorts: Set<UInt16> = []
    @Published var usbDeviceConnected = false
    @Published var wifiConnected = false
    @Published var listeningAddress: String?
    @Published var isRunning = false
    /// A start, stop or restart is in progress; Start/Stop is disabled meanwhile.
    @Published var isTransitioning = false
    @Published var currentFPS: Double = 0
    @Published var currentBitrate: Double = 0
    @Published var captureMethod: String = "Initializing..."

    var onToggleServer: (() -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.resolution = defaults.string(forKey: keyPrefix + "resolution") ?? "1920x1200"
        self.displayCount = min(Self.maxDisplayCount, max(1,
            defaults.object(forKey: keyPrefix + "displayCount") as? Int ?? 1))
        self.refreshRate = defaults.object(forKey: keyPrefix + "refreshRate") as? Int ?? 60  // Default: 60 — balanced for most tablets. 120 may saturate high-res panel pipelines.
        self.hiDPI = defaults.bool(forKey: keyPrefix + "hiDPI")
        self.automaticBitrate = defaults.bool(forKey: keyPrefix + "automaticBitrate")
        self.bitrate = defaults.object(forKey: keyPrefix + "bitrate") as? Int ?? 60  // Default: 60 Mbps target
        self.quality = defaults.string(forKey: keyPrefix + "quality") ?? "medium"  // Default: sharp text (HW encoder meets RealTime deadlines fine at this level)
        self.gamingBoost = defaults.bool(forKey: keyPrefix + "gamingBoost")
        let savedShadowLift = defaults.double(forKey: keyPrefix + "shadowLift")
        let initialShadowLift = savedShadowLift.isFinite ? min(100, max(0, savedShadowLift)) : 0
        self.shadowLift = initialShadowLift
        self.shadowLiftEnabled = defaults.object(forKey: keyPrefix + "shadowLiftEnabled") as? Bool ?? (initialShadowLift > 0)
        // Default port 54321 (was 8888 in <=0.7.1; 8888 collides with jupyter/splunk/HP printers).
        // Existing users keep their saved value.
        self.port = UInt16(defaults.object(forKey: keyPrefix + "port") as? Int ?? 54321)
        self.rotation = defaults.object(forKey: keyPrefix + "rotation") as? Int ?? 0
        self.showAllResolutions = defaults.bool(forKey: keyPrefix + "showAllResolutions")
        self.customWidth = defaults.object(forKey: keyPrefix + "customWidth") as? Int ?? 1920
        self.customHeight = defaults.object(forKey: keyPrefix + "customHeight") as? Int ?? 1200
        self.touchEnabled = defaults.object(forKey: keyPrefix + "touchEnabled") as? Bool ?? true
        let modeRaw = defaults.string(forKey: keyPrefix + "connectionMode") ?? ConnectionMode.usb.rawValue
        let initialMode = ConnectionMode(rawValue: modeRaw) ?? .usb
        self.connectionMode = initialMode
        let savedModes = defaults.stringArray(forKey: keyPrefix + "additionalConnectionModes") ?? []
        self.additionalConnectionModes = (0..<(Self.maxDisplayCount - 1)).map { index in
            index < savedModes.count ? (ConnectionMode(rawValue: savedModes[index]) ?? initialMode) : initialMode
        }
        self.autoStartStreamingOnLaunch = defaults.object(forKey: keyPrefix + "autoStartStreamingOnLaunch") as? Bool ?? false
        let startupRaw = defaults.string(forKey: keyPrefix + "startupMode") ?? modeRaw
        self.startupMode = ConnectionMode(rawValue: startupRaw) ?? .usb

        let primary = profile(for: 0)
        let savedProfiles = defaults.data(forKey: keyPrefix + "additionalProfiles")
            .flatMap { try? JSONDecoder().decode([DisplayProfile].self, from: $0) } ?? []
        self.additionalProfiles = (0..<(Self.maxDisplayCount - 1)).map { index in
            index < savedProfiles.count ? savedProfiles[index] : primary
        }

        ShadowLiftControl.amount = profile(for: 0).effectiveShadowLift / 100
        print("Loaded settings: \(resolution) @ \(refreshRate)Hz, bitrate=\(bitrate), quality=\(quality)")
    }

    private func save(_ key: String, _ value: Any) {
        defaults.set(value, forKey: keyPrefix + key)
    }

    var hasUSBDisplay: Bool { (0..<displayCount).contains { mode(for: $0) == .usb } }
    var hasWirelessDisplay: Bool { (0..<displayCount).contains { mode(for: $0) == .wireless } }

    func mode(for index: Int) -> ConnectionMode {
        guard index > 0 else { return connectionMode }
        return additionalConnectionModes.indices.contains(index - 1)
            ? additionalConnectionModes[index - 1] : connectionMode
    }

    func setMode(_ mode: ConnectionMode, for index: Int) {
        guard (0..<displayCount).contains(index), self.mode(for: index) != mode else { return }
        if index == 0 {
            connectionMode = mode
        } else {
            additionalConnectionModes[index - 1] = mode
        }
    }

    func profile(for index: Int) -> DisplayProfile {
        if index > 0, additionalProfiles.indices.contains(index - 1) {
            return additionalProfiles[index - 1]
        }
        return DisplayProfile(
            resolution: resolution, refreshRate: refreshRate, hiDPI: hiDPI,
            rotation: rotation, touchEnabled: touchEnabled, bitrate: bitrate,
            quality: quality, gamingBoost: gamingBoost, shadowLift: shadowLift,
            shadowLiftEnabled: shadowLiftEnabled, showAllResolutions: showAllResolutions,
            customWidth: customWidth, customHeight: customHeight
        )
    }

    func setProfileValue<Value>(_ keyPath: WritableKeyPath<DisplayProfile, Value>,
                                _ value: Value, for index: Int) {
        guard (0..<Self.maxDisplayCount).contains(index) else { return }
        var profile = profile(for: index)
        profile[keyPath: keyPath] = value
        if index > 0 {
            additionalProfiles[index - 1] = profile
            return
        }
        if resolution != profile.resolution { resolution = profile.resolution }
        if refreshRate != profile.refreshRate { refreshRate = profile.refreshRate }
        if hiDPI != profile.hiDPI { hiDPI = profile.hiDPI }
        if rotation != profile.rotation { rotation = profile.rotation }
        if touchEnabled != profile.touchEnabled { touchEnabled = profile.touchEnabled }
        if bitrate != profile.bitrate { bitrate = profile.bitrate }
        if quality != profile.quality { quality = profile.quality }
        if gamingBoost != profile.gamingBoost { gamingBoost = profile.gamingBoost }
        if shadowLift != profile.shadowLift { shadowLift = profile.shadowLift }
        if shadowLiftEnabled != profile.shadowLiftEnabled { shadowLiftEnabled = profile.shadowLiftEnabled }
        if showAllResolutions != profile.showAllResolutions { showAllResolutions = profile.showAllResolutions }
        if customWidth != profile.customWidth { customWidth = profile.customWidth }
        if customHeight != profile.customHeight { customHeight = profile.customHeight }
    }

    func applySharpTextProfile(for index: Int) {
        guard !isRunning, (0..<displayCount).contains(index) else { return }
        setProfileValue(\.gamingBoost, false, for: index)
        setProfileValue(\.hiDPI, true, for: index)
        setProfileValue(\.quality, "high", for: index)
        setProfileValue(\.refreshRate, 60, for: index)
        setProfileValue(\.bitrate, 40, for: index)
    }

    func usbPorts() -> [UInt16] {
        (0..<displayCount).compactMap { index in
            mode(for: index) == .usb ? Self.port(base: port, displayIndex: index) : nil
        }
    }

    func wirelessPorts() -> [(index: Int, port: UInt16)] {
        (0..<displayCount).compactMap { index in
            guard mode(for: index) == .wireless,
                  let displayPort = Self.port(base: port, displayIndex: index) else { return nil }
            return (index: index, port: displayPort)
        }
    }

    func firstWirelessPort() -> UInt16? {
        (0..<displayCount).first(where: { mode(for: $0) == .wireless })
            .flatMap { Self.port(base: port, displayIndex: $0) }
    }

    struct ResolutionGroup: Identifiable {
        let id = UUID()
        let name: String
        let ratio: String
        let resolutions: [String]
    }

    /// Half of a tablet panel: with HiDPI on, the stream matches the panel 1:1,
    /// which looked as sharp as Sidecar. Non-integer scaling looked soft (2026-10-30).
    static let hiDPIPanels: [String: String] = [
        "1024x768": "iPad 9.7\"",
        "1080x810": "iPad 10.2\"",
        "1180x820": "iPad 10.9\"",
        "1194x834": "iPad Pro 11\"",
        "1280x800": "Android 2560×1600",
        "1366x1024": "iPad Pro 12.9\"",
        "1400x876": "Galaxy Tab S7+"
    ]

    /// More desktop than a 1:1 tablet preset: rendered at 2×, then scaled down
    /// to the panel, so text is a little softer.
    static let largeHiDPINotes: [String: String] = [
        "1440x1080": "4:3 tablets",
        "1600x1200": "4:3 tablets",
        "1600x1000": "16:10 tablets",
        "1680x1050": "16:10 tablets",
        "1920x1200": "16:10 tablets"
    ]

    static let resolutionGroups: [ResolutionGroup] = [
        ResolutionGroup(name: "HiDPI", ratio: "Turn on HiDPI below", resolutions: [
            "1024x768", "1080x810", "1180x820", "1194x834", "1280x800", "1366x1024", "1400x876"
        ]),
        ResolutionGroup(name: "HiDPI Large", ratio: "More space, slightly softer", resolutions: [
            "1440x1080", "1600x1200", "1600x1000", "1680x1050", "1920x1200"
        ]),
        ResolutionGroup(name: "Standard", ratio: "Mainstream", resolutions: [
            "1920x1080", "2560x1440", "2560x1600", "3840x2160"
        ])
    ]

    static var allResolutions: [String] {
        resolutionGroups.flatMap { $0.resolutions }
    }

    /// Reserve video, control, UDP video, and diagnostics for every display.
    static func port(base: UInt16, displayIndex: Int) -> UInt16? {
        guard displayIndex >= 0 && displayIndex < maxDisplayCount else { return nil }
        let value = Int(base) + displayIndex * 4
        guard base > 0 && value + 3 <= Int(UInt16.max) else { return nil }
        return UInt16(value)
    }

    /// The configured bitrate is AUTHORITATIVE — the encoder targets it
    /// as-is, no hidden link-based caps. Rationale: whether to trade latency
    /// against quality is the user's call, made by adjusting this setting.
    /// If the chosen rate exceeds what the link can carry (usable WiFi is
    /// roughly 30-40Mbps, adb-over-USB roughly 150-250Mbps), TCP queues grow
    /// and input lag rises — the stale-frame guard and sync recovery keep the
    /// stream alive, and the fix is for the user to lower the value here.
    var effectiveBitrate: Int {
        return max(bitrate, 5)
    }

    var effectiveQuality: String {
        return gamingBoost ? "ultralow" : quality
    }

    var effectiveRefreshRate: Int {
        return gamingBoost ? 120 : refreshRate
    }

    func toggleServer() {
        onToggleServer?()
    }

    func resetToDefaults() {
        let keys = ["resolution", "displayCount", "connectionMode", "additionalConnectionModes", "additionalProfiles", "refreshRate", "hiDPI", "bitrate", "quality",
                    "gamingBoost", "port", "rotation", "showAllResolutions",
                    "customWidth", "customHeight", "touchEnabled", "autoStartStreamingOnLaunch", "startupMode"]
        for key in keys {
            defaults.removeObject(forKey: keyPrefix + key)
        }

        resolution = "1920x1200"
        displayCount = 1
        connectionMode = .usb
        additionalConnectionModes = Array(repeating: .usb, count: Self.maxDisplayCount - 1)
        refreshRate = 120  // Default: highest FPS
        hiDPI = false
        bitrate = 60  // Default: 60 Mbps target
        quality = "medium"  // Default: sharp text
        gamingBoost = false
        shadowLift = 0
        shadowLiftEnabled = false
        port = 54321
        rotation = 0
        showAllResolutions = false
        customWidth = 1920
        customHeight = 1200
        touchEnabled = true
        autoStartStreamingOnLaunch = false
        startupMode = .usb
        additionalProfiles = Array(repeating: profile(for: 0), count: Self.maxDisplayCount - 1)

        print("Settings reset to defaults")
    }

    var resolutionSize: (width: Int, height: Int) {
        let parts = resolution.split(separator: "x")
        let baseWidth = Int(parts[0]) ?? 1920
        let baseHeight = Int(parts[1]) ?? 1200
        if rotation == 90 || rotation == 270 {
            return (baseHeight, baseWidth)
        }
        return (baseWidth, baseHeight)
    }

    static func isValidCustomResolution(width: Int, height: Int) -> Bool {
        width >= 640 && width <= 7680 && height >= 480 && height <= 4320
    }

    func applyCustomResolution() {
        if DisplaySettings.isValidCustomResolution(width: customWidth, height: customHeight) {
            resolution = "\(customWidth)x\(customHeight)"
        }
    }
}

// MARK: - Window Controller

class SettingsWindowController: NSWindowController, NSWindowDelegate {
    convenience init(settings: DisplaySettings) {
        let window = ConstrainedWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 780),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )

        window.title = "Side Screen"
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .windowBackgroundColor
        window.isMovable = false // ConstrainedWindow.sendEvent drags it
        window.center()
        let hostingView = NSHostingView(rootView: SettingsView(settings: settings))
        // This window has a fixed content size; SwiftUI ideal-size updates
        // should not feed back into AppKit window constraints on every edit.
        hostingView.sizingOptions = []
        window.contentView = hostingView
        window.setContentSize(NSSize(width: 480, height: 780))
        window.isReleasedWhenClosed = false

        self.init(window: window)
        window.delegate = self
    }

    private var pendingReachabilityCheck: DispatchWorkItem?

    func windowDidMove(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        keepReachableOnceReleased(window)
    }

    /// Moving the window under a drag leaves it offset from the cursor for the
    /// rest of the drag, and `window.screen` can lag while crossing displays, so
    /// the check waits for the mouse button (2026-11-01).
    private func keepReachableOnceReleased(_ window: NSWindow) {
        pendingReachabilityCheck?.cancel()
        guard NSEvent.pressedMouseButtons == 0 else {
            let retry = DispatchWorkItem { [weak self, weak window] in
                guard let self, let window else { return }
                self.keepReachableOnceReleased(window)
            }
            pendingReachabilityCheck = retry
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: retry)
            return
        }
        guard let screen = window.screen ?? NSScreen.main else { return }
        let frame = ConstrainedWindow.reachableFrame(window.frame, in: screen.visibleFrame)
        if window.frame != frame {
            window.setFrame(frame, display: true)
        }
    }
}

class ConstrainedWindow: NSWindow {
    /// `frame`, moved only as far as needed to keep a grabbable part in `visibleFrame`.
    static func reachableFrame(_ frame: NSRect, in visibleFrame: NSRect) -> NSRect {
        var reachable = frame
        let minVisibleWidth: CGFloat = 100
        let minVisibleHeight: CGFloat = 50

        if reachable.maxX < visibleFrame.minX + minVisibleWidth {
            reachable.origin.x = visibleFrame.minX - reachable.width + minVisibleWidth
        } else if reachable.minX > visibleFrame.maxX - minVisibleWidth {
            reachable.origin.x = visibleFrame.maxX - minVisibleWidth
        }

        if reachable.maxY < visibleFrame.minY + minVisibleHeight {
            reachable.origin.y = visibleFrame.minY - reachable.height + minVisibleHeight
        } else if reachable.minY > visibleFrame.maxY - minVisibleHeight {
            reachable.origin.y = visibleFrame.maxY - minVisibleHeight
        }

        return reachable
    }

    /// The title bar drags the window here rather than through the system: a
    /// system drag snapped this window back after crossing a display, leaving
    /// it far from the cursor (2026-11-01: 22 of 29 drags, with no setFrame
    /// from this app; Brave, same displays, 0 of 8). Needs `isMovable = false`.
    override func sendEvent(_ event: NSEvent) {
        guard event.type == .leftMouseDown, event.clickCount == 1, isInDraggableTitleBar(event.locationInWindow) else {
            super.sendEvent(event)
            return
        }
        makeKeyAndOrderFront(nil)
        let startCursor = NSEvent.mouseLocation
        let startOrigin = frame.origin
        while let next = nextEvent(matching: [.leftMouseDragged, .leftMouseUp]), next.type == .leftMouseDragged {
            let cursor = NSEvent.mouseLocation
            setFrameOrigin(NSPoint(x: startOrigin.x + cursor.x - startCursor.x,
                                   y: startOrigin.y + cursor.y - startCursor.y))
        }
    }

    private func isInDraggableTitleBar(_ point: NSPoint) -> Bool {
        let buttonsEnd = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
            .compactMap { standardWindowButton($0) }
            .map { $0.convert($0.bounds, to: nil).maxX }
            .max() ?? 0
        return point.y >= contentLayoutRect.maxY && point.x > buttonsEnd
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        // A drag must keep the window under the cursor, even across displays.
        guard NSEvent.pressedMouseButtons == 0,
              let screen = screen ?? self.screen ?? NSScreen.main else {
            return frameRect
        }
        return Self.reachableFrame(frameRect, in: screen.visibleFrame)
    }
}

// MARK: - Wireless Section

struct WirelessSection: View {
    @ObservedObject private var codePairing = PairingCodeRegistry.shared
    @ObservedObject var settings: DisplaySettings
    let pairedDeviceStore: PairedDeviceStore
    /// The display chosen under Configure at the top of the window.
    let displayIndex: Int
    @State private var qrImage: NSImage?
    @State private var pairedDevices: [PairedDevice] = []
    @State private var usbAddresses: [LANAddressResolver.InterfaceAddress] = []
    @State private var showResetConfirm = false
    /// Used to force the relative-time labels to recompute every tick even when
    /// the underlying lastConnected timestamp hasn't changed (e.g. while a
    /// device is disconnected and we still want "5 minutes ago" to count up).
    @State private var nowTick: Date = Date()

    private var activeDisplayIndex: Int { displayIndex }

    var body: some View {
        VStack(spacing: 12) {
            if !settings.isRunning {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                    Text("Click Start at the top to begin listening, then scan the QR.")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(8)
                .background(Color.orange.opacity(0.12))
                .cornerRadius(6)
            }
            FrostedGroupBox(
                title: "Pair Devices",
                icon: "qrcode",
                content: {
                VStack(alignment: .leading, spacing: 8) {
                    VStack(spacing: 8) {
                        if settings.displayCount > 1 {
                            Text("Display \(activeDisplayIndex + 1) · Wireless")
                                .font(.system(size: 11, weight: .medium))
                        }
                        if let qr = qrImage {
                            Image(nsImage: qr)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 180, height: 180)
                                .padding(8)
                                .background(Color.white)
                                .cornerRadius(8)
                        } else {
                            Text("Generating QR…").foregroundColor(.secondary)
                        }
                        Text("Scan this QR from Side Screen on Android or iOS")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                        if let port = DisplaySettings.port(base: settings.port, displayIndex: activeDisplayIndex) {
                            let state = codePairing.displays[port]
                            Divider()
                            Text("Or pair with a 6-digit code").font(.system(size: 12, weight: .semibold))
                            if let code = state?.code, let expiry = state?.expiresAt, expiry > nowTick {
                                Text(code).font(.system(size: 30, weight: .semibold, design: .monospaced))
                                    .textSelection(.enabled)
                                Text("Expires in \(max(0, Int(expiry.timeIntervalSince(nowTick))))s · \(state?.remaining ?? 0) attempts left")
                                    .font(.system(size: 10)).foregroundColor(.secondary)
                            }
                            Text(state?.message ?? "Start Wireless streaming to enable code pairing.")
                                .font(.system(size: 11)).foregroundColor(.secondary).multilineTextAlignment(.center)
                            Button("Generate New Code") { codePairing.generate(port: port); nowTick = Date() }
                                .buttonStyle(.bordered)
                                .disabled(state?.available != true)
                        }
                        Text(LANAddressResolver.primaryIPv4().flatMap { host in
                            DisplaySettings.port(base: settings.port, displayIndex: activeDisplayIndex)
                                .map { "Listening: \(host):\($0)" }
                        } ?? "WiFi disconnected — no LAN address")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.secondary)
                        Divider()
                        if usbAddresses.isEmpty {
                            Text("USB IPv4: not available (connect and unlock an iPad)")
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                        } else {
                            ForEach(usbAddresses, id: \.name) { address in
                                HStack(spacing: 6) {
                                    Text("USB IPv4: \(address.ip) (\(address.name))")
                                        .font(.system(size: 10, design: .monospaced))
                                        .textSelection(.enabled)
                                    Button {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(address.ip, forType: .string)
                                    } label: {
                                        Image(systemName: "doc.on.doc")
                                    }
                                    .buttonStyle(.borderless)
                                    .help("Copy USB IPv4 address")
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    Divider()
                    Text("Paired (\(pairedDevices.count))")
                        .font(.system(size: 12, weight: .semibold))
                    if pairedDevices.isEmpty {
                        Text("No devices paired yet.")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        VStack(spacing: 6) {
                            ForEach(pairedDevices, id: \.name) { device in
                                let isLive = settings.currentWirelessDevice == device.name ||
                                    settings.additionalWirelessDevices.contains(device.name)
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(device.name).font(.system(size: 12, weight: .medium))
                                        HStack(spacing: 4) {
                                            Circle()
                                                .fill(isLive ? Color.green : Color.secondary)
                                                .frame(width: 6, height: 6)
                                            Text(isLive ? "Connected" : relativeTimeString(from: device.lastConnected, to: nowTick))
                                                .font(.system(size: 10))
                                                .foregroundColor(isLive ? .green : .secondary)
                                        }
                                    }
                                    Spacer()
                                    Button("Forget") {
                                        pairedDeviceStore.forget(name: device.name)
                                        refreshPaired()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                                .padding(6)
                                .background(Color(nsColor: .controlBackgroundColor))
                                .cornerRadius(6)
                            }
                        }
                    }
                    Button("Reset Token (forget all)") {
                        showResetConfirm = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .foregroundColor(.red)
                    .padding(.top, 6)
                }
            },
            trailing: {
                Button(action: {
                    nowTick = Date()
                    refreshPaired()
                }) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.borderless)
                .help("Refresh list and timestamps")
            })
        }
        .onAppear {
            refreshQR()
            refreshPaired()
            usbAddresses = LANAddressResolver.usbLinkLocalIPv4()
            nowTick = Date()
        }
        // One-parameter onChange(of:perform:) works on macOS 13+. The
        // two-parameter form requires macOS 14 and would block Ventura.
        // Deprecation is a compile-time warning only on Xcode 15+ SDKs.
        .onChange(of: settings.port) { _ in refreshQR() }
        .onChange(of: settings.displayCount) { _ in refreshQR() }
        .onChange(of: displayIndex) { _ in refreshQR() }
        .onReceive(Timer.publish(every: 5, on: .main, in: .common).autoconnect()) { now in
            nowTick = now
            refreshPaired()
            usbAddresses = LANAddressResolver.usbLinkLocalIPv4()
        }
        .alert("Reset Token?", isPresented: $showResetConfirm) {
            Button("Cancel", role: .cancel) { }
            Button("Reset", role: .destructive) {
                _ = WirelessAuth.reset()
                pairedDeviceStore.clear()
                refreshQR()
                refreshPaired()
            }
        } message: {
            Text("This will disconnect all paired devices. They will need to scan the new QR to connect again.")
        }
    }

    private func refreshQR() {
        guard let port = DisplaySettings.port(base: settings.port, displayIndex: activeDisplayIndex) else {
            qrImage = nil
            return
        }
        let token = WirelessAuth.loadOrCreate()
        let host = LANAddressResolver.primaryIPv4() ?? "0.0.0.0"
        let name = "\(Host.current().localizedName ?? "Mac") · Display \(activeDisplayIndex + 1)"
        let url = PairingURL.build(host: host, port: port, token: token, name: name)
        qrImage = QRRenderer.render(url: url, size: 180)
    }

    private func refreshPaired() {
        pairedDevices = pairedDeviceStore.all()
    }

    private func relativeTimeString(from past: Date, to now: Date) -> String {
        let elapsed = max(0, now.timeIntervalSince(past))
        if elapsed < 30 { return "just now" }
        if elapsed < 60 { return "\(Int(elapsed)) seconds ago" }
        if elapsed < 3600 {
            let m = Int(elapsed / 60)
            return "\(m) minute\(m == 1 ? "" : "s") ago"
        }
        if elapsed < 86400 {
            let h = Int(elapsed / 3600)
            return "\(h) hour\(h == 1 ? "" : "s") ago"
        }
        let d = Int(elapsed / 86400)
        return "\(d) day\(d == 1 ? "" : "s") ago"
    }
}
