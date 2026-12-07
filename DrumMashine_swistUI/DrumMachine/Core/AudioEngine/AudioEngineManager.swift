import AVFoundation
import AudioToolbox
import Foundation
import Observation
import Synchronization
import os

/// Apple's peak limiter has attack, decay, and pre-gain, but no ceiling.
/// 0.89 is about −1 dBFS on the main mixer when the unit is already limiting to full scale.
nonisolated enum MasterLimiter {
    static let ceilingGain: Float = 0.89

    static func makeNode() -> AVAudioUnitEffect {
        let description = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_PeakLimiter,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        return AVAudioUnitEffect(audioComponentDescription: description)
    }

    static func configure(_ node: AVAudioUnit) {
        let unit = node.audioUnit
        AudioUnitSetParameter(unit, kLimiterParam_AttackTime, kAudioUnitScope_Global, 0, 0.002, 0)
        AudioUnitSetParameter(unit, kLimiterParam_DecayTime, kAudioUnitScope_Global, 0, 0.050, 0)
        AudioUnitSetParameter(unit, kLimiterParam_PreGain, kAudioUnitScope_Global, 0, 0, 0)
    }
}

/// Apple's DynamicsProcessor used as a bus compressor.
nonisolated enum BusCompressor {
    static func makeNode() -> AVAudioUnitEffect {
        let description = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_DynamicsProcessor,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        return AVAudioUnitEffect(audioComponentDescription: description)
    }

    /// amount 0...1 -> headroom 30...1 dB (less headroom squeezes harder).
    static func headroom(amount: Float) -> Float { 30 - min(1, max(0, amount)) * 29 }

    static func apply(_ s: EffectsChain.CompressorSettings, to node: AVAudioUnit) {
        let unit = node.audioUnit
        func set(_ id: AudioUnitParameterID, _ v: Float) {
            AudioUnitSetParameter(unit, id, kAudioUnitScope_Global, 0, v, 0)
        }
        set(kDynamicsProcessorParam_Threshold, min(0, max(-40, s.threshold)))
        set(kDynamicsProcessorParam_HeadRoom, headroom(amount: s.amount))
        set(kDynamicsProcessorParam_AttackTime, min(0.2, max(0.0001, s.attackMs / 1000)))
        set(kDynamicsProcessorParam_ReleaseTime, min(1, max(0.01, s.releaseMs / 1000)))
        set(kDynamicsProcessorParam_OverallGain, min(20, max(0, s.makeup)))
        set(kDynamicsProcessorParam_ExpansionRatio, 1)
        set(kDynamicsProcessorParam_ExpansionThreshold, -100)
    }
}

/// Knob positions are 0...1, except delay feedback which the rack stores as 0...100.
/// Reverb and delay stay at least half dry so a full mix does not erase the hit.
nonisolated enum EffectMapping {
    static func reverbMix(_ mix: Float) -> Float { unit(mix) * 50 }
    static func delayMix(_ mix: Float) -> Float { unit(mix) * 50 }

    static func delayFeedback(_ feedback: Float) -> Float {
        let unit = min(1, max(0, feedback / 100))
        return unit * 85
    }

    static func distortionMix(_ mix: Float) -> Float { unit(mix) * 100 }
    static func distortionPreGain(_ gain: Float) -> Float { min(20, max(-20, gain)) }
    static func eqGain(_ gain: Float) -> Float { min(12, max(-12, gain)) }

    private static func unit(_ mix: Float) -> Float { min(1, max(0, mix)) }
}
#if os(macOS)
import AppKit
#endif

// MARK: - Audio Error Handling
enum AudioError: LocalizedError {
    case engineSetupFailed
    case sampleLoadFailed(String)
    case bufferCreationFailed
    
    var errorDescription: String? {
        switch self {
        case .engineSetupFailed:
            return "Failed to initialize audio engine. Please restart the app."
        case .sampleLoadFailed(let name):
            return "Could not load sound: \(name)"
        case .bufferCreationFailed:
            return "Audio buffer creation failed"
        }
    }
}

// MARK: - AudioEngineManager (AVAudioEngine-based, low-latency)
@MainActor
@Observable
class AudioEngineManager {
    static let shared = AudioEngineManager()
    
    var isPlaying: Bool = false
    var isReady: Bool = false
    var loadingProgress: Double = 0.0
    var errorMessage: String?
    
    /// Master-mix analysis. The tap writes it off the main actor. Views poll `MeterModel`.
    let spectrumAnalyzer = SpectrumAnalyzer()
    
    // AVAudioEngine core
    let engine = AVAudioEngine()
    private var voiceEngine: VoiceEngine!
    /// Bumps on every preview so a slower layer bank cannot replace a newer one.
    private var previewLoadEpoch = 0
    private var trackVolumes = [Float](repeating: 1, count: 8)
    private var trackPans = [Float](repeating: 0, count: 8)
    
    // Effects on master bus
    private let reverbNode = AVAudioUnitReverb()
    private let delayNode = AVAudioUnitDelay()
    private let distortionNode = AVAudioUnitDistortion()
    private let eqNode = AVAudioUnitEQ(numberOfBands: 4)
    private let limiterNode = MasterLimiter.makeNode()
    private let compressorNode = BusCompressor.makeNode()
    /// Last settings written to each AU; unchanged sections are not re-sent on unrelated knob drags.
    private var appliedCompressor: EffectsChain.CompressorSettings?
    private var appliedEffects: EffectsChain?
    /// Skips reloading the reverb algorithm on every mix change. Nil forces a load.
    private var loadedReverbRoom: EffectsChain.ReverbRoom?
    
    // Effects settings. Views that read this redraw; the rest of the window does not.
    var effectsChain = EffectsChain()
    /// Launch applies the graph once. That pass must not write session.json.
    @ObservationIgnored private var suppressSessionSave = true
    
    // Audio format. Sample rate follows the output device, not a fixed 44.1 kHz.
    private var processingFormat: AVAudioFormat!
    private(set) var outputSampleRate: Double = 48_000

