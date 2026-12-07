import SwiftUI
struct SequencerView: View {
    @Bindable var sequencer: SequencerEngine
    var showsLayoutForSnapshot: Bool = false
    private let theme = ThemeStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    
    init(sequencer: SequencerEngine, showsLayoutForSnapshot: Bool = false) {
        self.sequencer = sequencer
        self.showsLayoutForSnapshot = showsLayoutForSnapshot
    }
    
    var body: some View {
        VStack(spacing: 0) {
            // Clock and step count. Live beat dots run on CALayer so playback never triggers SwiftUI layout.
            SequencerTopBar(sequencer: sequencer, showsLayoutForSnapshot: showsLayoutForSnapshot)
            
            Divider()
                .overlay(AppTheme.accent.opacity(0.12))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
            
            // ── Step Number Header ──
            // Reads groove settings and step count only, aligned directly with trackArea below.
            SequencerStepHeader(sequencer: sequencer)
                .frame(height: 16)
            
            Divider()
                .overlay(AppTheme.accent.opacity(0.08))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
            
            // Rows shrink to the space under the header. The playhead stays inside the scroll.
            trackArea
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 8)
        .elevatedGlassPanel()
    }

    /// Eight rows at 26…44 pt. Shorter than that, the same grid scrolls and the playhead scrolls with it.
    /// Direct height check inside GeometryReader replaces ViewThatFits, halving measured controls.
    private var trackArea: some View {
        GeometryReader { proxy in
            let count = CGFloat(max(sequencer.tracks.count, 1))
            let gaps = CGFloat(max(sequencer.tracks.count - 1, 0)) * AppLayout.sequencerTrackSpacing
            let laneH: CGFloat = sequencer.tracks.isEmpty ? 0 : 30
            let minTotal = count * AppLayout.sequencerRowMin + gaps + laneH
            if proxy.size.height >= minTotal || showsLayoutForSnapshot {
                let available = max(0, proxy.size.height - gaps - laneH)
                let fitted = min(AppLayout.sequencerRowMax, max(AppLayout.sequencerRowMin, floor(available / count)))
                trackGrid(rowHeight: fitted)
                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
            } else {
                ScrollView(.vertical) {
                    trackGrid(rowHeight: AppLayout.sequencerRowMin)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
            }
        }
    }

    private var selectedTrack: Int {
        let picked = SoundEditorRouter.shared.trackIndex ?? 0
        return sequencer.tracks.indices.contains(picked) ? picked : 0
    }

    private func trackGrid(rowHeight: CGFloat) -> some View {
        SequencerTracksView(sequencer: sequencer, rowHeight: rowHeight)
            .overlay {
                if !showsLayoutForSnapshot {
                    LivePlayheadLayerView(
                        sequencer: sequencer,
                        trackCount: sequencer.tracks.count,
                        stepCount: sequencer.stepCount.rawValue,
                        rowHeight: rowHeight,
                        selectedTrack: selectedTrack,
                        themeStyle: theme.style,
                        reduceMotion: reduceMotion
                    )
                    .allowsHitTesting(false)
                }
            }
    }
}

// MARK: - Top bar (playhead clock). Kept out of the step grid.
struct SequencerTopBar: View {
    @Bindable var sequencer: SequencerEngine
    var showsLayoutForSnapshot: Bool = false

    var body: some View {
        if showsLayoutForSnapshot {
            BeatClockView(
                currentStep: sequencer.currentStep,
                isPlaying: sequencer.isPlaying,
                stepCount: sequencer.stepCount,
                showsLayoutForSnapshot: true,
                onSelectStepCount: { sc in
                    withAnimation(.spring(response: 0.2)) {
                        sequencer.stepCount = sc
                    }
                }
            )
        } else {
            BeatClockView(
                stepCount: sequencer.stepCount,
                sequencer: sequencer,
                showsLayoutForSnapshot: false,
                onSelectStepCount: { sc in
                    withAnimation(.spring(response: 0.2)) {
                        sequencer.stepCount = sc
                    }
                }
            )
        }
    }
}

// MARK: - Track rows. This view does not read currentStep.
struct SequencerTracksView: View {
    @Bindable var sequencer: SequencerEngine
    var rowHeight: CGFloat

