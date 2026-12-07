import AppKit
import SwiftUI

/// Live AppKit/CoreGraphics meter views that subscribe directly to `MeterModel` display callbacks,
/// bypassing SwiftUI AttributeGraph invalidations and NSHostingView constraint passes at 30 Hz.
/// Each view returns `noIntrinsicMetric` so redraws never trigger AppKit layout.

struct LiveSpectrumView: NSViewRepresentable {
    let themeStyle: AppThemeStyle

    func makeNSView(context: Context) -> SpectrumNSView {
        let view = SpectrumNSView()
        view.themeStyle = themeStyle
        return view
    }

    func updateNSView(_ nsView: SpectrumNSView, context: Context) {
        if nsView.themeStyle != themeStyle {
            nsView.themeStyle = themeStyle
            nsView.needsDisplay = true
        }
    }
}

struct LiveWaveformView: NSViewRepresentable {
    let themeStyle: AppThemeStyle

    func makeNSView(context: Context) -> WaveformNSView {
        let view = WaveformNSView()
        view.themeStyle = themeStyle
        return view
    }

    func updateNSView(_ nsView: WaveformNSView, context: Context) {
        if nsView.themeStyle != themeStyle {
            nsView.themeStyle = themeStyle
            nsView.needsDisplay = true
        }
    }
}

struct LiveVUMetersView: NSViewRepresentable {
    let themeStyle: AppThemeStyle

    func makeNSView(context: Context) -> VUMetersNSView {
        let view = VUMetersNSView()
        view.themeStyle = themeStyle
        return view
    }

    func updateNSView(_ nsView: VUMetersNSView, context: Context) {
        if nsView.themeStyle != themeStyle {
            nsView.themeStyle = themeStyle
            nsView.needsDisplay = true
        }
    }
}

struct LiveOutputMetersView: NSViewRepresentable {
    let themeStyle: AppThemeStyle

    func makeNSView(context: Context) -> OutputMetersNSView {
        let view = OutputMetersNSView()
        view.themeStyle = themeStyle
        return view
    }

    func updateNSView(_ nsView: OutputMetersNSView, context: Context) {
        if nsView.themeStyle != themeStyle {
            nsView.themeStyle = themeStyle
            nsView.needsDisplay = true
        }
    }
}

// MARK: - Base Observer NSView

class MeterObserverNSView: NSView {
    var themeStyle: AppThemeStyle = .dark
    var latestDisplay: MeterDisplay = .silent
    private var observerID: UUID?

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

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            if observerID == nil {
                observerID = MeterModel.shared.addDisplayObserver { [weak self] display in
                    self?.receive(display)
                }
            }
        } else {
            detachObserver()
        }
    }

    deinit {
        if let id = observerID {
            Task { @MainActor in
                MeterModel.shared.removeDisplayObserver(id)
            }
        }
    }

    private func detachObserver() {
        if let id = observerID {
            MeterModel.shared.removeDisplayObserver(id)
            observerID = nil
        }
    }

    func receive(_ display: MeterDisplay) {
        latestDisplay = display
        needsDisplay = true
    }
}

// MARK: - Spectrum NSView

final class SpectrumNSView: MeterObserverNSView {
    private var lastBands: [Float] = []

    override func receive(_ display: MeterDisplay) {
        guard display.bands != lastBands else { return }
        lastBands = display.bands
        latestDisplay = display
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let size = bounds.size
        guard size.width > 1, size.height > 1 else { return }

        let isLight = themeStyle.isLight
        // Subtle horizontal grid lines
        let gridColor = isLight
            ? NSColor(srgbRed: 0.17, green: 0.17, blue: 0.19, alpha: 0.08).cgColor
            : NSColor(white: 1.0, alpha: 0.05).cgColor
        ctx.setStrokeColor(gridColor)
        ctx.setLineWidth(0.5)
        for level in [0.25, 0.5, 0.75] as [CGFloat] {
            let y = size.height * (1 - level)
            ctx.move(to: CGPoint(x: 0, y: y))
            ctx.addLine(to: CGPoint(x: size.width, y: y))
        }
        ctx.strokePath()

        let bands = latestDisplay.bands
        let count = bands.count
        guard count > 0 else { return }
        let slot = size.width / CGFloat(count)
        let barWidth = slot * 0.7
        let saturation: CGFloat = isLight ? 0.85 : 0.90
        let brightness: CGFloat = isLight ? 0.72 : 0.95

        for index in 0..<count {
            let value = CGFloat(min(1, max(0, bands[index])))
            let barHeight = max(2, value * size.height)
            let x = slot * CGFloat(index) + (slot - barWidth) / 2
            let rect = CGRect(x: x, y: size.height - barHeight, width: barWidth, height: barHeight)
            let hue = CGFloat(index) / CGFloat(count) * 0.5 + 0.55
            let wrappedHue = hue > 1 ? hue - 1 : hue
            let color = NSColor(hue: wrappedHue, saturation: saturation, brightness: brightness, alpha: 1).cgColor
            ctx.setFillColor(color)
            let path = CGPath(roundedRect: rect, cornerWidth: 2, cornerHeight: 2, transform: nil)
            ctx.addPath(path)
            ctx.fillPath()
        }
    }
}

