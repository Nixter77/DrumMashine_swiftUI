import AVFoundation
import CoreMIDI
import Foundation
import Synchronization
import Testing
@testable import DrumMashine_swistUI

@MainActor
struct AuditImprovementsTests {

    // MARK: - 1. Security & Path Traversal

    @Test func safeSampleFileNameRejectsTraversalAndNonAudio() {
        #expect(InputValidation.safeSampleFileName("kick_01.wav") == "kick_01.wav")
        #expect(InputValidation.safeSampleFileName("snare.AIFF") == "snare.AIFF")
        #expect(InputValidation.safeSampleFileName("hat.caf") == "hat.caf")
        #expect(InputValidation.safeSampleFileName("../patterns.json") == nil)
        #expect(InputValidation.safeSampleFileName("../Backups/a.wav") == nil)
        #expect(InputValidation.safeSampleFileName("sub/dir.wav") == nil)
        #expect(InputValidation.safeSampleFileName("sub\\dir.wav") == nil)
        #expect(InputValidation.safeSampleFileName(".hidden.wav") == nil)
        #expect(InputValidation.safeSampleFileName("evil.sh") == nil)
        #expect(InputValidation.safeSampleFileName("bad\0.wav") == nil)
        #expect(InputValidation.safeSampleFileName(String(repeating: "a", count: 260) + ".wav") == nil)
    }

    @Test func traversalInDecodedSamplePresetCannotDeleteOutsideSamples() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sec-traversal-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let victim = dir.appendingPathComponent("victim.wav")
        try Data([1, 2, 3, 4]).write(to: victim)

        let id = UUID()
        let json = """
        {
          "id": "\(id.uuidString)",
          "name": "Evil",
          "filename": "../victim.wav",
          "category": "kick",
          "origin": "user",
          "source": { "sample": { "fileName": "../victim.wav", "originalName": "victim.wav" } }
        }
        """
        let decoded = try JSONDecoder().decode(SoundPreset.self, from: Data(json.utf8))
        if case .sample(let fileName, _) = decoded.source {
            #expect(fileName.isEmpty)
        } else {
            Issue.record("expected sanitized sample source")
        }

        let store = UserPresetStore(directory: dir)
        store.save(decoded)
        store.delete(id: id)
        #expect(FileManager.default.fileExists(atPath: victim.path))

