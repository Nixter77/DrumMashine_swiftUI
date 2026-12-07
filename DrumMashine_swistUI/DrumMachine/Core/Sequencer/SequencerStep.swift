import Foundation

// MARK: - Core/Sequencer
nonisolated struct SequencerStep: Identifiable, Codable, Sendable, Equatable {
    var id: UUID = UUID()
    var isActive: Bool = false
    var velocity: Float = 0.8
    var probability: Float = 1.0
    /// Nil is an unaccented step, the same as a file written before AD-1.
    var accent: Bool? = nil
    /// Nil is articulation 0.
    var articulation: Int? = nil
}

extension SequencerStep {
    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        isActive = try container.decodeIfPresent(Bool.self, forKey: .isActive) ?? false
        velocity = InputValidation.clampFinite(
            try container.decodeIfPresent(Float.self, forKey: .velocity) ?? 0.8,
            0.0, 1.0, default: 0.8
        )
        probability = InputValidation.clampFinite(
            try container.decodeIfPresent(Float.self, forKey: .probability) ?? 1.0,
            0.0, 1.0, default: 1.0
        )
        accent = try container.decodeIfPresent(Bool.self, forKey: .accent)
        if let rawArticulation = try container.decodeIfPresent(Int.self, forKey: .articulation),
           (0..<InputValidation.maxArticulations).contains(rawArticulation) {
            articulation = rawArticulation
        } else {
            articulation = nil
        }
    }
}