// MARK: - Waveform NSView

final class WaveformNSView: MeterObserverNSView {
    private var lastWaveform: [Float] = []

    override func receive(_ display: MeterDisplay) {
        guard display.waveform != lastWaveform else { return }
        lastWaveform = display.waveform
        latestDisplay = display
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let size = bounds.size
        guard size.width > 1, size.height > 1 else { return }

        let isLight = themeStyle.isLight
        let axisColor = isLight
            ? NSColor(srgbRed: 0.17, green: 0.17, blue: 0.19, alpha: 0.12).cgColor
            : NSColor(white: 1.0, alpha: 0.10).cgColor
        ctx.setStrokeColor(axisColor)
        ctx.setLineWidth(1)
        let mid = size.height / 2
        ctx.move(to: CGPoint(x: 0, y: mid))
        ctx.addLine(to: CGPoint(x: size.width, y: mid))
        ctx.strokePath()

        let samples = latestDisplay.waveform
        guard samples.count > 1 else { return }
        let accentColor = isLight
            ? NSColor(srgbRed: 1.0, green: 0.478, blue: 0.184, alpha: 1).cgColor
            : NSColor(srgbRed: 1.0, green: 0.420, blue: 0.208, alpha: 1).cgColor
        ctx.setStrokeColor(accentColor)
        ctx.setLineWidth(1.5)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        let amplitude = size.height * 0.4
        let span = CGFloat(samples.count - 1)
        for (index, sample) in samples.enumerated() {
            let x = size.width * CGFloat(index) / span
            let y = mid - CGFloat(sample) * amplitude
            if index == 0 {
                ctx.move(to: CGPoint(x: x, y: y))
            } else {
                ctx.addLine(to: CGPoint(x: x, y: y))
            }
        }
        ctx.strokePath()
    }
}

// MARK: - VU Meters NSView

final class VUMetersNSView: MeterObserverNSView {
    private var lastL: Float = -1
    private var lastR: Float = -1
    private let labelFont = NSFont.monospacedSystemFont(ofSize: 9, weight: .regular)

    override func receive(_ display: MeterDisplay) {
        guard display.levelL != lastL || display.levelR != lastR else { return }
        lastL = display.levelL
        lastR = display.levelR
        latestDisplay = display
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let size = bounds.size
        guard size.width > 1, size.height > 1 else { return }

        let isLight = themeStyle.isLight
        let labelColor = isLight
            ? NSColor(srgbRed: 0.17, green: 0.17, blue: 0.19, alpha: 0.55)
            : NSColor(white: 1.0, alpha: 0.45)
        let trackColor = isLight
            ? NSColor(srgbRed: 0.17, green: 0.17, blue: 0.19, alpha: 0.08).cgColor
            : NSColor(white: 1.0, alpha: 0.05).cgColor
        let attrs: [NSAttributedString.Key: Any] = [.font: labelFont, .foregroundColor: labelColor]

        let gap: CGFloat = 8
        let labelW: CGFloat = 14
        let meterW = max(1, (size.width - labelW * 2 - gap * 3) / 2)

        drawLabel("L", in: CGRect(x: 0, y: 0, width: labelW, height: size.height), attrs: attrs)
        drawBar(
            level: latestDisplay.levelL,
            rect: CGRect(x: labelW + gap, y: 0, width: meterW, height: size.height),
            trackColor: trackColor,
            isLight: isLight,
            ctx: ctx
        )
        let rightLabelX = labelW + gap + meterW + gap
        drawLabel("R", in: CGRect(x: rightLabelX, y: 0, width: labelW, height: size.height), attrs: attrs)
        drawBar(
            level: latestDisplay.levelR,
            rect: CGRect(x: rightLabelX + labelW + gap, y: 0, width: meterW, height: size.height),
            trackColor: trackColor,
            isLight: isLight,
            ctx: ctx
        )
    }

    private func drawLabel(_ text: String, in rect: CGRect, attrs: [NSAttributedString.Key: Any]) {
        let s = text as NSString
        let sz = s.size(withAttributes: attrs)
        let pt = CGPoint(x: rect.midX - sz.width / 2, y: rect.midY - sz.height / 2)
        s.draw(at: pt, withAttributes: attrs)
    }

