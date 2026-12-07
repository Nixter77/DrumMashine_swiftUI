import AppKit
import QuartzCore
import SwiftUI

/// GPU-composited CALayer playhead cursor + step flash overlay.
/// Subscribes directly to `SequencerEngine` playhead callbacks so step transitions and 60/120 Hz
/// flash fades execute entirely in Core Animation with zero SwiftUI/NSHostingView layout passes.
struct LivePlayheadLayerView: NSViewRepresentable {
    let sequencer: SequencerEngine
    let trackCount: Int
    let stepCount: Int
    let rowHeight: CGFloat
    let selectedTrack: Int
    let themeStyle: AppThemeStyle
    let reduceMotion: Bool

    func makeNSView(context: Context) -> PlayheadOverlayNSView {
        let view = PlayheadOverlayNSView()
        view.configure(
            sequencer: sequencer,
            trackCount: trackCount,
            stepCount: stepCount,
            rowHeight: rowHeight,
            selectedTrack: selectedTrack,
            themeStyle: themeStyle,
            reduceMotion: reduceMotion
        )
        return view
    }

    func updateNSView(_ nsView: PlayheadOverlayNSView, context: Context) {
        nsView.configure(
            sequencer: sequencer,
            trackCount: trackCount,
            stepCount: stepCount,
            rowHeight: rowHeight,
            selectedTrack: selectedTrack,
            themeStyle: themeStyle,
            reduceMotion: reduceMotion
        )
    }
}

final class PlayheadOverlayNSView: NSView {
    private weak var sequencer: SequencerEngine?
    private var observerID: UUID?

    private var trackCount: Int = 8
    private var stepCount: Int = 16
    private var rowHeight: CGFloat = AppLayout.sequencerRowMax
    private var selectedTrack: Int = 0
    private var themeStyle: AppThemeStyle = .dark
    private var reduceMotion: Bool = false

    private var activeStep: Int = 0
    private var activePlaying: Bool = false