        let rendered = SampleImporter.render(
            fileName: "../victim.wav",
            sampleRoot: dir.appendingPathComponent("Samples", isDirectory: true),
            sampleRate: 48_000,
            pitch: 0
        )
        #expect(rendered == [0])
    }

    @Test func sampleImporterRejectsSymlinkSource() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sec-symlink-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let realWav = dir.appendingPathComponent("real.wav")
        try SampleTone.write(to: realWav)
        let linkWav = dir.appendingPathComponent("link.wav")
        try FileManager.default.createSymbolicLink(at: linkWav, withDestinationURL: realWav)

        #expect(throws: Error.self) {
            _ = try SampleImporter.importFile(linkWav, voice: .perc, into: dir)
        }
    }

    @Test func adversarialNumericJSONClampsAndSynthesizesSafely() throws {
        let json = """
        {
          "name": "Bomb",
          "category": "percussion",
          "volume": 1e38,
          "pan": -999,
          "pitch": 99999,
          "attack": 1e20,
          "decay": 1e20,
          "sustain": -5,
          "release": 1e20,
          "chokeGroup": 3000000000,
          "synth": { "clap": { "bursts": 100000000, "hpHz": 0, "lpHz": 0 } }
        }
        """
        let preset = try JSONDecoder().decode(SoundPreset.self, from: Data(json.utf8))
        #expect(preset.chokeGroup == nil)
        #expect(preset.decay <= 10)
        #expect(preset.pitch <= 48)
        #expect(preset.volume <= 32)

        let buf = DrumSynthesizer.samples(for: preset, sampleRate: 24_000)
        #expect(!buf.isEmpty)
        let allFinite = buf.allSatisfy { $0.isFinite }
        #expect(allFinite)

        let stepJSON = #"{"isActive":true,"velocity":1e38,"probability":50,"articulation":3000000000}"#
        let step = try JSONDecoder().decode(SequencerStep.self, from: Data(stepJSON.utf8))
        #expect(step.velocity == 1.0)
        #expect(step.probability == 1.0)
        #expect(step.articulation == nil)

        let mapJSON = #"{"notes":[{"track":99,"articulation":0},{"track":1,"articulation":2}]}"#
        let midiMap = try JSONDecoder().decode(MIDIMap.self, from: Data(mapJSON.utf8))
        #expect(midiMap.binding(note: 0) == nil)
        #expect(midiMap.binding(note: 1) == MIDIBinding(track: 1, articulation: 2))
    }

    @Test func adoptAndApplyPatternNormalizeTrackCountToEight() {
        let seq = SequencerEngine()
        let kick = SoundLibraryManager.shared.defaultPreset(forTrackIndex: 0)
        let twelveTracks = (0..<12).map { _ in SequencerTrack(soundPreset: kick, stepsCount: 16) }
        seq.apply(pattern: DrumPattern(name: "Wide", tracks: twelveTracks, bpm: 120, swing: 0, stepCount: .sixteen))
        #expect(seq.tracks.count == 8)

        let twoTracks = (0..<2).map { _ in SequencerTrack(soundPreset: kick, stepsCount: 8) }
        let session = SessionState(tracks: twoTracks, bpm: 125, swing: 10)
        seq.adopt(session)
        #expect(seq.tracks.count == 8)
    }

    // MARK: - 2. Persistence Safety

    @Test func secondLaunchAfterBackupRecoveryRetainsRecoveredData() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sec-bak-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PersistenceStore(directory: dir)
        let original = PatternLibrary(
            patterns: [DrumPattern(name: "Saved", tracks: [], bpm: 111, swing: 5, stepCount: .sixteen)],
            activePatternIndex: 0
        )
        try store.write(original, name: "patterns", version: 1)
        try store.write(original, name: "patterns", version: 1)
        // Corrupt primary; first read quarantines primary and recovers backup.
        try Data("bad".utf8).write(to: store.fileURL("patterns"))
        let first = try store.read("patterns", as: PatternLibrary.self, maximumVersion: 1)
        guard case .recovered(let p1, _) = first else {
            Issue.record("expected first recovery from backup")
            return
        }
        #expect(p1 == original)
        // Second launch with no edits in between: primary is still gone, backup MUST still recover.
        let second = try store.read("patterns", as: PatternLibrary.self, maximumVersion: 1)
        guard case .recovered(let p2, _) = second else {
            Issue.record("expected second launch to keep recovering from backup")
            return
        }
        #expect(p2 == original)
    }

    @Test func writesBlockedPreventsProjectApply() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sec-blocked-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "Blocked-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let future = Data(#"{"version":99,"savedAt":"2026-10-08T00:00:00Z","payload":{}}"#.utf8)
        try future.write(to: dir.appendingPathComponent("patterns.json"))

        let patterns = PatternManager(defaults: defaults, directory: dir)
        let session = SessionStore(directory: dir, patterns: patterns)
        let presets = UserPresetStore(directory: dir)
        #expect(patterns.isWritesBlocked)
        #expect(throws: Error.self) {
            try DrumProject(name: "Incoming").apply(to: patterns, session: session, presets: presets, mode: .replace)
        }
    }

    // MARK: - 3. CoreMIDI & VoiceEngine Memory Safety

    @Test func midiParserPreservesRunningStatusAcrossClockAndSysEx() {
        // NoteOn ch0 note 36 vel 100, interleaved MIDI Clock 0xF8, running-status note 38 vel 90,
        // SysEx F0 7E 7F 06 01 F7, then NoteOn ch0 note 42 vel 80.
        let bytes: [UInt8] = [
            0x90, 36, 100,
            0xF8,
            38, 90,
            0xF0, 0x7E, 0x7F, 0x06, 0x01, 0xF7,
            0x90, 42, 80
        ]
        let parsed = MIDIPacketParser.events(bytes: bytes)
        #expect(parsed == [
            .noteOn(channel: 0, note: 36, velocity: 100),
            .noteOn(channel: 0, note: 38, velocity: 90),
            .noteOn(channel: 0, note: 42, velocity: 80)
        ])
    }

    @Test func midiReceiveTraversesMultiPacketListAndForwardsArticulation() {
        let input = MIDIInput()
        let engine = VoiceEngine(sampleRate: 48_000)
        input.attach(engine)
        let recorded = Mutex<[MIDIHit]>([])
        input.onRecord = { hit in
            recorded.withLock { $0.append(hit) }
        }

        // Build a 3-packet MIDIPacketList: CC4=64 (half-open hat), Snare Rimshot (40), Hat (42).
        var buffer = [UInt8](repeating: 0, count: 1024)
        buffer.withUnsafeMutableBytes { raw in
            let listPtr = raw.baseAddress!.assumingMemoryBound(to: MIDIPacketList.self)
            var cur = MIDIPacketListInit(listPtr)
            let p1: [UInt8] = [0xB0, 4, 64]
            let p2: [UInt8] = [0x90, 40, 110]
            let p3: [UInt8] = [0x90, 42, 100]
            cur = MIDIPacketListAdd(listPtr, 1024, cur, 0, p1.count, p1)
            cur = MIDIPacketListAdd(listPtr, 1024, cur, 0, p2.count, p2)
            _ = MIDIPacketListAdd(listPtr, 1024, cur, 0, p3.count, p3)
            input.receive(listPtr)
        }

        let hits = recorded.withLock { $0 }
        #expect(hits.count == 2)
        // Note 40 is Snare Rimshot (track 1, articulation 1).
        #expect(hits[0].track == 1)
        #expect(hits[0].articulation == 1)
        // Note 42 with CC4=64 overrides to half-open (track 2, articulation 3).
        #expect(hits[1].track == 2)
        #expect(hits[1].articulation == 3)
    }

    @Test func voiceEngineDuplicateBankInstallReleasesWithoutLeak() {
        let engine = VoiceEngine(sampleRate: 48_000)
        weak var weakBank: LayerBank?
        do {
            let bank = LayerBank.make(
                articulations: [[[[0.5, 0.25, 0]]]],
                velocityHi: [1.0],
                velocityRef: [0.8],
                curve: Array(repeating: 1, count: 128),
                useCurve: true
            )
            weakBank = bank
            // Install the same LayerBank instance on two tracks and twice on track 0.
            engine.swapLayers(track: 0, bank: bank)
            engine.swapLayers(track: 0, bank: bank)
            engine.swapLayers(track: 1, bank: bank)
            var l = [Float](repeating: 0, count: 64)
            var r = [Float](repeating: 0, count: 64)
            engine.renderBlock(frameCount: 64, left: &l, right: &r)
            engine.swapSample(track: 0, samples: [0.1, 0])
            engine.swapSample(track: 1, samples: [0.1, 0])
            engine.renderBlock(frameCount: 64, left: &l, right: &r)
            _ = engine.drainRetired()
        }
        #expect(weakBank == nil)
    }

    @Test func voiceEngineShortLegacyStealTailFinishesAndRetires() {
        let engine = VoiceEngine(sampleRate: 48_000)
        // 10-frame sample stolen near its end (shorter than 144-frame steal fade).
        engine.swapSample(track: 0, samples: Array(repeating: 0.4, count: 10))
        var l = [Float](repeating: 0, count: 32)
        var r = [Float](repeating: 0, count: 32)
        // Trigger 5 times so slot 0 is stolen while near end of sample.
        for i in 0..<5 {
            engine.trigger(track: 0, velocity: 1.0, chokeGroup: -1, atSample: Int64(i * 2))
        }
        engine.renderBlock(frameCount: 32, left: &l, right: &r)
        engine.swapSample(track: 0, samples: [0.1, 0])
        engine.renderBlock(frameCount: 32, left: &l, right: &r)
        let freed = engine.drainRetired()
        #expect(freed >= 1)
    }

    @Test func spectrumAnalyzerStaysFiniteOnNaNInput() {
        let analyzer = SpectrumAnalyzer()
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024)!
        buf.frameLength = 1024
        for i in 0..<1024 {
            buf.floatChannelData![0][i] = i == 10 ? .nan : 0.2
            buf.floatChannelData![1][i] = i == 20 ? .infinity : 0.2
        }
        analyzer.makeTapBlock()(buf, AVAudioTime(sampleTime: 0, atRate: 48_000))
        let frame = analyzer.copyFrame()
        #expect(frame.rmsL.isFinite && frame.rmsR.isFinite)
        #expect(frame.peakL.isFinite && frame.peakR.isFinite)
        let bandsFinite = frame.bands.allSatisfy { $0.isFinite }
        let waveFinite = frame.waveform.allSatisfy { $0.isFinite }
        #expect(bandsFinite)
        #expect(waveFinite)
    }

    // MARK: - 4. Input & Layout Geometry

    @Test func keyboardRouterHandlesShiftDigitsAndNonLatinFillKeyCode() {
        // macOS sends "!" with keyCode 18 when pressing Shift+1.
        let shiftOne = KeyboardRouter.decide(
            characters: "!", keyCode: 18,
            command: false, option: false, control: false, shift: true,
            isRepeat: false, audioReady: true, isKeyWindow: true,
            isPanel: false, hasSheet: false, firstResponderIsText: false
        )
        #expect(shiftOne == .pad(track: 0, ghost: false, accent: true))

        // Russian keyboard layout sends "а" with physical keyCode 3 for F.
        let russianFill = KeyboardRouter.decide(
            characters: "а", keyCode: 3,
            command: false, option: false, control: false, shift: false,
            isRepeat: false, audioReady: true, isKeyWindow: true,
            isPanel: false, hasSheet: false, firstResponderIsText: false
        )
        #expect(russianFill == .fillOnce)
    }

    @Test func playheadColumnAndVelocityLaneGeometryAreMonotonic() {
        var prevX: CGFloat = -1
        for col in 0..<16 {
            let geom = PlayheadOverlayNSView.stepColumnX(column: col, totalWidth: 800, stepCount: 16)
            #expect(geom != nil)
            if let geom {
                #expect(geom.width > 5)
                #expect(geom.minX > prevX)
                prevX = geom.minX + geom.width
            }
        }
        #expect(prevX < 800)

        var lastStep = -1
        for i in 0..<16 {
            let x = (CGFloat(i) + 0.5) / 16.0 * 480.0
            let idx = VelocityLaneStrip.stepIndex(atX: x, totalWidth: 480, beatCount: 4)
            #expect(idx == i)
            if let idx {
                #expect(idx >= lastStep)
                lastStep = idx
            }
        }
    }
}
