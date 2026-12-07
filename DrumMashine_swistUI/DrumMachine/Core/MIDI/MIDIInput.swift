import CoreMIDI
import Foundation
import Synchronization

/// Lit for 150 ms after a Note On. The MIDI thread writes it; the transport reads it.
/// `mark()` reports whether the lamp must be woken, so the MIDI thread hops to the main actor
/// at most once per lit period, and nothing polls while no notes arrive.
nonisolated final class MIDIActivity: @unchecked Sendable {
    static let litNanoseconds: UInt64 = 150_000_000

    private let nanos = Atomic<UInt64>(0)
    /// True while a wake-up is pending or the lamp is lit. Cleared only by `rearm()`.
    private let woken = Atomic<Bool>(false)

    /// Returns true when the caller must wake the lamp (first note after it went dark).
    @discardableResult
    func mark(at now: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) -> Bool {
        nanos.store(now, ordering: .releasing)
        return !woken.exchange(true, ordering: .acquiringAndReleasing)
    }

    func isLit(at now: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) -> Bool {
        remainingLit(at: now) > 0
    }

    /// Nanoseconds until the lamp goes dark, 0 when it is already dark.
    func remainingLit(at now: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) -> UInt64 {
        let stamp = nanos.load(ordering: .acquiring)
        guard stamp > 0 else { return 0 }
        let elapsed = now &- stamp
        return elapsed < Self.litNanoseconds ? Self.litNanoseconds - elapsed : 0
    }

    /// Lets the next `mark()` wake the lamp again.
    func rearm() {
        woken.store(false, ordering: .releasing)
    }
}

/// Main-actor state for the transport's MIDI dot. Replaces a 20 Hz `TimelineView`, which kept the
/// whole window's layout running at display rate while idle (~38 % CPU in Instruments).
/// Wakes on the first note, sleeps until the lamp should go dark, then stops.
@Observable
final class MIDIActivityLamp {
    private(set) var isLit = false
    @ObservationIgnored private let activity: MIDIActivity
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let sleep: @Sendable (UInt64) async -> Void

    init(
        activity: MIDIActivity,
        sleep: @escaping @Sendable (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }
    ) {
        self.activity = activity
        self.sleep = sleep
    }

    var isRunning: Bool { task != nil }

    func wake() {
        if !isLit { isLit = true }
        guard task == nil else { return }
        task = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                let remaining = self.activity.remainingLit()
                if remaining > 0 {
                    await self.sleep(remaining)
                    continue
                }
                // Re-arm first, then re-check: a note that lands in between either shows up
                // here or wakes a fresh task after this one ends.
                self.activity.rearm()
                if self.activity.remainingLit() > 0 { continue }
                self.isLit = false
                self.task = nil
                return
            }
        }
    }
}

/// Route copied from the main actor. The callback only reads this box.
nonisolated final class MIDIRouteBox: @unchecked Sendable {
    struct State: Sendable {
        var map = MIDIMap.gm
        var sensitivity = VelocitySensitivity.medium
        var chokes = [Int](repeating: -1, count: 9)
        var cc4: Int?
    }

    private let state = Mutex(State())

    func update(map: MIDIMap, sensitivity: VelocitySensitivity, chokes: [Int]) {
        state.withLock {
            $0.map = map
            $0.sensitivity = sensitivity
            $0.chokes = chokes
        }
    }

    func choke(track: Int) -> Int {
        state.withLock { $0.chokes.indices.contains(track) ? $0.chokes[track] : -1 }
    }

    func consume(events: [MIDIEvent]) -> [MIDIHit] {
        state.withLock { route in
            var hits: [MIDIHit] = []
            for event in events {
                if case .controlChange(_, 4, let value) = event {
                    route.cc4 = value
                    continue
                }
                if let hit = MIDIResolver.hit(
                    event: event,
                    cc4: route.cc4,
                    map: route.map,
                    sensitivity: route.sensitivity
                ) {
                    hits.append(hit)
                }
            }
            return hits
        }
    }

    /// Parses one packet buffer and invokes `onHit` with `(hit, chokeGroup)` without heap allocation.
    func consumePacket(
        bytes: UnsafeBufferPointer<UInt8>,
        onHit: (MIDIHit, Int) -> Void
    ) {
        state.withLock { route in
            MIDIPacketParser.parse(bytes: bytes) { event in
                if case .controlChange(_, 4, let value) = event {
                    route.cc4 = value
                    return
                }
                if let hit = MIDIResolver.hit(
                    event: event,
                    cc4: route.cc4,
                    map: route.map,
                    sensitivity: route.sensitivity
                ) {
                    let choke = route.chokes.indices.contains(hit.track) ? route.chokes[hit.track] : -1
                    onHit(hit, choke)
                }
            }
        }
    }
}