    /// Original user recordings. Resynthesis reads these, not a buffer that was already resampled.
    private var sampleRoot: URL {
        PatternManager.shared.directory.appendingPathComponent("Samples", isDirectory: true)
    }
    private var loadedTracks: Set<Int> = []
    /// Preset on each track. A rate change regenerates these. Nil is filled from the library before synthesis.
    private var trackPresets: [SoundPreset?] = Array(repeating: nil, count: 8)
    private var previewPreset: SoundPreset?
    private var previewCache = PreviewSampleCache()
    /// Bumped when the voice engine is replaced so in-flight synthesis cannot install stale buffers.
    private var sampleInstallEpoch = 0
    var masterVolume: Float = 0.85 {
        didSet {
            let clamped = min(MasterLimiter.ceilingGain, max(0, masterVolume))
            if clamped != masterVolume {
                masterVolume = clamped
                return
            }
            engine.mainMixerNode.outputVolume = masterVolume
            guard !suppressSessionSave else { return }
            SessionStore.noteAudio()
        }
    }
    var limiterEnabled = true {
        didSet {
            limiterNode.bypass = !limiterEnabled
            latencyCache = nil
            guard !suppressSessionSave else { return }
            SessionStore.noteAudio()
        }
    }
    private var configurationObserver: NSObjectProtocol?
    private var configurationTask: Task<Void, Never>?
    private var configurationEpoch = 0
    /// Ignores the notification that `engine.start()` itself can post.
    private var suppressConfigurationUntil = Date.distantPast
    /// Kept across a burst of notifications so the second recovery still knows the step.
    private var heldTransport: (wasPlaying: Bool, step: Int)?
    
    // Visualizer tap
    private var isTapInstalled = false
    
    /// Frees sample buffers the render thread retired. Swaps also drain, but a session with
    /// no further swaps would otherwise hold the old buffers until quit. The timer only runs
    /// after a swap or stop() and ends once a pass finds the retire ring empty, so an idle
    /// app does not wake the main actor every 2 s.
    private var retireDrainTask: Task<Void, Never>?
    static let retireDrainIntervalNanoseconds: UInt64 = 2_000_000_000

