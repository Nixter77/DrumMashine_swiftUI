import AppKit
import SwiftUI
// MARK: - Premium Drum Pad with Ripple Animation + Long Press for ADSR
struct DrumPadView: View {
    var pad: DrumPad
    var padIndex: Int
    var onTap: (PadHit) -> Void
    /// Position, pressure, option, and shift. The default is fixed velocity 1.
    var resolveHit: (Double, Double, Double?, Bool, Bool) -> PadHit = { _, _, _, _, _ in
        PadHit(velocity: 1, accent: false)
    }
    var pressureEnabled: Bool = false
    var onLongPress: (() -> Void)? = nil
    /// Sound menu shown from the ≡ icon and the right-click menu.
    var soundMenu: (() -> AnyView)? = nil
    /// CUT_12: "C1"…"C4" from the track preset's choke group; nil hides the badge.
    var chokeBadge: String? = nil
    /// Live track preset name shown below the pad label.
    var presetName: String? = nil
    /// Non-SwiftUI observer hook for keyboard 1–8 and MIDI visual pad flash.
    var sequencer: SequencerEngine? = nil
    
    @State private var isPressed: Bool = false
    @State private var isHovered: Bool = false
    @State private var rippleScale: CGFloat = 0
    @State private var rippleOpacity: Double = 0
    @State private var glowOpacity: Double = 0
    @State private var isLongPressing: Bool = false
    @State private var longPressProgress: Double = 0
    @State private var velocityRing: Double = 0
    @State private var padHeight: CGFloat = 1
    @State private var hitObserverID: UUID? = nil
    @State private var externalReleaseTask: Task<Void, Never>? = nil
    
    private var padColor: Color {
        guard padIndex < AppTheme.padColors.count else { return pad.color }
        return AppTheme.padColors[padIndex]
    }

    private var lightForeground: Color {
        AppTheme.padForeground(for: padIndex)
    }
    
    var body: some View {
        gesturePad
            .overlay(alignment: .bottom) { soundMenuOverlay }
            .contextMenu { soundMenu?() }
            .onChange(of: isLongPressing) { _, newVal in
                if !newVal { longPressProgress = 0 }
            }
            .onAppear(perform: attachHitObserver)
            .onDisappear(perform: detachHitObserver)
            .accessibilityLabel(presetName.map { "\(pad.name), \($0)" } ?? pad.name)
            .accessibilityAddTraits(.isButton)
    }

    private var padSurface: some View {
        ZStack {
            padBackground

            RoundedRectangle(cornerRadius: 14)
                .fill(padColor.opacity(glowOpacity))
            
            if isLongPressing {
                Circle()
                    .trim(from: 0, to: longPressProgress)
                    .stroke(padColor.opacity(0.85), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(6)
                    .transition(.opacity)
            }
            
            Circle()
                .stroke(padColor.opacity(0.65), lineWidth: 2)
                .scaleEffect(rippleScale)
                .opacity(rippleOpacity)
            
            padContent
        }
        .overlay(alignment: .topTrailing) { chokeBadgeOverlay }
        .scaleEffect(isPressed ? (ThemeStore.isLight ? 0.95 : 0.92) : 1.0)
        .animation(.spring(response: 0.14, dampingFraction: 0.55), value: isPressed)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke((ThemeStore.isLight ? Color.white : padColor).opacity(isPressed ? 0.9 : 0), lineWidth: 2)
        )
        .overlay {
            Circle()
                .stroke(padColor.opacity(velocityRing), lineWidth: 3)
                .padding(8)
                .allowsHitTesting(false)
        }
    }

