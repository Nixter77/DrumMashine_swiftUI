import SwiftUI
#if os(macOS)
import AppKit
#endif
// MARK: - Premium Knob View (with value tooltip, color, double-tap reset)
struct KnobView: View {
    @Binding var value: Double
    var range: ClosedRange<Double> = 0...1
    var title: String = ""
    var color: Color = AppTheme.accent
    var size: CGFloat = 48
    var valueFormatter: ((Double) -> String)? = nil
    var defaultValue: Double? = nil
    
    @State private var lastDragY: CGFloat? = nil
    @State private var isDragging: Bool = false
    @State private var isHovered: Bool = false
    
    private var span: Double { max(1e-9, range.upperBound - range.lowerBound) }

    private var normalizedValue: Double {
        min(1, max(0, (value - range.lowerBound) / span))
    }
    
    private var angleForValue: Double {
        135.0 + normalizedValue * 270.0
    }
    
    private var displayString: String {
        if let fmt = valueFormatter { return fmt(value) }
        if range.upperBound <= 1.01 {
            return "\(Int((normalizedValue * 100).rounded()))%"
        }
        return String(format: "%.2f", value)
    }
    
    var body: some View {
        let sz = size
        let center = CGPoint(x: sz / 2, y: sz / 2)
        let radius = sz / 2
        let angle = angleForValue

        VStack(spacing: 5) {
            ZStack {
                // Outer ring glow when dragging or hovered
                if isDragging || isHovered {
                    Circle()
                        .stroke(color.opacity(isDragging ? 0.30 : 0.16), lineWidth: isDragging ? 3 : 2)
                        .frame(width: sz + 4, height: sz + 4)
                        .blur(radius: isDragging ? 3 : 1)
                }
                
                // Background circle with gradient
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [AppTheme.surfaceElevated, AppTheme.surface],
                            center: .center,
                            startRadius: 0,
                            endRadius: radius
                        )
                    )
                    .frame(width: sz, height: sz)
                    .shadow(color: .black.opacity(ThemeStore.isLight ? 0.12 : 0.4), radius: 4, y: 3)
                
                // Background arc track
                Path { path in
                    path.addArc(
                        center: center,
                        radius: radius - 5,
                        startAngle: .degrees(135),
                        endAngle: .degrees(405),
                        clockwise: false
                    )
                }
                .stroke(AppTheme.hairline.opacity(0.08), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                
                // Value arc (colored gradient)
                Path { path in
                    path.addArc(
                        center: center,
                        radius: radius - 5,
                        startAngle: .degrees(135),
                        endAngle: .degrees(angle),
                        clockwise: false
                    )
                }
                .stroke(
                    AngularGradient(
                        colors: [color.opacity(0.6), color],
                        center: .center,
                        startAngle: .degrees(135),
                        endAngle: .degrees(405)
                    ),
                    style: StrokeStyle(lineWidth: 4, lineCap: .round)
                )
                .shadow(color: color.opacity(0.35), radius: 3)
                
                // Inner circle (knob face): brushed silver in Studio Light
                Circle()
                    .fill(ThemeStore.isLight
                          ? AnyShapeStyle(AngularGradient(colors: AppTheme.knobBrushedSilver, center: .center))
                          : AnyShapeStyle(AppTheme.surfacePanel))
                    .overlay(Circle().stroke(Color.white.opacity(ThemeStore.isLight ? 0.9 : 0), lineWidth: 1))
                    .shadow(color: .black.opacity(ThemeStore.isLight ? 0.18 : 0), radius: 2, y: 1)
                    .frame(width: sz * 0.58, height: sz * 0.58)
                
                // Indicator line
                Path { path in
                    let innerR = radius * 0.28
                    let outerR = radius * 0.46
                    let rad = Angle.degrees(angle).radians
                    path.move(to: CGPoint(
                        x: center.x + cos(rad) * innerR,
                        y: center.y + sin(rad) * innerR
                    ))
                    path.addLine(to: CGPoint(
                        x: center.x + cos(rad) * outerR,
                        y: center.y + sin(rad) * outerR
                    ))
                }
                .stroke(color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .shadow(color: color.opacity(0.55), radius: 2)
            }
            .frame(width: sz, height: sz)
            .overlay(alignment: .top) {
                if isDragging {
                    Text(displayString)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)
                        .fixedSize()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.black.opacity(0.86)))
                        .offset(y: -18)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .contentShape(Circle())
            .onHover { hovering in isHovered = hovering }
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { gesture in
                        let currentY = gesture.location.y
                        if !isDragging {
                            isDragging = true
                            lastDragY = currentY
                            return
                        }
                        let prevY = lastDragY ?? currentY
                        lastDragY = currentY
                        let deltaY = Double(prevY - currentY)
                        #if os(macOS)
                        let fine = NSEvent.modifierFlags.contains(.shift)
                        #else
                        let fine = false
                        #endif
                        let sensitivity = fine ? 0.001 : 0.004
                        value = min(
                            max(value + deltaY * sensitivity * span, range.lowerBound),
                            range.upperBound
                        )
                    }
                    .onEnded { _ in
                        lastDragY = nil
                        withAnimation(.easeOut(duration: 0.15)) { isDragging = false }
                    }
            )
            .onTapGesture(count: 2) {
                let target = defaultValue.map { min(max($0, range.lowerBound), range.upperBound) }
                    ?? (range.lowerBound + span / 2.0)
                withAnimation(.spring(response: 0.25)) {
                    value = target
                }
            }
            
            if !title.isEmpty {
                Text(title)
                    .font(.system(.caption2, design: .monospaced).weight(.medium))
                    .foregroundColor(isDragging || isHovered ? color : AppTheme.textTertiary)
                    .animation(.easeInOut(duration: 0.12), value: isDragging)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title.isEmpty ? "Control" : title)
        .accessibilityValue(displayString)
        .accessibilityAdjustableAction { direction in
            let step = span * 0.05
            switch direction {
            case .increment:
                value = min(range.upperBound, value + step)
            case .decrement:
                value = max(range.lowerBound, value - step)
            @unknown default:
                break
            }
        }
    }
}

#Preview {
    HStack(spacing: 24) {
        KnobView(value: .constant(0.3), title: "MIX", color: Color(hex: "BF5AF2"))
        KnobView(value: .constant(0.7), title: "TIME", color: AppTheme.accentSecondary)
        KnobView(value: .constant(0.5), title: "DRIVE", color: AppTheme.accent)
    }
    .padding(30)
    .background(AppTheme.background)
}
