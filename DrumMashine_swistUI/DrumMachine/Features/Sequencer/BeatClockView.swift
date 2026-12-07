import SwiftUI

// MARK: - Beat Clock View (animated beat indicator above sequencer)
struct BeatClockView: View {
    var currentStep: Int = 0
    var isPlaying: Bool = false
    var stepCount: StepCount
    var sequencer: SequencerEngine? = nil
    var showsLayoutForSnapshot: Bool = false
    var onSelectStepCount: ((StepCount) -> Void)? = nil
    private let theme = ThemeStore.shared
    
    // 4 beats, each beat = 4 steps
    private var currentBeat: Int { currentStep / 4 }
    private var totalBeats: Int { stepCount.rawValue / 4 }
    
    var body: some View {
        HStack(spacing: 0) {
            // Beat indicators: live uses an AppKit/CoreGraphics layer view to avoid 60 Hz SwiftUI layout passes.
            if let sequencer, !showsLayoutForSnapshot {
                LiveBeatDotsView(
                    sequencer: sequencer,
                    totalBeats: totalBeats,
                    themeStyle: theme.style
                )
                .frame(width: CGFloat(totalBeats) * 28 - 6, height: 22)
            } else {
                HStack(spacing: 6) {
                    ForEach(0..<totalBeats, id: \.self) { beat in
                        BeatDot(
                            beat: beat,
                            currentBeat: currentBeat,
                            isPlaying: isPlaying,
                            totalBeats: totalBeats
                        )
                    }
                }
            }
            
            Spacer()
            
            // Step count selector
            HStack(spacing: 4) {
                Text("STEPS")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(AppTheme.textTertiary)
                
                ForEach(StepCount.allCases, id: \.self) { sc in
                    Button {
                        onSelectStepCount?(sc)
                    } label: {
                        Text(sc.label)
                            .font(.system(.caption2, design: .monospaced).weight(.bold))
                            .foregroundColor(stepCount == sc ? AppTheme.accent : AppTheme.textTertiary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(stepCount == sc ? AppTheme.accent.opacity(0.15) : Color.clear)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 4)
                                            .stroke(stepCount == sc ? AppTheme.accent.opacity(0.4) : Color.gray.opacity(0.2), lineWidth: 1)
                                    )
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(sc.rawValue) steps")
                    .accessibilityAddTraits(stepCount == sc ? .isSelected : [])
                }
            }
        }
        .frame(height: 32)  // Fixed height — pulse ring animation must not shift layout
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

// MARK: - Individual Beat Dot
struct BeatDot: View {
    let beat: Int
    let currentBeat: Int
    let isPlaying: Bool
    let totalBeats: Int
    
    private var isActive: Bool { isPlaying && beat == currentBeat }
    
    // Colour cycles through 4 beat colours
    private var beatColor: Color {
        let colors: [Color] = [
            AppTheme.accent,
            AppTheme.accentSecondary,
            AppTheme.accentSuccess,
            AppTheme.effectPurple
        ]
        return colors[beat % colors.count]
    }
    
    var body: some View {
        ZStack {
            Circle()
                .fill(isActive ? beatColor : AppTheme.hairline.opacity(0.08))
                .frame(width: 15, height: 15)
                .shadow(color: isActive ? beatColor.opacity(0.7) : .clear, radius: 6)
                .overlay(
                    Circle()
                        .stroke(isActive ? beatColor.opacity(0.5) : AppTheme.hairline.opacity(0.12), lineWidth: 1)
                )
            
            // Beat number
            Text("\(beat + 1)")
                .font(.system(size: 8, weight: .bold, design: .monospaced))
                .foregroundColor(isActive ? .white : AppTheme.textTertiary)
        }
        // Constant 22×22 frame so toggling active never shifts sibling beat dots.
        .frame(width: 22, height: 22)
    }
}