/// CoreMIDI input. The callback writes the `.midi` lane only, never `.control`.
/// A sandbox without a device, or a failed client, leaves `lastError` and does not add entitlements.
nonisolated final class MIDIInput: @unchecked Sendable {
    private struct LifecycleState: Sendable {
        var client = MIDIClientRef()
        var port = MIDIPortRef()
        var started = false
        var lastError: String?
    }

    let activity = MIDIActivity()
    let route = MIDIRouteBox()
    private let lifecycle = Mutex(LifecycleState())
    private let engineBox = Mutex<VoiceEngine?>(nil)
    private let recordHandler = Mutex<(@Sendable (MIDIHit) -> Void)?>(nil)

    var lastError: String? {
        lifecycle.withLock { $0.lastError }
    }

    var onRecord: (@Sendable (MIDIHit) -> Void)? {
        get { recordHandler.withLock { $0 } }
        set { recordHandler.withLock { $0 = newValue } }
    }

    deinit {
        let (port, client) = lifecycle.withLock { state -> (MIDIPortRef, MIDIClientRef) in
            let p = state.port
            let c = state.client
            state.port = 0
            state.client = 0
            return (p, c)
        }
        if port != 0 { MIDIPortDispose(port) }
        if client != 0 { MIDIClientDispose(client) }
    }

    func attach(_ engine: VoiceEngine) {
        engineBox.withLock { $0 = engine }
    }

    func start() {
        let shouldStart = lifecycle.withLock { state -> Bool in
            if state.started { return false }
            state.started = true
            return true
        }
        guard shouldStart else { return }

        var newClient = MIDIClientRef()
        let status = MIDIClientCreateWithBlock("DrumMashine" as CFString, &newClient) { [weak self] _ in
            self?.connectSources()
        }
        guard status == noErr else {
            lifecycle.withLock { $0.lastError = "MIDIClientCreateWithBlock \(status)" }
            return
        }
        var newPort = MIDIPortRef()
        let portStatus = MIDIInputPortCreateWithBlock(newClient, "In" as CFString, &newPort) { [weak self] packetList, _ in
            self?.receive(packetList)
        }
        guard portStatus == noErr else {
            MIDIClientDispose(newClient)
            lifecycle.withLock { $0.lastError = "MIDIInputPortCreateWithBlock \(portStatus)" }
            return
        }
        lifecycle.withLock {
            $0.client = newClient
            $0.port = newPort
        }
        connectSources()
    }

    private func connectSources() {
        let currentPort = lifecycle.withLock { $0.port }
        guard currentPort != 0 else { return }
        let count = MIDIGetNumberOfSources()
        for index in 0..<count {
            let source = MIDIGetSource(index)
            MIDIPortConnectSource(currentPort, source, nil)
        }
    }

    /// Traverses `MIDIPacketList` in place via `unsafeSequence()` — never copies `MIDIPacket` onto the stack.
    func receive(_ packetList: UnsafePointer<MIDIPacketList>) {
        let engine = engineBox.withLock { $0 }
        let record = recordHandler.withLock { $0 }
        guard let dataOffset = MemoryLayout<MIDIPacket>.offset(of: \.data) else { return }
        var sawHit = false
        for packetPtr in packetList.unsafeSequence() {
            let count = Int(packetPtr.pointee.length)
            guard count > 0, count <= 65_536 else { continue }
            let dataPtr = UnsafeRawPointer(packetPtr)
                .advanced(by: dataOffset)
                .assumingMemoryBound(to: UInt8.self)
            let buffer = UnsafeBufferPointer(start: dataPtr, count: count)
            route.consumePacket(bytes: buffer) { hit, choke in
                sawHit = true
                if let engine {
                    engine.trigger(
                        track: hit.track,
                        velocity: hit.velocity,
                        chokeGroup: choke,
                        atSample: 0,
                        generation: nil,
                        lane: .midi,
                        articulation: hit.articulation
                    )
                }
                record?(hit)
            }
        }
        if sawHit, engine != nil, activity.mark() {
            Task { @MainActor in MIDIHub.lamp.wake() }
        }
    }
}

/// One shared client for the app. Unit tests do not call `start`.
enum MIDIHub {
    nonisolated static let shared = MIDIInput()
    static let lamp = MIDIActivityLamp(activity: shared.activity)
}