    private let cursorLayer = CALayer()
    private var flashLayers: [CALayer] = []

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupLayers()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupLayers()
    }

    private func setupLayers() {
        wantsLayer = true
        guard let root = layer else { return }
        root.masksToBounds = false

        cursorLayer.cornerRadius = 4
        cursorLayer.borderWidth = 2
        cursorLayer.isHidden = true
        root.addSublayer(cursorLayer)

        flashLayers.reserveCapacity(8)
        for _ in 0..<8 {
            let cell = CALayer()
            cell.cornerRadius = AppTheme.cornerRadiusSmall + 2
            cell.cornerCurve = .continuous
            cell.opacity = 0
            cell.shadowOffset = .zero
            cell.isHidden = true
            root.addSublayer(cell)
            flashLayers.append(cell)
        }
    }

    func configure(
        sequencer: SequencerEngine,
        trackCount: Int,
        stepCount: Int,
        rowHeight: CGFloat,
        selectedTrack: Int,
        themeStyle: AppThemeStyle,
        reduceMotion: Bool
    ) {
        let engineChanged = (self.sequencer !== sequencer)
        self.sequencer = sequencer
        self.trackCount = max(1, trackCount)
        self.stepCount = max(4, stepCount)
        self.rowHeight = rowHeight
        self.selectedTrack = selectedTrack
        self.themeStyle = themeStyle
        self.reduceMotion = reduceMotion

        if engineChanged {
            detachObserver()
            if window != nil {
                attachObserver()
            }
        }
        applyTheme()
        updateCursorGeometry(triggerFlash: false)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            attachObserver()
        } else {
            detachObserver()
        }
    }

    override func layout() {
        super.layout()
        updateCursorGeometry(triggerFlash: false)
    }

    deinit {
        if let id = observerID, let seq = sequencer {
            Task { @MainActor in
                seq.removePlayheadObserver(id)
            }
        }
    }

    private func attachObserver() {
        guard observerID == nil, let sequencer else { return }
        observerID = sequencer.addPlayheadObserver { [weak self] step, playing in
            self?.handlePlayhead(step: step, isPlaying: playing)
        }
    }

    private func detachObserver() {
        if let id = observerID, let sequencer {
            sequencer.removePlayheadObserver(id)
        }
        observerID = nil
    }

    private func handlePlayhead(step: Int, isPlaying: Bool) {
        let stepChanged = (step != activeStep) || (!activePlaying && isPlaying)
        activeStep = step
        activePlaying = isPlaying
        updateCursorGeometry(triggerFlash: isPlaying && stepChanged)
    }

    private func applyTheme() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let hairline = themeStyle.isLight
            ? NSColor(srgbRed: 0.17, green: 0.17, blue: 0.19, alpha: 1)
            : NSColor.white
        cursorLayer.borderColor = hairline.withAlphaComponent(0.9).cgColor
        cursorLayer.backgroundColor = hairline.withAlphaComponent(0.14).cgColor
        CATransaction.commit()
    }

    /// Computes exact step-column X and width matching `SequencerRowView`'s HStack geometry.
    static func stepColumnX(column: Int, totalWidth: CGFloat, stepCount: Int) -> (minX: CGFloat, width: CGFloat)? {
        let beatCount = max(1, stepCount / 4)
        guard column >= 0, column < beatCount * 4 else { return nil }
        let fixedWidth = AppLayout.sequencerTrackWidth
            + AppLayout.sequencerMuteWidth
            + AppLayout.sequencerVolumeWidth
            + AppLayout.sequencerPanWidth
        let outerGaps = CGFloat(3 + beatCount) * 4
        let beatsTotal = max(0, totalWidth - fixedWidth - outerGaps)
        let beatWidth = beatsTotal / CGFloat(beatCount)
        let stepWidth = max(0, (beatWidth - 4 - 9) / 4)
        let beat = column / 4
        let sub = column % 4
        let beatMinX = AppLayout.sequencerTrackWidth + 4 + CGFloat(beat) * (beatWidth + 4)
        let x = beatMinX + 2 + CGFloat(sub) * (stepWidth + 3)
        return (x, stepWidth)
    }

    private func rowMinY(_ row: Int) -> CGFloat {
        let base = CGFloat(row) * (rowHeight + AppLayout.sequencerTrackSpacing)
        return row > selectedTrack ? base + 30 : base
    }

    private func updateCursorGeometry(triggerFlash: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        guard activePlaying,
              bounds.width > 1,
              bounds.height > 1,
              let col = Self.stepColumnX(column: activeStep, totalWidth: bounds.width, stepCount: stepCount) else {
            cursorLayer.isHidden = true
            for cell in flashLayers {
                cell.removeAllAnimations()
                cell.isHidden = true
                cell.opacity = 0
            }
            CATransaction.commit()
            return
        }

        let topY = rowMinY(0)
        let bottomY = rowMinY(trackCount - 1) + rowHeight
        cursorLayer.frame = CGRect(x: col.minX, y: topY, width: col.width, height: max(0, bottomY - topY))
        cursorLayer.isHidden = false

        if triggerFlash, let sequencer {
            let flashed = Set(StepFlash.flashedRows(tracks: sequencer.tracks, step: activeStep))
            let isLight = themeStyle.isLight
            for row in 0..<min(flashLayers.count, trackCount) {
                let cell = flashLayers[row]
                cell.removeAllAnimations()
                if flashed.contains(row) {
                    let y = rowMinY(row)
                    cell.frame = CGRect(x: col.minX, y: y, width: col.width, height: rowHeight)
                    let tint = Self.padCGColor(row: row, isLight: isLight)
                    if isLight {
                        cell.backgroundColor = NSColor.white.withAlphaComponent(0.6).cgColor
                        cell.shadowColor = tint
                        cell.shadowOpacity = 0.65
                        cell.shadowRadius = 5
                    } else {
                        cell.backgroundColor = tint.copy(alpha: 0.38)
                        cell.shadowColor = tint
                        cell.shadowOpacity = 0.85
                        cell.shadowRadius = 6
                    }
                    cell.isHidden = false
                    if reduceMotion {
                        cell.opacity = 0.7
                    } else {
                        cell.opacity = 0
                        let anim = CABasicAnimation(keyPath: "opacity")
                        anim.fromValue = 1.0
                        anim.toValue = 0.0
                        anim.duration = StepFlashCell.duration
                        anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
                        anim.fillMode = .forwards
                        anim.isRemovedOnCompletion = true
                        cell.add(anim, forKey: "stepFlash")
                    }
                } else {
                    cell.isHidden = true
                    cell.opacity = 0
                }
            }
        } else if !reduceMotion {
            // Re-align any visible flash cells on resize without restarting animations.
            for row in 0..<min(flashLayers.count, trackCount) where !flashLayers[row].isHidden {
                flashLayers[row].frame = CGRect(x: col.minX, y: rowMinY(row), width: col.width, height: rowHeight)
            }
        }
        CATransaction.commit()
    }

    private static let darkPadRGB: [(CGFloat, CGFloat, CGFloat)] = [
        (1.000, 0.271, 0.227), // FF453A
        (1.000, 0.839, 0.039), // FFD60A
        (0.188, 0.820, 0.345), // 30D158
        (0.353, 0.784, 0.980), // 5AC8FA
        (0.039, 0.518, 1.000), // 0A84FF
        (0.749, 0.353, 0.949), // BF5AF2
        (1.000, 0.420, 0.208), // FF6B35
        (1.000, 0.216, 0.373), // FF375F
    ]

    private static let lightPadRGB: [(CGFloat, CGFloat, CGFloat)] = [
        (0.949, 0.212, 0.169), // F2362B
        (1.000, 0.784, 0.102), // FFC81A
        (0.204, 0.761, 0.290), // 34C24A
        (0.243, 0.659, 0.961), // 3EA8F5
        (0.122, 0.482, 0.949), // 1F7BF2
        (0.608, 0.302, 0.922), // 9B4DEB
        (0.949, 0.478, 0.102), // F27A1A
        (0.937, 0.176, 0.294), // EF2D4B
    ]

    private static func padCGColor(row: Int, isLight: Bool) -> CGColor {
        let table = isLight ? lightPadRGB : darkPadRGB
        let rgb = row < table.count ? table[row] : (1.0, 0.42, 0.21)
        return NSColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1).cgColor
    }
}

