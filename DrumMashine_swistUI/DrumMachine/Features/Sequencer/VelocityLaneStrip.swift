import AppKit
import SwiftUI

/// Bars under the selected track. Height is velocity, accent is brighter, a dot marks a ghost.
/// Uses analytic geometry over one container width instead of 16–32 per-bar GeometryReaders + PreferenceKeys.
struct VelocityLaneStrip: View {
    @Binding var track: SequencerTrack
    let trackIndex: Int
    let stepCount: Int
    var trackColor: Color
    var sequencer: SequencerEngine
    @Environment(\.undoManager) private var undoManager
    @State private var dragBefore: [SequencerTrack]?
    @State private var lastPaintedIndex: Int?
    @State private var lastPaintedVelocity: Float?

    var body: some View {
        let beatCount = max(1, stepCount / 4)
        HStack(spacing: 4) {
            Text("VEL")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(AppTheme.textSecondary)
                .frame(width: AppLayout.sequencerTrackWidth, alignment: .leading)

            GeometryReader { geo in
                HStack(spacing: 4) {
                    ForEach(0..<beatCount, id: \.self) { beat in
                        HStack(spacing: 3) {
                            ForEach(0..<4, id: \.self) { sub in
                                let stepIndex = beat * 4 + sub
                                if stepIndex < track.steps.count {
                                    bar(stepIndex)
                                }
                            }
                        }
                        .padding(.horizontal, 2)
                    }
                }
                .contentShape(Rectangle())
                .gesture(drag(size: geo.size, beatCount: beatCount))
            }
            .frame(height: 28)

            Color.clear.frame(width: AppLayout.sequencerMuteWidth)
            Color.clear.frame(width: AppLayout.sequencerVolumeWidth)
            Color.clear.frame(width: AppLayout.sequencerPanWidth)
        }
        .frame(height: 28)
    }

    private func bar(_ index: Int) -> some View {
        let step = track.steps[index]
        let accent = step.accent == true
        return ZStack(alignment: .bottom) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(AppTheme.inactiveStep)
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(trackColor.opacity(accent ? 1 : (step.isActive ? 0.75 : 0.42)))
                .frame(height: max(2, 24 * CGFloat(min(1, max(0, step.velocity)))))
            if VelocityLane.isGhostMark(step.velocity) {
                Circle()
                    .fill(AppTheme.surface)
                    .frame(width: 5, height: 5)
                    .overlay(Circle().fill(AppTheme.textPrimary).frame(width: 3, height: 3))
                    .padding(.bottom, 1)
            }
        }
        .overlay(alignment: .top) {
            if accent {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(AppTheme.textPrimary)
                    .padding(.top, 1)
            }
        }
        .overlay {
            if accent {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .stroke(AppTheme.textPrimary.opacity(0.85), lineWidth: 1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("seq.velocityLane.\(trackIndex).\(index)")
        .accessibilityLabel("Velocity \(trackIndex + 1) \(index + 1)")
        .accessibilityValue(String(format: "%.2f", step.velocity))
        .onTapGesture(count: 2) {
            sequencer.applyVelocityLane(track: trackIndex, name: "Velocity", undoManager: undoManager) { steps, _ in
                steps = VelocityLane.setDefault(steps, index: index)
            }
        }
    }

    private func drag(size: CGSize, beatCount: Int) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard sequencer.tracks.indices.contains(trackIndex),
                      let index = Self.stepIndex(atX: value.location.x, totalWidth: size.width, beatCount: beatCount) else { return }
                let vel = Self.velocity(atY: value.location.y, height: size.height)
                if dragBefore == nil { dragBefore = sequencer.tracks }
                let option = NSEvent.modifierFlags.contains(.option)
                var steps = sequencer.tracks[trackIndex].steps
                if let prevIndex = lastPaintedIndex, let prevVel = lastPaintedVelocity, abs(index - prevIndex) > 1 {
                    let span = index - prevIndex
                    let count = abs(span)
                    let dir = span > 0 ? 1 : -1
                    for offset in 1...count {
                        let interpIndex = prevIndex + offset * dir
                        let t = Float(offset) / Float(count)
                        let interpVel = prevVel + (vel - prevVel) * t
                        steps = VelocityLane.paint(steps, index: interpIndex, velocity: interpVel, activeOnly: option)
                    }
                } else {
                    steps = VelocityLane.paint(steps, index: index, velocity: vel, activeOnly: option)
                }
                lastPaintedIndex = index
                lastPaintedVelocity = vel
                guard steps != sequencer.tracks[trackIndex].steps else { return }
                sequencer.tracks[trackIndex].steps = steps
            }
            .onEnded { _ in
                if let before = dragBefore {
                    sequencer.registerTrackSwap(undoManager: undoManager, tracks: before, name: "Velocity")
                }
                dragBefore = nil
                lastPaintedIndex = nil
                lastPaintedVelocity = nil
            }
    }

    static func stepIndex(atX x: CGFloat, totalWidth: CGFloat, beatCount: Int) -> Int? {
        guard totalWidth > 1, beatCount > 0 else { return nil }
        let totalSteps = beatCount * 4
        let gaps = CGFloat(max(0, beatCount - 1)) * 4
        let beatWidth = max(1, (totalWidth - gaps) / CGFloat(beatCount))
        let clampedX = min(totalWidth, max(0, x))
        let beatStride = beatWidth + 4
        let beat = min(beatCount - 1, max(0, Int(clampedX / beatStride)))
        let inBeatX = clampedX - CGFloat(beat) * beatStride
        let innerW = max(1, beatWidth - 4)
        let sub = min(3, max(0, Int(((inBeatX - 2) / innerW) * 4)))
        let idx = beat * 4 + sub
        return min(totalSteps - 1, max(0, idx))
    }

    static func velocity(atY y: CGFloat, height: CGFloat) -> Float {
        guard height > 1 else { return VelocityLane.resetVelocity }
        let clamped = min(max(0, y), height)
        return Float(1 - clamped / height)
    }
}