    private func startRetireDrain() {
        retireDrainTask?.cancel()
        retireDrainTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.retireDrainIntervalNanoseconds)
                guard !Task.isCancelled, let self else { return }
                let freed = self.voiceEngine?.drainRetired() ?? 0
                if freed == 0 {
                    self.retireDrainTask = nil
                    return
                }
            }
        }
    }

    /// Swaps a track buffer and arms the drain timer for the buffer it retires.
    private func swapVoiceSample(track: Int, samples: [Float]) {
        voiceEngine.swapSample(track: track, samples: samples)
        startRetireDrain()
    }

    private func swapVoiceLayers(track: Int, bank: LayerBank) {
        voiceEngine.swapLayers(track: track, bank: bank)
        startRetireDrain()
    }

    private init() {
        let session = SessionStore.load()
        if let session {
            effectsChain = session.effectsChain
            masterVolume = min(MasterLimiter.ceilingGain, max(0, session.masterVolume))
            limiterEnabled = session.limiterEnabled
            for index in 0..<min(8, session.tracks.count) {
                trackPresets[index] = session.tracks[index].soundPreset
            }
        }
        let library = SoundLibraryManager.shared
        for index in trackPresets.indices where trackPresets[index] == nil {
            trackPresets[index] = library.defaultPreset(forTrackIndex: index)
        }
        // Graph build and start are a few milliseconds. Only sample synthesis leaves the main actor.
        setupAudioEngine()
        // didSet does not run while this object is initializing.
        engine.mainMixerNode.outputVolume = masterVolume
        limiterNode.bypass = !limiterEnabled
        // Synthesis runs at a lower QoS and hops back to the main actor.
        // The main actor must not wait on that work: that was the Hang Risk.
        startBackgroundSynthesis()
        suppressSessionSave = false
    }
    
    // MARK: - Audio Engine Setup
    private func setupAudioEngine() {
        engine.attach(reverbNode)
        engine.attach(delayNode)
        engine.attach(distortionNode)
        engine.attach(eqNode)
        engine.attach(limiterNode)
        engine.attach(compressorNode)
        MasterLimiter.configure(limiterNode)
        configureEQBands()

        distortionNode.loadFactoryPreset(.multiDistortedCubed)
        delayNode.lowPassCutoff = 15000

        installVoiceEngine(sampleRate: hardwareSampleRate())
        let stereoFormat = makeStereoFormat()
        processingFormat = stereoFormat
        connectVoiceChain(format: stereoFormat)
        updateEffects()

        if !startEngineOnce() {
            errorMessage = AudioError.engineSetupFailed.errorDescription
        }
        observeConfigurationChanges()
    }

    /// Output-device changes stop the engine. Notifications arrive in a burst, sometimes
    /// off the main thread, so the rebuild waits 100 ms and then runs on the main actor.
    private func observeConfigurationChanges() {
        guard configurationObserver == nil else { return }
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { _ in
            Task { @MainActor in
                AudioEngineManager.shared.scheduleConfigurationRecovery()
            }
        }
    }

    private func scheduleConfigurationRecovery() {
        guard Date() >= suppressConfigurationUntil else { return }
        configurationEpoch += 1
        let epoch = configurationEpoch
        configurationTask?.cancel()
        configurationTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard !Task.isCancelled, epoch == self.configurationEpoch else { return }
            await self.recoverFromConfigurationChange(epoch: epoch)
        }
    }

    /// Rebuild after `AVAudioEngineConfigurationChange`. Tests call this directly.
    func recoverFromConfigurationChange() async {
        configurationEpoch += 1
        await recoverFromConfigurationChange(epoch: configurationEpoch)
    }

    private func recoverFromConfigurationChange(epoch: Int) async {
        latencyCache = nil
        let fresh = deviceChangeSuspend?() ?? (wasPlaying: false, step: 0)
        if fresh.wasPlaying {
            heldTransport = fresh
        }
        let transport = heldTransport ?? fresh

        removeVisualizerTap()
        if engine.isRunning {
            engine.stop()
        }
        guard epoch == configurationEpoch else { return }

        let previousRate = outputSampleRate
        let newRate = hardwareSampleRate()
        let rateChanged = abs(newRate - previousRate) > 0.5
        AppLog.audio("🔁 AVAudioEngine configuration change at \(newRate) Hz (was \(previousRate))")
        if rateChanged {
            installVoiceEngine(sampleRate: newRate)
        } else {
            outputSampleRate = newRate
        }

        let format = makeStereoFormat()
        processingFormat = format
        disconnectVoiceChain()
        connectVoiceChain(format: format)
        MasterLimiter.configure(limiterNode)
        distortionNode.loadFactoryPreset(.multiDistortedCubed)
        loadedReverbRoom = nil
        appliedCompressor = nil
        appliedEffects = nil
        updateEffects()

        let started = await startEngineRetrying(epoch: epoch)
        guard epoch == configurationEpoch else { return }
        guard started else {
            errorMessage = AudioError.engineSetupFailed.errorDescription
            deviceChangeResume?(voiceEngine, outputSampleRate, transport.step, false)
            heldTransport = nil
            return
        }
        errorMessage = nil

        if rateChanged {
            await resynthesizeInstalledBuffers(sampleRate: newRate)
            guard epoch == configurationEpoch else { return }
        } else if isReady {
            installVisualizerTap()
        }

        deviceChangeResume?(voiceEngine, outputSampleRate, transport.step, transport.wasPlaying)
        heldTransport = nil
        AppLog.audio("🔁 Audio configuration recovered at \(outputSampleRate) Hz")
    }

    private func startEngineRetrying(epoch: Int) async -> Bool {
        if startEngineOnce() { return true }
        try? await Task.sleep(nanoseconds: 300_000_000)
        guard !Task.isCancelled, epoch == configurationEpoch else { return false }
        if startEngineOnce() { return true }
        AppLog.audio("❌ Audio engine restart failed at \(outputSampleRate) Hz")
        return false
    }

    @discardableResult
    private func startEngineOnce() -> Bool {
        suppressConfigurationUntil = Date().addingTimeInterval(0.2)
        engine.prepare()
        do {
            try engine.start()
            AppLog.audio("✅ AVAudioEngine started at \(outputSampleRate) Hz")
            return true
        } catch {
            AppLog.audio("❌ Audio engine start failed: \(error)")
            return false
        }
    }

    private func makeStereoFormat() -> AVAudioFormat {
        AVAudioFormat(standardFormatWithSampleRate: outputSampleRate, channels: 2)!
    }

    private func installVoiceEngine(sampleRate: Double) {
        if voiceEngine != nil {
            let current = voiceEngine.sourceNode
            engine.disconnectNodeOutput(current)
            if engine.attachedNodes.contains(current) {
                engine.detach(current)
            }
        }
        outputSampleRate = sampleRate
        sampleInstallEpoch += 1
        let created = VoiceEngine(sampleRate: sampleRate)
        engine.attach(created.sourceNode)
        voiceEngine = created
        loadedTracks.removeAll()
        isReady = false
        created.setSidechain(effectsChain.sidechain)
        for index in 0..<trackVolumes.count {
            created.setTrackGain(track: index, gain: trackVolumes[index], pan: trackPans[index])
        }
    }

    /// Effects chain: voices -> Distortion -> Delay -> Reverb -> EQ -> Compressor -> Limiter -> MainMixer.
    private func connectVoiceChain(format: AVAudioFormat) {
        ensureAttached(voiceEngine.sourceNode)
        ensureAttached(distortionNode)
        ensureAttached(delayNode)
        ensureAttached(reverbNode)
        ensureAttached(eqNode)
        ensureAttached(limiterNode)
        ensureAttached(compressorNode)
        let chain = routedNodes(EffectsChain.sanitized(effectsChain.order))
        for (from, to) in zip(chain, chain.dropFirst()) {
            engine.connect(from, to: to, format: format)
        }
        connectedOrder = EffectsChain.sanitized(effectsChain.order)
        engine.mainMixerNode.outputVolume = masterVolume
        limiterNode.bypass = !limiterEnabled
    }

    /// Order the graph is wired in now. Nil before the first connect.
    private var connectedOrder: [EffectsChain.EffectSlot]?

    func node(for slot: EffectsChain.EffectSlot) -> AVAudioNode {
        switch slot {
        case .distortion: return distortionNode
        case .delay: return delayNode
        case .reverb: return reverbNode
        case .eq: return eqNode
        case .compressor: return compressorNode
        }
    }

    /// voices -> effects in `order` -> limiter -> main mixer.
    func routedNodes(_ order: [EffectsChain.EffectSlot]) -> [AVAudioNode] {
        [voiceEngine.sourceNode] + order.map(node(for:)) + [limiterNode, engine.mainMixerNode]
    }

    var isEngineRunningForTesting: Bool { engine.isRunning }

    /// Nodes actually connected now, following the graph from the voice source.
    func connectedChainForTesting() -> [AVAudioNode] {
        var result: [AVAudioNode] = [voiceEngine.sourceNode]
        var current: AVAudioNode = voiceEngine.sourceNode
        while result.count < 10,
              let next = engine.outputConnectionPoints(for: current, outputBus: 0).first?.node {
            result.append(next)
            if next === engine.mainMixerNode { break }
            current = next
        }
        return result
    }

    /// Rewires done so far. Test hook.
    private(set) var routingRewireCount = 0
    private var pendingRoutingTask: Task<Void, Never>?
    /// Arrow clicks and drops arrive in bursts; a running graph is rewired once they settle.
    static let routingDebounceNanoseconds: UInt64 = 150_000_000

    /// Order changes rewire at once while the engine is stopped. While it runs they are
    /// debounced (~150 ms), so a burst of arrow presses costs one pause/restart, not one each.
    private func applyRoutingIfNeeded() {
        let order = EffectsChain.sanitized(effectsChain.order)
        guard let connectedOrder, connectedOrder != order, processingFormat != nil else {
            pendingRoutingTask?.cancel()
            pendingRoutingTask = nil
            return
        }
        guard engine.isRunning else {
            flushPendingRouting()
            return
        }
        pendingRoutingTask?.cancel()
        pendingRoutingTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.routingDebounceNanoseconds)
            guard !Task.isCancelled, let self else { return }
            await self.rewireWithMasterFade()
        }
    }

    /// Ramps the master to silence, rewires, restarts, then ramps back, so a running
    /// graph never drops out abruptly mid-hit (the pause itself is the only gap, and it is silent).
    static let routingFadeSteps = 8
    static let routingFadeStepNanoseconds: UInt64 = 2_500_000
    private func rewireWithMasterFade() async {
        guard engine.isRunning else { performRewire(); return }
        let mixer = engine.mainMixerNode
        let target = mixer.outputVolume
        for step in stride(from: Self.routingFadeSteps - 1, through: 0, by: -1) {
            mixer.outputVolume = target * Float(step) / Float(Self.routingFadeSteps)
            try? await Task.sleep(nanoseconds: Self.routingFadeStepNanoseconds)
        }
        // Not flushPendingRouting(): that cancels pendingRoutingTask, which is this task,
        // and every following sleep would then return at once (0 ms ramp = the click).
        performRewire()
        let fadeInStart = ContinuousClock.now
        var completedSteps = 0
        for step in 1...Self.routingFadeSteps {
            do {
                try await Task.sleep(nanoseconds: Self.routingFadeStepNanoseconds)
            } catch {
                break // cancelled (a newer rewire took over): restore the level below
            }
            // A master-volume change during the fade wins over the captured level.
            let level = masterVolume
            mixer.outputVolume = level * Float(step) / Float(Self.routingFadeSteps)
            completedSteps = step
        }
        mixer.outputVolume = masterVolume
        lastRoutingFadeInDuration = ContinuousClock.now - fadeInStart
        lastRoutingFadeInSteps = completedSteps
    }

    /// Wall time and slept steps of the last fade-in after a rewire. Test hooks.
    private(set) var lastRoutingFadeInDuration: Duration?
    private(set) var lastRoutingFadeInSteps = 0

    /// Runs the faded rewire inside pendingRoutingTask, as the debounce does, and waits
    /// for it. Test hook.
    func runFadedRewireForTesting() async {
        pendingRoutingTask?.cancel()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.rewireWithMasterFade()
        }
        pendingRoutingTask = task
        await task.value
    }

    /// Applies a pending order now. Tests call it instead of waiting for the debounce.
    func flushPendingRouting() {
        pendingRoutingTask?.cancel()
        pendingRoutingTask = nil
        performRewire()
    }

    /// The rewire itself, without touching pendingRoutingTask (the fade path runs inside it).
    private func performRewire() {
        let order = EffectsChain.sanitized(effectsChain.order)
        guard let connectedOrder, connectedOrder != order, let format = processingFormat else { return }
        // Disconnecting mid-chain nodes while the IO thread renders can tear the graph,
        // so the engine is paused for the rewire. The sequencer is checkpointed first and
        // re-anchored at the same step afterwards (the device-change path), so no burst of
        // late notes follows the restart.
        let wasRunning = engine.isRunning
        let transport = wasRunning ? (deviceChangeSuspend?() ?? (wasPlaying: false, step: 0)) : (wasPlaying: false, step: 0)
        if wasRunning { engine.pause() }
        for slot in connectedOrder { disconnectOutputIfNeeded(node(for: slot)) }
        disconnectOutputIfNeeded(voiceEngine.sourceNode)
        disconnectOutputIfNeeded(limiterNode)
        let chain = routedNodes(order)
        for (from, to) in zip(chain, chain.dropFirst()) {
            engine.connect(from, to: to, format: format)
        }
        self.connectedOrder = order
        routingRewireCount += 1
        // Flush wet delay/reverb buffers across topology changes so old tails do not burst out.
        delayNode.auAudioUnit.reset()
        reverbNode.auAudioUnit.reset()
        latencyCache = nil
        if wasRunning {
            do { try engine.start() } catch { errorMessage = "Audio restart after re-routing failed: \(error.localizedDescription)" }
            deviceChangeResume?(voiceEngine, outputSampleRate, transport.step, transport.wasPlaying)
        }
    }

    private func disconnectVoiceChain() {
        disconnectOutputIfNeeded(voiceEngine.sourceNode)
        disconnectOutputIfNeeded(reverbNode)
        disconnectOutputIfNeeded(delayNode)
        disconnectOutputIfNeeded(distortionNode)
        disconnectOutputIfNeeded(eqNode)
        disconnectOutputIfNeeded(compressorNode)
        disconnectOutputIfNeeded(limiterNode)
    }

    /// Low shelf 120 Hz, parametric 1 kHz, high shelf 8 kHz, plus 24 Hz sub-rumble / DC high-pass.
    private func configureEQBands() {
        let bands = eqNode.bands
        guard bands.count >= 3 else { return }
        bands[0].filterType = .lowShelf
        bands[0].frequency = 120
        bands[0].bypass = false
        bands[1].filterType = .parametric
        bands[1].frequency = 1_000
        bands[1].bandwidth = 1
        bands[1].bypass = false
        bands[2].filterType = .highShelf
        bands[2].frequency = 8_000
        bands[2].bypass = false
        if bands.count >= 4 {
            bands[3].filterType = .highPass
            bands[3].frequency = 24
            bands[3].bypass = false
        }
    }

    private func applyReverbRoom(_ room: EffectsChain.ReverbRoom) {
        guard loadedReverbRoom != room else { return }
        switch room {
        case .smallRoom: reverbNode.loadFactoryPreset(.smallRoom)
        case .mediumRoom: reverbNode.loadFactoryPreset(.mediumRoom)
        case .largeRoom: reverbNode.loadFactoryPreset(.largeRoom)
        case .mediumHall: reverbNode.loadFactoryPreset(.mediumHall)
        case .largeHall: reverbNode.loadFactoryPreset(.largeHall)
        }
        loadedReverbRoom = room
    }

    private func disconnectOutputIfNeeded(_ node: AVAudioNode) {
        guard engine.attachedNodes.contains(node) else { return }
        guard !engine.outputConnectionPoints(for: node, outputBus: 0).isEmpty else { return }
        engine.disconnectNodeOutput(node)
    }

    private func ensureAttached(_ node: AVAudioNode) {
        if !engine.attachedNodes.contains(node) {
            engine.attach(node)
        }
    }

    private var deviceChangeSuspend: (() -> (wasPlaying: Bool, step: Int))?
    private var deviceChangeResume: ((VoiceEngine, Double, Int, Bool) -> Void)?

    /// The single sequencer that owns the device-change handlers (see `AppSequencer`).
    private(set) var deviceChangeOwner: ObjectIdentifier?

    func setDeviceChangeHandlers(
        owner: AnyObject,
        suspend: @escaping () -> (wasPlaying: Bool, step: Int),
        resume: @escaping (VoiceEngine, Double, Int, Bool) -> Void
    ) {
        deviceChangeOwner = ObjectIdentifier(owner)
        deviceChangeSuspend = suspend
        deviceChangeResume = resume
    }

    var renderedFrames: Int64 { voiceEngine.renderedFrames }

    /// Hardware IO size used as the sequencer lookahead. 512 if the device has not reported one.
    var renderQuantum: Int {
        let frames = Int(engine.outputNode.auAudioUnit.maximumFramesToRender)
        return frames > 0 ? frames : 512
    }

    /// The playhead reads this every 16 ms. `presentationLatency` is a HAL query (1–2 % of the
    /// main thread in Instruments during playback), so the value is reused for 500 ms and
    /// re-read at once when the output rate changes or the configuration is rebuilt.
    var outputLatencyFrames: Int {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        if let cached = latencyCache,
           cached.rate == outputSampleRate,
           now &- cached.at < Self.latencyCacheNanoseconds {
            return cached.frames
        }
        var totalSeconds = engine.outputNode.presentationLatency
        if limiterEnabled { totalSeconds += max(0, limiterNode.auAudioUnit.latency) }
        if effectsChain.compressor.isOn { totalSeconds += max(0, compressorNode.auAudioUnit.latency) }
        if effectsChain.eq.isOn { totalSeconds += max(0, eqNode.auAudioUnit.latency) }
        if effectsChain.distortion.isOn { totalSeconds += max(0, distortionNode.auAudioUnit.latency) }
        if effectsChain.delay.isOn { totalSeconds += max(0, delayNode.auAudioUnit.latency) }
        if effectsChain.reverb.isOn { totalSeconds += max(0, reverbNode.auAudioUnit.latency) }
        let frames = Self.latencyFrames(totalSeconds, sampleRate: outputSampleRate)
        latencyCache = (frames, outputSampleRate, now)
        return frames
    }

    static let latencyCacheNanoseconds: UInt64 = 500_000_000
    @ObservationIgnored private var latencyCache: (frames: Int, rate: Double, at: UInt64)?

    nonisolated static func latencyFrames(_ seconds: TimeInterval, sampleRate: Double) -> Int {
        let frames = (seconds * sampleRate).rounded()
        guard frames.isFinite, frames > 0 else { return 0 }
        return Int(frames)
    }

    func voiceEngineForScheduler() -> VoiceEngine { voiceEngine }

    /// Output-device rate. Falls back only when the device has not reported one yet.
    private func hardwareSampleRate() -> Double {
        let outRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        if outRate.isFinite, outRate > 0 { return outRate }
        let inRate = engine.outputNode.inputFormat(forBus: 0).sampleRate
        if inRate.isFinite, inRate > 0 { return inRate }
        return 48_000
    }
    
    // MARK: - Install Audio Tap for Visualizer
    func installVisualizerTap() {
        guard !isTapInstalled else { return }
        
        let mainMixer = engine.mainMixerNode
        let format = mainMixer.outputFormat(forBus: 0)
        
        // Ensure valid format before installing tap
        guard format.sampleRate > 0, format.channelCount > 0 else {
            AppLog.audio("⚠️ Invalid mixer output format, skipping visualizer tap")
            return
        }
        
        let tap = spectrumAnalyzer.makeTapBlock()
        mainMixer.installTap(onBus: 0, bufferSize: 1024, format: format, block: tap)
        isTapInstalled = true
    }
    
    func removeVisualizerTap() {
        guard isTapInstalled else { return }
        engine.mainMixerNode.removeTap(onBus: 0)
        isTapInstalled = false
    }
    
    // MARK: - Async Sound Generation
    private func startBackgroundSynthesis() {
        isReady = false
        loadingProgress = 0
        loadedTracks.removeAll()
        let sampleRate = outputSampleRate
        let epoch = sampleInstallEpoch
        let presets = trackPresets
        let sampleRoot = self.sampleRoot
        Task.detached(priority: .userInitiated) {
            await withTaskGroup(of: (Int, SoundPreset, [Float]).self) { group in
                for index in presets.indices {
                    guard let preset = presets[index] else { continue }
                    group.addTask {
                        let samples = DrumSynthesizer.samples(
                            for: preset,
                            sampleRate: sampleRate,
                            sampleRoot: sampleRoot
                        )
                        return (index, preset, samples)
                    }
                }
                for await (index, preset, samples) in group {
                    await MainActor.run {
                        let manager = AudioEngineManager.shared
                        guard epoch == manager.sampleInstallEpoch else { return }
                        guard abs(manager.outputSampleRate - sampleRate) < 0.5 else { return }
                        guard manager.trackPresets[index]?.id == preset.id else { return }
                        manager.installGeneratedBuffer(
                            samples,
                            index: index,
                            name: preset.name,
                            sampleRate: sampleRate
                        )
                        if preset.dynamics != nil {
                            let ticket = manager.trackLoadTicket[index]
                            manager.trackLoadTickets.set(index, ticket)
                            manager.scheduleLayerBank(
                                preset,
                                track: index,
                                sampleRate: sampleRate,
                                epoch: epoch,
                                ticket: ticket
                            )
                        }
                    }
                }
            }
        }
    }

    private func installGeneratedBuffer(
        _ samples: [Float],
        index: Int,
        name: String,
        sampleRate: Double
    ) {
        swapVoiceSample(track: index, samples: samples)
        AppLog.audio("✅ Generated [\(index)] \(name): \(samples.count) frames")
        markTrackLoaded(index)
    }

    private func markTrackLoaded(_ index: Int) {
        guard index >= 0, index < 8 else { return }
        loadedTracks.insert(index)
        loadingProgress = Double(loadedTracks.count) / 8.0
        guard loadedTracks.count == 8 else { return }
        isReady = true
        AppLog.audio("🎵 Audio engine ready with \(loadedTracks.count) sounds at \(outputSampleRate) Hz")
        installVisualizerTap()
    }

    /// The eight voices are independent. Build them off the main actor so a rate change
    /// finishes inside the one-second recovery window.
    nonisolated private static func buffersForTracks(
        _ presets: [SoundPreset],
        sampleRate: Double,
        sampleRoot: URL
    ) async -> [[Float]] {
        await withTaskGroup(of: (Int, [Float]).self) { group in
            for index in presets.indices {
                let preset = presets[index]
                group.addTask {
                    let samples = DrumSynthesizer.samples(
                        for: preset,
                        sampleRate: sampleRate,
                        sampleRoot: sampleRoot
                    )
                    return (index, samples)
                }
            }
            var buffers = Array(repeating: [Float](), count: presets.count)
            for await (index, samples) in group {
                buffers[index] = samples
            }
            return buffers
        }
    }

    /// Rebuild the eight track buffers and the preview at `sampleRate`.
    private func resynthesizeInstalledBuffers(sampleRate: Double) async {
        let epoch = sampleInstallEpoch
        isReady = false
        loadingProgress = 0
        loadedTracks.removeAll()
        let library = SoundLibraryManager.shared
        for index in trackPresets.indices where trackPresets[index] == nil {
            trackPresets[index] = library.defaultPreset(forTrackIndex: index)
        }
        let presetIDs = trackPresets.map { $0?.id }
        let presets = trackPresets.compactMap { $0 }
        let preview = previewPreset
        let names = ["kick", "snare", "hihat", "clap", "tom", "ride", "crash", "perc"]
        let started = Date()
        let sampleRoot = self.sampleRoot
        let buffers = await Self.buffersForTracks(presets, sampleRate: sampleRate, sampleRoot: sampleRoot)
        guard epoch == sampleInstallEpoch else { return }
        guard abs(outputSampleRate - sampleRate) < 0.5 else { return }
        for index in 0..<8 {
            guard let preset = trackPresets[index], preset.id == presetIDs[index] else { continue }
            swapVoiceSample(track: index, samples: buffers[index])
            AppLog.audio("✅ Regenerated [\(index)] \(names[index]): \(buffers[index].count) frames at \(sampleRate) Hz")
            loadedTracks.insert(index)
            loadingProgress = Double(loadedTracks.count) / 8.0
            if preset.dynamics != nil {
                let ticket = trackLoadTicket[index]
                trackLoadTickets.set(index, ticket)
                scheduleLayerBank(
                    preset,
                    track: index,
                    sampleRate: sampleRate,
                    epoch: epoch,
                    ticket: ticket
                )
            }
        }
        if let preview {
            let previewSamples = await Task.detached(priority: .userInitiated) {
                DrumSynthesizer.samples(for: preview, sampleRate: sampleRate, sampleRoot: sampleRoot)
            }.value
            guard epoch == sampleInstallEpoch else { return }
            if previewPreset?.id == preview.id {
                swapVoiceSample(track: VoiceEngine.previewTrack, samples: previewSamples)
                if preview.dynamics != nil {
                    scheduleLayerBank(
                        preview,
                        track: VoiceEngine.previewTrack,
                        sampleRate: sampleRate,
                        epoch: previewLoadEpoch,
                        ticket: nil
                    )
                }
            }
        }
        let elapsed = Date().timeIntervalSince(started)
        AppLog.audio("🔁 Resynthesized buffers in \(String(format: "%.3f", elapsed)) s at \(sampleRate) Hz")
        guard loadedTracks.count == 8 else { return }
        isReady = true
        AppLog.audio("🎵 Audio engine ready with \(loadedTracks.count) sounds at \(sampleRate) Hz")
        installVisualizerTap()
    }
    
    // MARK: - Trigger Sound
    func trigger(trackIndex: Int, velocity: Float, chokeGroup: Int? = nil) {
        guard isReady else { return }
        voiceEngine.trigger(
            track: trackIndex,
            velocity: velocity,
            chokeGroup: chokeGroup ?? -1,
            atSample: 0
        )
    }
    
    // MARK: - Effects Control
    /// Follows the transport tempo. A manual delay (`syncBeats == nil`) is left alone,
    /// and this does not write the session in that case.
    func retimeSyncedDelay(bpm: Double) {
        guard effectsChain.delay.syncBeats != nil else { return }
        let before = effectsChain.delay.delayTime
        effectsChain.delay.retime(bpm: bpm)
        // Clamped or same tempo: nothing audible changed, do not touch the nodes.
        guard Self.delayTimeChanged(from: before, to: effectsChain.delay.delayTime) else { return }
        updateEffects()
    }

    /// Below this a delayTime write is inaudible but still steps the AU's delay line.
    static let delayTimeEpsilon: Double = 0.001

    static func delayTimeChanged(from old: Double, to new: Double) -> Bool {
        abs(new - old) > delayTimeEpsilon
    }

    func updateEffects() {
        let chain = effectsChain
        let prev = appliedEffects
        if prev?.sidechain != chain.sidechain {
            voiceEngine?.setSidechain(chain.sidechain)
        }
        applyRoutingIfNeeded()

        var bypassChanged = false

        if prev?.reverb != chain.reverb {
            let turningOn = (prev?.reverb.isOn == false) && chain.reverb.isOn
            if prev?.reverb.isOn != chain.reverb.isOn { bypassChanged = true }
            applyReverbRoom(chain.reverb.room)
            if turningOn { reverbNode.auAudioUnit.reset() }
            reverbNode.bypass = !chain.reverb.isOn
            reverbNode.wetDryMix = EffectMapping.reverbMix(chain.reverb.wetDryMix)
        }

        if prev?.eq != chain.eq {
            if prev?.eq.isOn != chain.eq.isOn { bypassChanged = true }
            eqNode.bypass = !chain.eq.isOn
            let bands = eqNode.bands
            if bands.count >= 3 {
                bands[0].gain = EffectMapping.eqGain(chain.eq.low)
                bands[1].gain = EffectMapping.eqGain(chain.eq.mid)
                bands[2].gain = EffectMapping.eqGain(chain.eq.high)
            }
        }

        if prev?.delay != chain.delay {
            let turningOn = (prev?.delay.isOn == false) && chain.delay.isOn
            if prev?.delay.isOn != chain.delay.isOn { bypassChanged = true }
            if turningOn { delayNode.auAudioUnit.reset() }
            delayNode.bypass = !chain.delay.isOn
            delayNode.wetDryMix = EffectMapping.delayMix(chain.delay.wetDryMix)
            let safeDelayTime = InputValidation.clampFinite(chain.delay.delayTime, 0.001, 2.0, default: 0.25)
            // Re-writing an unchanged delayTime still resets AVAudioUnitDelay's line (click).
            if Self.delayTimeChanged(from: delayNode.delayTime, to: safeDelayTime) {
                delayNode.delayTime = safeDelayTime
            }
            delayNode.feedback = EffectMapping.delayFeedback(chain.delay.feedback)
            delayNode.lowPassCutoff = InputValidation.clampFinite(chain.delay.lowPassCutoff, 10, 20_000, default: 15_000)
        }

        if prev?.distortion != chain.distortion {
            if prev?.distortion.isOn != chain.distortion.isOn { bypassChanged = true }
            distortionNode.bypass = !chain.distortion.isOn
            distortionNode.wetDryMix = EffectMapping.distortionMix(chain.distortion.wetDryMix)
            distortionNode.preGain = EffectMapping.distortionPreGain(chain.distortion.preGain)
        }

        if prev?.compressor.isOn != chain.compressor.isOn {
            bypassChanged = true
            compressorNode.bypass = !chain.compressor.isOn
        }
        if chain.compressor != appliedCompressor {
            BusCompressor.apply(chain.compressor, to: compressorNode)
            appliedCompressor = chain.compressor
        }

        if bypassChanged {
            latencyCache = nil
        }
        let changed = (prev != chain)
        appliedEffects = chain
        guard changed, !suppressSessionSave else { return }
        SessionStore.noteAudio()
    }
    
    func stop() {
        let fade = Int(outputSampleRate * 0.005)
        voiceEngine.stopAll(fadeFrames: fade)
        voiceEngine.drainRetired()
        // Voices fading out now retire their buffers within a few render cycles.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 100_000_000)
            self?.voiceEngine?.drainRetired()
        }
        startRetireDrain()
    }
    
    // MARK: - Per-Track Volume & Pan
    func setTrackVolume(_ volume: Float, trackIndex: Int) {
        guard trackIndex >= 0, trackIndex < trackVolumes.count else { return }
        let clamped = InputValidation.clampFinite(volume, 0, 1, default: trackVolumes[trackIndex])
        guard clamped != trackVolumes[trackIndex] else { return }
        trackVolumes[trackIndex] = clamped
        voiceEngine.setTrackGain(track: trackIndex, gain: clamped, pan: trackPans[trackIndex])
    }
    
    func setTrackPan(_ pan: Float, trackIndex: Int) {
        guard trackIndex >= 0, trackIndex < trackPans.count else { return }
        let clamped = InputValidation.clampFinite(pan, -1, 1, default: trackPans[trackIndex])
        guard clamped != trackPans[trackIndex] else { return }
        trackPans[trackIndex] = clamped
        voiceEngine.setTrackGain(track: trackIndex, gain: trackVolumes[trackIndex], pan: clamped)
    }
    
    // MARK: - Sound Library Preview (plays sound without assigning to a track)
    func previewSound(preset: SoundPreset) {
        previewPreset = preset
        previewLoadEpoch &+= 1
        let previewEpoch = previewLoadEpoch
        let sampleRate = outputSampleRate
        let parameterHash = preset.synthesisHash
        if let cached = previewCache.samples(id: preset.id, parameterHash: parameterHash, sampleRate: sampleRate) {
            playPreview(cached)
            scheduleLayerBank(preset, track: VoiceEngine.previewTrack, sampleRate: sampleRate, epoch: previewEpoch, ticket: nil)
            return
        }
        let epoch = sampleInstallEpoch
        let sampleRoot = self.sampleRoot
        Task.detached(priority: .userInitiated) {
            let samples = DrumSynthesizer.samples(for: preset, sampleRate: sampleRate, sampleRoot: sampleRoot)
            await MainActor.run {
                let manager = AudioEngineManager.shared
                guard epoch == manager.sampleInstallEpoch else { return }
                guard abs(manager.outputSampleRate - sampleRate) < 0.5 else { return }
                manager.previewCache.store(samples, id: preset.id, parameterHash: parameterHash, sampleRate: sampleRate)
                guard manager.previewLoadEpoch == previewEpoch else { return }
                guard manager.previewPreset?.id == preset.id,
                      manager.previewPreset?.synthesisHash == parameterHash else { return }
                manager.playPreview(samples)
            }
            await MainActor.run {
                AudioEngineManager.shared.scheduleLayerBank(
                    preset, track: VoiceEngine.previewTrack, sampleRate: sampleRate, epoch: previewEpoch, ticket: nil
                )
            }
        }
    }

    private func playPreview(_ samples: [Float]) {
        swapVoiceSample(track: VoiceEngine.previewTrack, samples: samples)
        voiceEngine.trigger(track: VoiceEngine.previewTrack, velocity: 0.85, chokeGroup: -1, atSample: 0)
    }

    /// Plays the kit's factory demo on the preview track. The user pattern is not changed.
    func previewKit(_ kit: DrumKit) {
        guard let spec = FactoryPatterns.acoustic().first(where: {
            SoundLibraryManager.factoryID(filename: $0.kitID) == kit.id
        }) else { return }
        let pattern = FactoryPatterns.makePattern(spec)
        previewLoadEpoch &+= 1
        let epoch = previewLoadEpoch
        let sampleRate = outputSampleRate
        Task.detached(priority: .userInitiated) {
            let buffer = KitPreview.mix(pattern: pattern, sampleRate: sampleRate)
            await MainActor.run {
                let manager = AudioEngineManager.shared
                guard manager.previewLoadEpoch == epoch else { return }
                guard abs(manager.outputSampleRate - sampleRate) < 0.5 else { return }
                manager.playPreview(buffer)
            }
        }
    }
    
    // MARK: - Load Sound Preset onto a Track
    /// Latest load request per track (main actor) and its mirror for the builders.
    private(set) var trackLoadTicket = [Int](repeating: 0, count: 9)
    private let trackLoadTickets = LoadTickets(count: 9)

    func loadSound(preset: SoundPreset, forTrack trackIndex: Int) {
        guard trackIndex >= 0, trackIndex < trackPresets.count else { return }
        trackPresets[trackIndex] = preset
        // Knob edits keep the preset id, so the id check alone let an older, slower build
        // overwrite a newer one. Each request gets a ticket; only the latest installs, and a
        // build already superseded before it starts is skipped (less CPU next to the IO thread).
        trackLoadTicket[trackIndex] += 1
        let ticket = trackLoadTicket[trackIndex]
        let tickets = trackLoadTickets
        tickets.set(trackIndex, ticket)
        let sampleRate = outputSampleRate
        let epoch = sampleInstallEpoch
        let sampleRoot = self.sampleRoot
        Task.detached(priority: .utility) {
            guard tickets.get(trackIndex) == ticket else { return }
            let samples = DrumSynthesizer.samples(for: preset, sampleRate: sampleRate, sampleRoot: sampleRoot)
            await MainActor.run {
                let manager = AudioEngineManager.shared
                guard epoch == manager.sampleInstallEpoch else { return }
                guard abs(manager.outputSampleRate - sampleRate) < 0.5 else { return }
                guard manager.trackLoadTicket[trackIndex] == ticket else { return }
                guard manager.trackPresets[trackIndex]?.id == preset.id else { return }
                manager.installTrackBuffer(samples, preset: preset, trackIndex: trackIndex)
            }
            await MainActor.run {
                let manager = AudioEngineManager.shared
                guard epoch == manager.sampleInstallEpoch else { return }
                guard manager.trackLoadTicket[trackIndex] == ticket else { return }
                manager.scheduleLayerBank(
                    preset, track: trackIndex, sampleRate: sampleRate, epoch: epoch, ticket: ticket
                )
            }
        }
    }

    /// Renders the full layer bank after the progressive buffer is already playing.
    private func scheduleLayerBank(
        _ preset: SoundPreset,
        track: Int,
        sampleRate: Double,
        epoch: Int,
        ticket: Int?
    ) {
        guard preset.dynamics != nil else { return }
        let sampleRoot = self.sampleRoot
        let presetID = preset.id
        let tickets = self.trackLoadTickets
        Task.detached(priority: .utility) {
            if let ticket, tickets.get(track) != ticket { return }
            let bank = DrumSynthesizer.layerBank(for: preset, sampleRate: sampleRate, sampleRoot: sampleRoot)
            await MainActor.run {
                let manager = AudioEngineManager.shared
                guard epoch == manager.sampleInstallEpoch || ticket == nil else { return }
                guard abs(manager.outputSampleRate - sampleRate) < 0.5 else { return }
                if track == VoiceEngine.previewTrack {
                    guard manager.previewLoadEpoch == epoch else { return }
                    guard manager.previewPreset?.id == presetID else { return }
                } else if let ticket {
                    guard manager.trackLoadTicket[track] == ticket else { return }
                    guard manager.trackPresets[track]?.id == presetID else { return }
                }
                manager.swapVoiceLayers(track: track, bank: bank)
            }
        }
    }

    private func installTrackBuffer(_ samples: [Float], preset: SoundPreset, trackIndex: Int) {
        swapVoiceSample(track: trackIndex, samples: samples)
        AppLog.audio("🎵 Loaded '\(preset.name)' onto track \(trackIndex)")
        markTrackLoaded(trackIndex)
    }
    
    // MARK: - Master Volume
    func setMasterVolume(_ volume: Float) {
        masterVolume = volume
    }

    func setLimiterEnabled(_ enabled: Bool) {
        limiterEnabled = enabled
    }

    func consumePreLimiterPeak() -> Float {
        voiceEngine.consumePreLimiterPeak()
    }

    /// Combines voice-sum peak and post-FX output peak so Distortion/EQ/Compressor overload also lights CLIP.
    func consumeClipPeak() -> Float {
        let pre = voiceEngine.consumePreLimiterPeak()
        let out = spectrumAnalyzer.consumeOutputPeak()
        if !limiterEnabled {
            return max(pre, out)
        }
        let normalizedPost = masterVolume > 0.05 ? (out / masterVolume) : 0
        return max(pre, normalizedPost)
    }
}