// MARK: - GPU-Composited Beat Dots (zero SwiftUI body updates on beat changes)

struct LiveBeatDotsView: NSViewRepresentable {
    let sequencer: SequencerEngine
    let totalBeats: Int
    let themeStyle: AppThemeStyle

    func makeNSView(context: Context) -> BeatDotsNSView {
        let view = BeatDotsNSView()
        view.configure(sequencer: sequencer, totalBeats: totalBeats, themeStyle: themeStyle)
        return view
    }

    func updateNSView(_ nsView: BeatDotsNSView, context: Context) {
        nsView.configure(sequencer: sequencer, totalBeats: totalBeats, themeStyle: themeStyle)
    }
}

final class BeatDotsNSView: NSView {
    private weak var sequencer: SequencerEngine?
    private var observerID: UUID?
    private var totalBeats: Int = 4
    private var themeStyle: AppThemeStyle = .dark
    private var currentBeat: Int = -1
    private var isPlaying: Bool = false

    private let dotFont = NSFont.monospacedSystemFont(ofSize: 8, weight: .bold)

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
    }

    func configure(sequencer: SequencerEngine, totalBeats: Int, themeStyle: AppThemeStyle) {
        let engineChanged = (self.sequencer !== sequencer)
        let visualChanged = (self.totalBeats != totalBeats) || (self.themeStyle != themeStyle)
        self.sequencer = sequencer
        self.totalBeats = max(1, totalBeats)
        self.themeStyle = themeStyle
        if engineChanged {
            detachObserver()
            if window != nil { attachObserver() }
        }
        if visualChanged {
            needsDisplay = true
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            attachObserver()
        } else {
            detachObserver()
        }
    }

    deinit {
        if let id = observerID, let seq = sequencer {
            Task { @MainActor in
                seq.removePlayheadObserver(id)
            }
        }
    }

    private func attachObserver() {
        guard observerID == nil, let sequencer else { return }
        observerID = sequencer.addPlayheadObserver { [weak self] step, playing in
            guard let self else { return }
            let beat = playing ? (step / 4) : -1
            guard beat != self.currentBeat || playing != self.isPlaying else { return }
            self.currentBeat = beat
            self.isPlaying = playing
            self.needsDisplay = true
        }
    }

    private func detachObserver() {
        if let id = observerID, let sequencer {
            sequencer.removePlayheadObserver(id)
        }
        observerID = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let isLight = themeStyle.isLight
        let slot: CGFloat = 22
        let gap: CGFloat = 6
        let dotDiameter: CGFloat = 15
        let inactiveFill = isLight
            ? NSColor(srgbRed: 0.17, green: 0.17, blue: 0.19, alpha: 0.10).cgColor
            : NSColor(white: 1.0, alpha: 0.08).cgColor
        let inactiveStroke = isLight
            ? NSColor(srgbRed: 0.17, green: 0.17, blue: 0.19, alpha: 0.16).cgColor
            : NSColor(white: 1.0, alpha: 0.12).cgColor
        let inactiveText = isLight
            ? NSColor(srgbRed: 0.17, green: 0.17, blue: 0.19, alpha: 0.55)
            : NSColor(white: 1.0, alpha: 0.45)

        let beatColors: [NSColor] = [
            isLight
                ? NSColor(srgbRed: 1.000, green: 0.478, blue: 0.184, alpha: 1)
                : NSColor(srgbRed: 1.000, green: 0.420, blue: 0.208, alpha: 1),
            NSColor(srgbRed: 0.039, green: 0.518, blue: 1.000, alpha: 1),
            isLight
                ? NSColor(srgbRed: 0.176, green: 0.745, blue: 0.306, alpha: 1)
                : NSColor(srgbRed: 0.188, green: 0.820, blue: 0.345, alpha: 1),
            NSColor(srgbRed: 0.749, green: 0.353, blue: 0.949, alpha: 1),
        ]

        let centerY = bounds.height / 2
        for beat in 0..<totalBeats {
            let active = isPlaying && beat == currentBeat
            let cx = CGFloat(beat) * (slot + gap) + slot / 2
            let dotRect = CGRect(
                x: cx - dotDiameter / 2,
                y: centerY - dotDiameter / 2,
                width: dotDiameter,
                height: dotDiameter
            )
            let color = beatColors[beat % beatColors.count]

            ctx.saveGState()
            if active {
                ctx.setShadow(offset: .zero, blur: 6, color: color.withAlphaComponent(0.75).cgColor)
                ctx.setFillColor(color.cgColor)
                ctx.fillEllipse(in: dotRect)
                ctx.setStrokeColor(color.withAlphaComponent(0.55).cgColor)
                ctx.setLineWidth(1)
                ctx.strokeEllipse(in: dotRect)
            } else {
                ctx.setFillColor(inactiveFill)
                ctx.fillEllipse(in: dotRect)
                ctx.setStrokeColor(inactiveStroke)
                ctx.setLineWidth(1)
                ctx.strokeEllipse(in: dotRect)
            }
            ctx.restoreGState()

            let label = "\(beat + 1)" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: dotFont,
                .foregroundColor: active ? NSColor.white : inactiveText
            ]
            let sz = label.size(withAttributes: attrs)
            label.draw(at: CGPoint(x: cx - sz.width / 2, y: centerY - sz.height / 2), withAttributes: attrs)
        }
    }
}