    var body: some View {
        VStack(spacing: AppLayout.sequencerTrackSpacing) {
            ForEach(Array(sequencer.tracks.enumerated()), id: \.element.id) { index, _ in
                SequencerRowView(
                    track: $sequencer.tracks[index],
                    trackIndex: index,
                    stepCount: sequencer.stepCount.rawValue,
                    rowHeight: rowHeight,
                    sequencer: sequencer,
                    showsLane: index == selectedTrack
                )
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// The sound-editor track, or the first row when nothing is open yet.
    private var selectedTrack: Int {
        let picked = SoundEditorRouter.shared.trackIndex ?? 0
        return sequencer.tracks.indices.contains(picked) ? picked : 0
    }
}

/// Reads the playhead so the grid that publishes the anchors does not.
struct PlayheadOverlay: View {
    var sequencer: SequencerEngine
    var anchors: [Int: [Int: Anchor<CGRect>]]

    var body: some View {
        let step = sequencer.currentStep
        let playing = sequencer.isPlaying
        PlayheadCursor(
            anchors: anchors,
            step: step,
            isPlaying: playing,
            flashedRows: playing ? StepFlash.flashedRows(tracks: sequencer.tracks, step: step) : []
        )
    }
}

/// One column over the current step. Buttons publish their frames and do not read the playhead.
struct PlayheadCursor: View {
    var anchors: [Int: [Int: Anchor<CGRect>]]
    var step: Int
    var isPlaying: Bool
    var flashedRows: [Int] = []

    var body: some View {
        GeometryReader { proxy in
            if isPlaying, let column = anchors[step], !column.isEmpty {
                let rects = column.values.map { proxy[$0] }
                let minX = rects.map(\.minX).min() ?? 0
                let maxX = rects.map(\.maxX).max() ?? 0
                let minY = rects.map(\.minY).min() ?? 0
                let maxY = rects.map(\.maxY).max() ?? 0
                ZStack {
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(AppTheme.hairline.opacity(0.9), lineWidth: 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(AppTheme.hairline.opacity(0.14)))
                        .frame(width: max(0, maxX - minX), height: max(0, maxY - minY))
                        .position(x: (minX + maxX) / 2, y: (minY + maxY) / 2)
                    ForEach(flashedRows, id: \.self) { row in
                        if let a = column[row] {
                            StepFlashCell(rect: proxy[a], color: Self.color(row), step: step)
                        }
                    }
                }
                .allowsHitTesting(false)
            }
        }
        .allowsHitTesting(false)
    }

    static func color(_ row: Int) -> Color {
        row < AppTheme.padColors.count ? AppTheme.padColors[row] : AppTheme.accent
    }
}

/// CUT_10 IN-3: short flash over one active step; restarts on every step change.
struct StepFlashCell: View {
    var rect: CGRect
    var color: Color
    var step: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lit = false

    static let duration: Double = 0.15

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: AppTheme.cornerRadiusSmall + 2, style: .continuous)
        Group {
            if ThemeStore.isLight {
                shape.fill(Color.white.opacity(0.6))
                    .shadow(color: .white.opacity(0.9), radius: 6)
                    .shadow(color: color.opacity(0.5), radius: 4)
            } else {
                shape.fill(color.opacity(0.35))
                    .shadow(color: color.opacity(0.8), radius: 6)
            }
        }
        .opacity(reduceMotion ? 0.7 : (lit ? 1 : 0))
        .frame(width: rect.width, height: rect.height)
        .position(x: rect.midX, y: rect.midY)
        .allowsHitTesting(false)
        .onAppear(perform: fire)
        .onChange(of: step) { fire() }
    }

    private func fire() {
        guard !reduceMotion else { return }
        lit = true
        Task { @MainActor in
            withAnimation(.easeOut(duration: Self.duration)) { lit = false }
        }
    }
}

/// [column: [row: anchor]] — row = trackIndex.
struct StepColumnKey: PreferenceKey {
    static var defaultValue: [Int: [Int: Anchor<CGRect>]] = [:]

    static func reduce(
        value: inout [Int: [Int: Anchor<CGRect>]],
        nextValue: () -> [Int: [Int: Anchor<CGRect>]]
    ) {
        for (column, rows) in nextValue() {
            value[column, default: [:]].merge(rows) { _, new in new }
        }
    }
}

// MARK: - Sequencer Row
struct SequencerRowView: View {
    @Binding var track: SequencerTrack
    let trackIndex: Int
    let stepCount: Int
    var rowHeight: CGFloat = AppLayout.sequencerRowMax
    var sequencer: SequencerEngine
    var showsLane = false
    @Environment(\.undoManager) private var undoManager
    
