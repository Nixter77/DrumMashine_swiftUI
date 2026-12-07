import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Copies a user recording into Samples and renders it at the device rate.
/// Pitch is a resample, so a later device-rate change reads the original file again.
nonisolated enum SampleImporter {
    static let maxDuration = 10.0
    static let maxBytes = 50 * 1024 * 1024
    static let rightsLine = "Импортируйте только звуки, на которые у вас есть права"

    struct Failure: Error {
        var reason: String
    }

    static var readableTypes: [UTType] {
        var types: [UTType] = [.wav, .aiff]
        if let caf = UTType(filenameExtension: "caf") {
            types.append(caf)
        }
        return types
    }

    @MainActor
    static func place(_ url: URL, onTrack track: Int, sequencer: SequencerEngine) {
        guard sequencer.tracks.indices.contains(track) else { return }
        let voice = sequencer.tracks[track].soundPreset.resolvedVoice
        let directory = PatternManager.shared.directory
        let accessing = url.startAccessingSecurityScopedResource()
        Task {
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                let preset = try await importFileOffMain(url, voice: voice, into: directory)
                await MainActor.run {
                    guard sequencer.tracks.indices.contains(track) else { return }
                    UserPresetStore.shared.save(preset)
                    UserPresetStore.shared.flush()
                    sequencer.tracks[track].soundPreset = preset
                    sequencer.notePadSoundEdited()
                    AudioEngineManager.shared.loadSound(preset: preset, forTrack: track)
                }
            } catch {
                return
            }
        }
    }

    @MainActor
    static func storeInLibrary(_ url: URL, voice: SoundPreset.VoiceKind) {
        let directory = PatternManager.shared.directory
        let accessing = url.startAccessingSecurityScopedResource()
        Task {
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                let preset = try await importFileOffMain(url, voice: voice, into: directory)
                await MainActor.run {
                    UserPresetStore.shared.save(preset)
                    UserPresetStore.shared.flush()
                }
            } catch {
                return
            }
        }
    }

    /// Runs file validation and copy off the main actor for UI drag/drop and file pickers.
    private static func importFileOffMain(
        _ url: URL,
        voice: SoundPreset.VoiceKind,
        into directory: URL
    ) async throws -> SoundPreset {
        try await Task.detached(priority: .userInitiated) {
            try performImport(url, voice: voice, into: directory)
        }.value
    }

    /// Copies the file, then returns a user preset. The caller saves it.
    @MainActor
    static func importFile(
        _ url: URL,
        voice: SoundPreset.VoiceKind,
        into directory: URL
    ) throws -> SoundPreset {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        return try performImport(url, voice: voice, into: directory)
    }

    private static func performImport(
        _ url: URL,
        voice: SoundPreset.VoiceKind,
        into directory: URL
    ) throws -> SoundPreset {
        guard url.isFileURL else {
            throw reportAndFail("некорректный путь к файлу", file: url.lastPathComponent, url: url)
        }
        let ext = url.pathExtension.lowercased()
        guard InputValidation.allowedSampleExtensions.contains(ext) else {
            throw reportAndFail("нужен WAV, AIFF или CAF", file: url.lastPathComponent, url: url)
        }
        let values: URLResourceValues
        do {
            values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        } catch {
            throw reportAndFail("не удалось прочитать файл", file: url.lastPathComponent, url: url)
        }
        guard values.isSymbolicLink == false, values.isRegularFile == true else {
            throw reportAndFail("ссылки и каталоги не поддерживаются", file: url.lastPathComponent, url: url)
        }
        guard let size = values.fileSize, size > 0, size <= maxBytes else {
            throw reportAndFail("файл больше 50 МБ или пустой", file: url.lastPathComponent, url: url)
        }
        let probed: AVAudioFile
        do {
            probed = try AVAudioFile(forReading: url)
        } catch {
            throw reportAndFail("некорректный аудиофайл", file: url.lastPathComponent, url: url)
        }
        let fileRate = probed.processingFormat.sampleRate
        let channels = probed.processingFormat.channelCount
        guard fileRate.isFinite, fileRate >= 8_000, fileRate <= 384_000,
              channels >= 1, channels <= 8, probed.length > 0 else {
            throw reportAndFail("неподдерживаемый формат аудио", file: url.lastPathComponent, url: url)
        }
        if Double(probed.length) / fileRate > maxDuration {
            throw reportAndFail("файл длиннее 10 с", file: url.lastPathComponent, url: url)
        }
        let rawData: Data
        do {
            rawData = try InputValidation.readBoundedData(from: url, maxBytes: maxBytes)
        } catch {
            throw reportAndFail("файл больше 50 МБ", file: url.lastPathComponent, url: url)
        }
        let samples = directory.appendingPathComponent("Samples", isDirectory: true)
        let storedName = "\(UUID().uuidString).\(ext)"
        let destination = samples.appendingPathComponent(storedName)
        do {
            try FileManager.default.createDirectory(at: samples, withIntermediateDirectories: true)
            try rawData.write(to: destination, options: .atomic)
        } catch {
            throw reportAndFail(error.localizedDescription, file: url.lastPathComponent, url: url)
        }
        return preset(storedName: storedName, original: url.lastPathComponent, voice: voice)
    }

    @MainActor
    static func isMissing(_ preset: SoundPreset) -> Bool {
        guard case .sample(let fileName, _) = preset.source else { return false }
        let samplesRoot = PatternManager.shared.directory.appendingPathComponent("Samples", isDirectory: true)
        guard let url = InputValidation.safeSampleURL(named: fileName, inside: samplesRoot) else {
            return true
        }
        return !InputValidation.isRegularNonSymlinkFile(at: url, inside: samplesRoot)
    }

    /// Mono float buffer at `sampleRate`, before ADSR and normalize. A missing file is silence.
    static func render(
        fileName: String,
        sampleRoot: URL,
        sampleRate: Double,
        pitch: Float
    ) -> [Float] {
        guard let url = InputValidation.safeSampleURL(named: fileName, inside: sampleRoot) else {
            report(fileName, url: sampleRoot, reason: "некорректное имя файла")
            return [0]
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            reportMissing(fileName, url: url)
            return [0]
        }
        guard InputValidation.isRegularNonSymlinkFile(at: url, inside: sampleRoot) else {
            report(fileName, url: sampleRoot, reason: "небезопасный путь к файлу")
            return [0]
        }
        do {
            return try renderFile(url, sampleRate: sampleRate, pitch: pitch)
        } catch {
            report(fileName, url: url, reason: error.localizedDescription)
            return [0]
        }
    }

    private static func preset(
        storedName: String,
        original: String,
        voice: SoundPreset.VoiceKind
    ) -> SoundPreset {
        let display = (original as NSString).deletingPathExtension
        var preset = SoundPreset(
            id: UUID(),
            name: display.isEmpty ? original : display,
            filename: storedName,
            category: category(for: voice),
            origin: .user
        )
        preset.voice = voice
        preset.source = .sample(fileName: storedName, originalName: original)
        preset.attack = 0
        preset.decay = 0
        preset.sustain = 1
        preset.release = 0
        return preset
    }

    private static func category(for voice: SoundPreset.VoiceKind) -> SoundPreset.SoundCategory {
        switch voice {
        case .kick: return .kick
        case .snare: return .snare
        case .closedHat, .openHat: return .hihat
        case .clap, .tom, .perc: return .percussion
        case .ride, .crash: return .cymbals
        case .fx: return .fx
        }
    }

    private static func reportAndFail(_ reason: String, file: String, url: URL) -> Failure {
        report(file, url: url, reason: reason)
        return Failure(reason: reason)
    }

    private static func reportMissing(_ fileName: String, url: URL) {
        report(fileName, url: url, reason: "файл не найден")
    }

    private static func report(_ fileName: String, url: URL, reason: String) {
        Task { @MainActor in
            PersistenceAlerts.shared.report(
                .failed(operation: .read, file: fileName, reason: reason),
                url: url
            )
        }
    }

    /// AVAudioConverter calls the input block on the thread that is inside `convert`.
    /// Reads in bounded chunks so compressed or high-rate files cannot trigger multi-GB PCM allocations.
    private nonisolated final class StreamingConverterPull: @unchecked Sendable {
        private let file: AVAudioFile
        private let chunk: AVAudioPCMBuffer
        private var remainingFrames: AVAudioFramePosition

        init(file: AVAudioFile, chunk: AVAudioPCMBuffer, maxFrames: AVAudioFramePosition) {
            self.file = file
            self.chunk = chunk
            self.remainingFrames = maxFrames
        }

        func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioPCMBuffer? {
            guard remainingFrames > 0 else {
                status.pointee = .endOfStream
                return nil
            }
            let want = AVAudioFrameCount(min(AVAudioFramePosition(chunk.frameCapacity), remainingFrames))
            chunk.frameLength = 0
            do {
                try file.read(into: chunk, frameCount: want)
            } catch {
                remainingFrames = 0
                status.pointee = .endOfStream
                return nil
            }
            if chunk.frameLength == 0 {
                remainingFrames = 0
                status.pointee = .endOfStream
                return nil
            }
            remainingFrames -= AVAudioFramePosition(chunk.frameLength)
            status.pointee = .haveData
            return chunk
        }
    }

    /// `converterRate` is the device rate divided by the pitch ratio, so the buffer played
    /// at the device rate is shorter when the pitch goes up.
    private static func renderFile(_ url: URL, sampleRate: Double, pitch: Float) throws -> [Float] {
        guard sampleRate.isFinite, sampleRate >= 8_000, sampleRate <= 384_000 else { return [0] }
        let file = try AVAudioFile(forReading: url)
        let source = file.processingFormat
        guard source.sampleRate.isFinite, source.sampleRate >= 8_000, source.sampleRate <= 384_000,
              source.channelCount >= 1, source.channelCount <= 8,
              file.length > 0 else { return [0] }
        let safePitch = InputValidation.clampFinite(pitch, -48, 48, default: 0)
        let ratio = pow(2.0, Double(safePitch) / 12.0)
        let converterRate = min(384_000.0, max(8_000.0, sampleRate / max(ratio, 0.0625)))
        guard let destination = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: converterRate,
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: source, to: destination) else {
            return [0]
        }
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        let maxInputFrames = min(file.length, AVAudioFramePosition((source.sampleRate * maxDuration).rounded(.up)) + 4096)
        let chunkFrames = AVAudioFrameCount(min(maxInputFrames, 8192))
        guard let inputChunk = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: chunkFrames),
              let output = AVAudioPCMBuffer(pcmFormat: destination, frameCapacity: 4096) else {
            return [0]
        }
        let maxOutputFrames = Int((sampleRate * maxDuration).rounded(.up)) + 512
        let rawEstimate = Double(maxInputFrames) * converterRate / source.sampleRate
        let estimated = rawEstimate.isFinite ? Int(min(Double(maxOutputFrames), max(1, rawEstimate))) : maxOutputFrames
        let limit = min(estimated + 512, maxOutputFrames)
        let pull = StreamingConverterPull(file: file, chunk: inputChunk, maxFrames: maxInputFrames)
        var produced: [Float] = []
        produced.reserveCapacity(min(max(estimated, 1), limit))
        var error: NSError?
        while produced.count < limit {
            output.frameLength = output.frameCapacity
            let status = converter.convert(to: output, error: &error) { _, outStatus in
                pull.next(outStatus)
            }
            if status == .error {
                throw error ?? Failure(reason: "конвертер")
            }
            let wrote = Int(output.frameLength)
            if wrote > 0, let channel = output.floatChannelData?[0] {
                let take = min(wrote, limit - produced.count)
                for i in 0..<take {
                    let s = channel[i]
                    produced.append(s.isFinite ? s : 0)
                }
            }
            if status == .endOfStream || status == .inputRanDry || wrote == 0 {
                break
            }
        }
        return produced.isEmpty ? [0] : produced
    }
}