    private func drawBar(level: Float, rect: CGRect, trackColor: CGColor, isLight: Bool, ctx: CGContext) {
        let bgPath = CGPath(roundedRect: rect, cornerWidth: 2, cornerHeight: 2, transform: nil)
        ctx.setFillColor(trackColor)
        ctx.addPath(bgPath)
        ctx.fillPath()

        let clamped = CGFloat(min(1, max(0, level)))
        guard clamped > 0 else { return }
        let filled = CGRect(x: rect.minX, y: rect.minY, width: max(1, rect.width * clamped), height: rect.height)
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: filled, cornerWidth: 2, cornerHeight: 2, transform: nil))
        ctx.clip()

        let green = isLight
            ? NSColor(srgbRed: 0.176, green: 0.745, blue: 0.306, alpha: 1).cgColor
            : NSColor(srgbRed: 0.188, green: 0.820, blue: 0.345, alpha: 1).cgColor
        let yellow = NSColor(srgbRed: 1.0, green: 0.839, blue: 0.039, alpha: 1).cgColor
        let red = NSColor(srgbRed: 1.0, green: 0.271, blue: 0.227, alpha: 1).cgColor
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [green, yellow, red] as CFArray,
            locations: [0.0, 0.65, 1.0]
        ) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: rect.minX, y: rect.midY),
                end: CGPoint(x: rect.maxX, y: rect.midY),
                options: []
            )
        }
        ctx.restoreGState()
    }
}

// MARK: - Master Output LED Meters NSView

final class OutputMetersNSView: MeterObserverNSView {
    private var lastL: Float = -1
    private var lastR: Float = -1
    private let labelFont = NSFont.monospacedSystemFont(ofSize: 9, weight: .bold)

    override func receive(_ display: MeterDisplay) {
        guard display.rmsL != lastL || display.rmsR != lastR else { return }
        lastL = display.rmsL
        lastR = display.rmsR
        latestDisplay = display
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let size = bounds.size
        guard size.width > 1, size.height > 1 else { return }

        let isLight = themeStyle.isLight
        let labelColor = isLight
            ? NSColor(srgbRed: 0.17, green: 0.17, blue: 0.19, alpha: 0.55)
            : NSColor(white: 1.0, alpha: 0.45)
        let attrs: [NSAttributedString.Key: Any] = [.font: labelFont, .foregroundColor: labelColor]

        let row = (size.height - 3) / 2
        drawRow(label: "L", level: latestDisplay.rmsL, rect: CGRect(x: 0, y: 0, width: size.width, height: row), isLight: isLight, attrs: attrs, ctx: ctx)
        drawRow(label: "R", level: latestDisplay.rmsR, rect: CGRect(x: 0, y: row + 3, width: size.width, height: row), isLight: isLight, attrs: attrs, ctx: ctx)
    }

    private func drawRow(
        label: String,
        level: Float,
        rect: CGRect,
        isLight: Bool,
        attrs: [NSAttributedString.Key: Any],
        ctx: CGContext
    ) {
        let s = label as NSString
        let sz = s.size(withAttributes: attrs)
        s.draw(at: CGPoint(x: rect.minX + 5 - sz.width / 2, y: rect.midY - sz.height / 2), withAttributes: attrs)

        let segments = 20
        let originX = rect.minX + 14
        let width = max(1, rect.width - 14)
        let gap: CGFloat = 1.5
        let segmentWidth = (width - gap * CGFloat(segments - 1)) / CGFloat(segments)

        let unlitColor = isLight
            ? NSColor(srgbRed: 0.17, green: 0.17, blue: 0.19, alpha: 0.08).cgColor
            : NSColor(white: 1.0, alpha: 0.06).cgColor
        let green = isLight
            ? NSColor(srgbRed: 0.176, green: 0.745, blue: 0.306, alpha: 1).cgColor
            : NSColor(srgbRed: 0.188, green: 0.820, blue: 0.345, alpha: 1).cgColor
        let yellow = NSColor(srgbRed: 1.0, green: 0.78, blue: 0.04, alpha: 1).cgColor
        let red = NSColor(srgbRed: 1.0, green: 0.271, blue: 0.227, alpha: 1).cgColor

        for index in 0..<segments {
            let threshold = Float(index) / Float(segments)
            let lit = level > threshold
            let color: CGColor
            if !lit {
                color = unlitColor
            } else if index >= Int(Float(segments) * 0.85) {
                color = red
            } else if index >= Int(Float(segments) * 0.65) {
                color = yellow
            } else {
                color = green
            }
            let x = originX + CGFloat(index) * (segmentWidth + gap)
            let seg = CGRect(x: x, y: rect.minY, width: max(1, segmentWidth), height: rect.height)
            ctx.setFillColor(color)
            ctx.addPath(CGPath(roundedRect: seg, cornerWidth: 1, cornerHeight: 1, transform: nil))
            ctx.fillPath()
        }
    }
}