    var body: some View {
        VStack(spacing: 2) {
        HStack(spacing: 4) {
            // ── Track Name ──
            HStack(spacing: 5) {
                Circle()
                    .fill(padColor)
                    .frame(width: 7, height: 7)
                    .shadow(color: padColor.opacity(0.6), radius: 2)
                
                Button {
                    SoundEditorRouter.shared.trackIndex = trackIndex
                } label: {
                    Text(track.soundPreset.name)
                        .font(.system(.caption2, design: .monospaced).weight(.semibold))
                        .foregroundColor(trackNameColor)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .help("\(track.soundPreset.name) — edit sound")
                .accessibilityIdentifier("sequencer.editSound.\(trackIndex)")
            }
            .frame(width: AppLayout.sequencerTrackWidth, alignment: .leading)
            .contextMenu { velocityMenu }
            
            // ── Steps (grouped by beats) ──
            let beatCount = stepCount / 4
            
            ForEach(0..<beatCount, id: \.self) { beat in
                HStack(spacing: 3) {
                    ForEach(0..<4, id: \.self) { sub in
                        let stepIndex = beat * 4 + sub
                        if stepIndex < track.steps.count {
                            StepButtonView(
                                step: $track.steps[stepIndex],
                                column: stepIndex,
                                trackIndex: trackIndex,
                                trackColor: padColor,
                                buttonHeight: rowHeight,
                                articulations: track.soundPreset.articulations ?? []
                            )
                            .opacity(track.isMuted ? 0.35 : 1.0)
                        }
                    }
                }
                .padding(.horizontal, 2)
                .background(
                    RoundedRectangle(cornerRadius: 3)
                        .fill(AppTheme.hairline.opacity(0.02))
                )
            }
            
            // ── Mute / Solo ──
            HStack(spacing: 4) {
                Button(action: {
                    withAnimation(.spring(response: 0.2)) { track.isMuted.toggle() }
                }) {
                    Text("M")
                        .font(.system(.caption, design: .monospaced).weight(.bold))
                        .foregroundColor(track.isMuted ? .white : AppTheme.textTertiary)
                        .frame(width: 26, height: 26)
                        .background(RoundedRectangle(cornerRadius: 5).fill(track.isMuted ? AppTheme.accentMute : Color.clear))
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(track.isMuted ? Color.clear : Color.gray.opacity(0.3), lineWidth: 1))
                        .shadow(color: track.isMuted ? AppTheme.accentMute.opacity(0.5) : .clear, radius: 5)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Mute \(track.soundPreset.name)")
                .accessibilityValue(track.isMuted ? "on" : "off")
                .accessibilityAddTraits(track.isMuted ? .isSelected : [])
                
                Button(action: {
                    withAnimation(.spring(response: 0.2)) { track.isSolo.toggle() }
                }) {
                    Text("S")
                        .font(.system(.caption, design: .monospaced).weight(.bold))
                        .foregroundColor(track.isSolo ? AppTheme.onWarning : AppTheme.textTertiary)
                        .frame(width: 26, height: 26)
                        .background(RoundedRectangle(cornerRadius: 5).fill(track.isSolo ? AppTheme.accentWarning : Color.clear))
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(track.isSolo ? Color.clear : Color.gray.opacity(0.3), lineWidth: 1))
                        .shadow(color: track.isSolo ? AppTheme.accentWarning.opacity(0.5) : .clear, radius: 5)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Solo \(track.soundPreset.name)")
                .accessibilityValue(track.isSolo ? "on" : "off")
                .accessibilityAddTraits(track.isSolo ? .isSelected : [])
            }
            .frame(width: AppLayout.sequencerMuteWidth)
            
            // ── Volume Slider ──
            HStack(spacing: 4) {
                Image(systemName: "speaker.fill")
                    .font(.system(size: 9))
                    .foregroundColor(padColor.opacity(0.75))
                Slider(value: $track.volume, in: 0...1)
                    .tint(padColor.opacity(0.85))
                    .accessibilityLabel("Volume \(track.soundPreset.name)")
                    .onChange(of: track.volume) { _, newVal in
                        AudioEngineManager.shared.setTrackVolume(newVal, trackIndex: trackIndex)
                    }
            }
            .frame(width: AppLayout.sequencerVolumeWidth)
            .opacity(track.isMuted ? 0.3 : 1.0)
            
            // ── Pan Slider ──
            HStack(spacing: 4) {
                Text("L")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(AppTheme.textTertiary)
                Slider(value: $track.pan, in: -1...1)
                    .tint(padColor.opacity(0.65))
                    .accessibilityLabel("Pan \(track.soundPreset.name)")
                    .onChange(of: track.pan) { _, newVal in
                        AudioEngineManager.shared.setTrackPan(newVal, trackIndex: trackIndex)
                    }
                Text("R")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(AppTheme.textTertiary)
            }
            .frame(width: AppLayout.sequencerPanWidth)
            .opacity(track.isMuted ? 0.3 : 1.0)
        }
        .frame(height: rowHeight)
        .fixedSize(horizontal: false, vertical: true)

        if showsLane {
            VelocityLaneStrip(
                track: $track,
                trackIndex: trackIndex,
                stepCount: stepCount,
                trackColor: padColor,
                sequencer: sequencer
            )
        }
        }
    }

    private var trackNameColor: Color {
        if track.isMuted { return AppTheme.textTertiary }
        if showsLane { return AppTheme.padAccentText(for: trackIndex) }
        return AppTheme.textPrimary
    }

    @ViewBuilder
    private var velocityMenu: some View {
        Button("Ramp up") { editLane("Ramp up") { VelocityLane.ramp($0, count: $1, up: true) } }
        Button("Ramp down") { editLane("Ramp down") { VelocityLane.ramp($0, count: $1, up: false) } }
        Button("Humanize ±10 %") { sequencer.humanizeVelocityLane(track: trackIndex, undoManager: undoManager) }
        Divider()
        Button("Все ghost") { editLane("Все ghost") { VelocityLane.allGhost($0, count: $1) } }
        Button("Все accent") { editLane("Все accent") { VelocityLane.allAccent($0, count: $1) } }
        Button("Сбросить velocity к 0.8") { editLane("Сбросить velocity к 0.8") { VelocityLane.reset($0, count: $1) } }
        Button("Масштаб ×0.8") { editLane("Масштаб ×0.8") { VelocityLane.scale($0, count: $1, factor: 0.8) } }
        Button("Масштаб ×1.2") { editLane("Масштаб ×1.2") { VelocityLane.scale($0, count: $1, factor: 1.2) } }
    }

    private func editLane(_ name: String, _ edit: @escaping ([SequencerStep], Int) -> [SequencerStep]) {
        sequencer.applyVelocityLane(track: trackIndex, name: name, undoManager: undoManager) { steps, count in
            steps = edit(steps, count)
        }
    }
    
    private var padColor: Color {
        guard trackIndex < AppTheme.padColors.count else { return AppTheme.accent }
        return AppTheme.padColors[trackIndex]
    }
}

/// CUT_11: step numbers plus groove offset ticks. Reads only stepCount, grooveSettings and activeGroove.
struct SequencerStepHeader: View {
    let sequencer: SequencerEngine