    private var gesturePad: some View {
        padSurface
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { padHeight = proxy.size.height }
                        .onChange(of: proxy.size.height) { _, height in padHeight = height }
                }
            }
            .overlay {
                if pressureEnabled {
                    PressureCatcher(
                        onHit: { peak, y in
                            fire(y: y, height: Double(padHeight), pressure: peak)
                        },
                        onRelease: {
                            releaseVisual()
                        },
                        menuExclusionHeight: soundMenu != nil ? 22 : 0
                    )
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 14))
            .onHover { hovering in isHovered = hovering }
            .simultaneousGesture(tapDragGesture)
            .simultaneousGesture(longPressEditGesture)
    }

    private var tapDragGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if !isPressed && !pressureEnabled {
                    fire(y: Double(value.location.y), height: Double(padHeight), pressure: nil)
                }
            }
            .onEnded { _ in
                if !pressureEnabled {
                    releaseVisual()
                }
                isLongPressing = false
                longPressProgress = 0
            }
    }

    private var longPressEditGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.6)
            .onChanged { _ in
                withAnimation(.linear(duration: 0.6)) {
                    isLongPressing = true
                    longPressProgress = 1.0
                }
            }
            .onEnded { _ in
                isLongPressing = false
                longPressProgress = 0
                releaseVisual()
                onLongPress?()
            }
    }

    private func attachHitObserver() {
        guard hitObserverID == nil, let sequencer else { return }
        let targetIndex = padIndex
        hitObserverID = sequencer.addPadHitObserver { track, velocity in
            guard track == targetIndex else { return }
            flashExternalHit(velocity: velocity)
        }
    }

    private func detachHitObserver() {
        externalReleaseTask?.cancel()
        externalReleaseTask = nil
        if let id = hitObserverID, let sequencer {
            sequencer.removePadHitObserver(id)
            hitObserverID = nil
        }
    }

    @ViewBuilder
    private var padBackground: some View {
        if ThemeStore.isLight {
            CandyFill(color: padColor, cornerRadius: 16, pressed: isPressed)
        } else {
            let centerAlpha: Double = isPressed ? 0.5 : (isHovered ? 0.32 : 0.25)
            let edgeAlpha: Double = isPressed ? 0.2 : (isHovered ? 0.12 : 0.08)
            let strokeTopAlpha: Double = isHovered ? 0.85 : 0.6
            RoundedRectangle(cornerRadius: 14)
                .fill(
                    RadialGradient(
                        colors: [padColor.opacity(centerAlpha), padColor.opacity(edgeAlpha)],
                        center: .center,
                        startRadius: 0,
                        endRadius: 80
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(
                            LinearGradient(
                                colors: [padColor.opacity(strokeTopAlpha), padColor.opacity(0.22)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1.5
                        )
                )
        }
    }

    private var padContent: some View {
        VStack(spacing: 2) {
            Image(systemName: pad.iconName)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 22, height: 22)
                .foregroundStyle(
                    LinearGradient(
                        colors: ThemeStore.isLight
                            ? [lightForeground, lightForeground.opacity(0.82)]
                            : [padColor, padColor.opacity(0.7)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            Text(pad.name)
                .font(.system(.callout, design: .rounded).weight(.bold))
                .foregroundStyle(ThemeStore.isLight ? lightForeground : .white)
                .lineLimit(1)

            if let presetName, !presetName.isEmpty {
                Text(presetName)
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundColor(ThemeStore.isLight ? lightForeground.opacity(0.85) : AppTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 4)
            }

            if soundMenu != nil || onLongPress != nil {
                Color.clear.frame(height: 14)
            }
        }
    }

    @ViewBuilder
    private var chokeBadgeOverlay: some View {
        if let chokeBadge {
            Text(chokeBadge)
                .font(.system(.caption2, design: .monospaced).weight(.bold))
                .foregroundColor(ThemeStore.isLight ? lightForeground : padColor)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(
                    Capsule().fill(ThemeStore.isLight ? padColor.opacity(0.85) : AppTheme.surfaceElevated.opacity(0.85))
                )
                .overlay(Capsule().stroke(padColor.opacity(ThemeStore.isLight ? 0 : 0.5), lineWidth: 1))
                .padding(6)
                .allowsHitTesting(false)
                .accessibilityIdentifier("pad.chokeBadge.\(padIndex)")
        }
    }

    @ViewBuilder
    private var soundMenuOverlay: some View {
        if let soundMenu {
            Menu {
                soundMenu()
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(ThemeStore.isLight ? lightForeground.opacity(0.85) : padColor.opacity(0.85))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .padding(.bottom, 2)
            .help("Выбрать звук")
            .accessibilityIdentifier("pad.soundMenu.\(padIndex)")
        } else if onLongPress != nil {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 8))
                .foregroundColor(ThemeStore.isLight ? lightForeground.opacity(0.7) : padColor.opacity(0.5))
                .padding(.bottom, 4)
                .allowsHitTesting(false)
        }
    }
}

extension DrumPadView {
    private func fire(y: Double, height: Double, pressure: Double?) {
        let flags = NSEvent.modifierFlags
        let hit = resolveHit(
            y,
            height,
            pressure,
            flags.contains(.option),
            flags.contains(.shift)
        )
        triggerVisual(velocity: hit.velocity)
        onTap(hit)
    }

    private func triggerVisual(velocity: Float) {
        isPressed = true
        velocityRing = Double(min(1, max(0.15, velocity)))
        withAnimation(.easeOut(duration: 0.16)) { velocityRing = 0 }
        rippleScale = 0.3
        rippleOpacity = 0.95
        glowOpacity = 0.38
        withAnimation(.easeOut(duration: 0.45)) {
            rippleScale = 1.35
            rippleOpacity = 0
        }
        withAnimation(.easeOut(duration: 0.18)) {
            glowOpacity = 0.14
        }
    }

    private func releaseVisual() {
        isPressed = false
        withAnimation(.easeOut(duration: 0.25)) {
            glowOpacity = 0
        }
    }

    private func flashExternalHit(velocity: Float) {
        triggerVisual(velocity: velocity)
        externalReleaseTask?.cancel()
        externalReleaseTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 95_000_000)
            guard !Task.isCancelled else { return }
            releaseVisual()
        }
    }

    func withHitResolver(_ resolver: @escaping (Double, Double, Double?, Bool, Bool) -> PadHit) -> DrumPadView {
        var copy = self
        copy.resolveHit = resolver
        return copy
    }

    func withPressure(_ enabled: Bool) -> DrumPadView {
        var copy = self
        copy.pressureEnabled = enabled
        return copy
    }

    /// Sets `chokeBadge` after the trailing-closure init.
    func withChokeBadge(_ badge: String?) -> DrumPadView {
        var copy = self
        copy.chokeBadge = badge
        return copy
    }

    /// Sets `presetName` after the trailing-closure init.
    func withPresetName(_ name: String?) -> DrumPadView {
        var copy = self
        copy.presetName = name
        return copy
    }

    func withSequencer(_ sequencer: SequencerEngine?) -> DrumPadView {
        var copy = self
        copy.sequencer = sequencer
        return copy
    }
}

/// Collects Force Touch for 12 ms, then reports the peak. Standard mouse clicks (pressure == 0) fire immediately.
private struct PressureCatcher: NSViewRepresentable {
    var onHit: (Double?, Double) -> Void
    var onRelease: () -> Void
    var menuExclusionHeight: CGFloat = 0

    func makeNSView(context: Context) -> PressureView {
        let view = PressureView()
        view.onHit = onHit
        view.onRelease = onRelease
        view.menuExclusionHeight = menuExclusionHeight
        return view
    }

    func updateNSView(_ nsView: PressureView, context: Context) {
        nsView.onHit = onHit
        nsView.onRelease = onRelease
        nsView.menuExclusionHeight = menuExclusionHeight
    }
}

private final class PressureView: NSView {
    var onHit: ((Double?, Double) -> Void)?
    var onRelease: (() -> Void)?
    var menuExclusionHeight: CGFloat = 0
    private var samples: [(time: Double, pressure: Double)] = []
    private var generation: UInt64 = 0

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Let clicks on the bottom sound-menu button fall through.
        let local = convert(point, from: superview)
        if menuExclusionHeight > 0 && local.y <= menuExclusionHeight {
            return nil
        }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let y = Double(bounds.height - local.y)
        generation &+= 1
        let token = generation

        // Non-Force-Touch click: fire immediately with zero 12 ms delay.
        if event.pressure <= 0.001 {
            onHit?(nil, y)
            return
        }

        let start = event.timestamp
        samples = [(start, Double(event.pressure))]
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.012) { [weak self] in
            guard let self, self.generation == token else { return }
            let windowed = self.samples.filter { $0.time >= start && $0.time <= start + 0.012 }
            let peak = PadVelocity.peakPressure(samples: windowed, window: 0.012)
            self.onHit?(peak, y)
        }
    }

    override func mouseUp(with event: NSEvent) {
        onRelease?()
    }

    override func pressureChange(with event: NSEvent) {
        samples.append((event.timestamp, Double(event.pressure)))
    }
}