/// Last 16 preview buffers, keyed by preset id and the synthesis hash. A rate change misses.
nonisolated struct PreviewSampleCache {
    private struct Key: Hashable {
        var id: UUID
        var parameterHash: Int
    }

    private var order: [Key] = []
    private var entries: [Key: (sampleRate: Double, samples: [Float])] = [:]
    let limit: Int

    init(limit: Int = 16) {
        self.limit = max(1, limit)
    }

    mutating func store(_ samples: [Float], id: UUID, parameterHash: Int = 0, sampleRate: Double) {
        let key = Key(id: id, parameterHash: parameterHash)
        order.removeAll { $0 == key }
        order.append(key)
        entries[key] = (sampleRate, samples)
        while order.count > limit {
            entries[order.removeFirst()] = nil
        }
    }

    mutating func samples(id: UUID, parameterHash: Int = 0, sampleRate: Double) -> [Float]? {
        let key = Key(id: id, parameterHash: parameterHash)
        guard let entry = entries[key], abs(entry.sampleRate - sampleRate) < 0.5 else { return nil }
        order.removeAll { $0 == key }
        order.append(key)
        return entry.samples
    }

    func contains(id: UUID, parameterHash: Int = 0) -> Bool {
        entries[Key(id: id, parameterHash: parameterHash)] != nil
    }
}


/// Per-track ticket mirror read by detached buffer builders. Off the render thread, so a Mutex is fine.
nonisolated final class LoadTickets: @unchecked Sendable {
    private let slots: Mutex<[Int]>
    init(count: Int) { slots = Mutex([Int](repeating: 0, count: count)) }
    func set(_ index: Int, _ value: Int) {
        slots.withLock { if $0.indices.contains(index) { $0[index] = value } }
    }
    func get(_ index: Int) -> Int {
        slots.withLock { $0.indices.contains(index) ? $0[index] : -1 }
    }
}


/// Unified logging instead of print(). Main-actor / background callers only, never the render block.
nonisolated enum AppLog {
    private static let audioLogger = Logger(subsystem: "Home.DrumMashine-swistUI", category: "audio")
    private static let sequencerLogger = Logger(subsystem: "Home.DrumMashine-swistUI", category: "sequencer")

    static func audio(_ message: String) {
        audioLogger.info("\(message)")
    }

    static func sequencer(_ message: String) {
        sequencerLogger.info("\(message)")
    }
}