    var body: some View {
        let activeSteps = sequencer.stepCount.rawValue
        let beatCount = activeSteps / 4
        let offsets = GrooveTicks.offsets(template: sequencer.activeGroove,
                                          settings: sequencer.grooveSettings,
                                          stepCount: activeSteps)
        return HStack(spacing: 4) {
            Color.clear.frame(width: AppLayout.sequencerTrackWidth)

            ForEach(0..<beatCount, id: \.self) { beat in
                HStack(spacing: 3) {
                    ForEach(0..<4, id: \.self) { sub in
                        let stepNum = beat * 4 + sub
                        Text("\(stepNum + 1)")
                            .font(.system(.caption, design: .monospaced).weight(.medium))
                            .foregroundColor(sub == 0 ? AppTheme.textSecondary : AppTheme.textTertiary)
                            .frame(maxWidth: .infinity)
                            .overlay(alignment: .bottom) { tick(stepNum < offsets.count ? offsets[stepNum] : 0) }
                    }
                }
                .padding(.horizontal, 2)
                .overlay(
                    Rectangle()
                        .fill(AppTheme.accent.opacity(0.12))
                        .frame(width: 1)
                        .padding(.vertical, 2),
                    alignment: .leading
                )
            }

            Color.clear.frame(width: AppLayout.sequencerMuteWidth)
            Color.clear.frame(width: AppLayout.sequencerVolumeWidth)
            Color.clear.frame(width: AppLayout.sequencerPanWidth)
        }
    }

    /// Thin 1×4 pt tick under the digit, shifted by offset × cell width. Hidden when |offset| < 0.01.
    @ViewBuilder private func tick(_ offset: Double) -> some View {
        if abs(offset) >= GrooveTicks.minVisible {
            Canvas { context, size in
                let x = size.width / 2 + CGFloat(offset) * size.width
                context.fill(Path(CGRect(x: x - 0.5, y: 0, width: 1, height: 4)), with: .color(AppTheme.accent))
            }
            .frame(height: 4)
            .allowsHitTesting(false)
        }
    }
}
