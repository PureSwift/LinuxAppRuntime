import LinuxDBus
import LinuxHost
@testable import LinuxLocation

/// Plays iio-sensor-proxy's compass: answers on the main loop, as the bus
/// does, and records the methods called.
final class FakeCompass: CompassBus {

    var state: CompassState

    /// Fails every call, as the bus does without the proxy.
    var error: BusError?

    private(set) var calls: [String] = []

    /// How many times it was asked for its state.
    private(set) var asked = 0

    private var handlers: [UInt64: (CompassChange) -> Void] = [:]

    private var next: UInt64 = 0

    init(hasCompass: Bool = true, heading: Double = 0) {
        state = CompassState(hasCompass: hasCompass, heading: heading)
    }

    /// No proxy on the bus.
    static func missing() -> FakeCompass {
        let compass = FakeCompass(hasCompass: false)
        compass.error = BusError(name: "org.freedesktop.DBus.Error.ServiceUnknown")
        return compass
    }

    var subscribers: Int { handlers.count }

    func state(reply: @escaping (Result<CompassState, BusError>) -> Void) {
        asked += 1
        let answer: Result<CompassState, BusError> = error.map { .failure($0) } ?? .success(state)
        MainLoop.shared.post { reply(answer) }
    }

    func claim(reply: @escaping (Result<Void, BusError>) -> Void) {
        call("ClaimCompass", reply: reply)
    }

    func release(reply: @escaping (Result<Void, BusError>) -> Void) {
        call("ReleaseCompass", reply: reply)
    }

    private func call(_ method: String, reply: @escaping (Result<Void, BusError>) -> Void) {
        calls.append(method)
        let answer: Result<Void, BusError> = error.map { .failure($0) } ?? .success(())
        MainLoop.shared.post { reply(answer) }
    }

    func subscribeToChanges(_ handler: @escaping (CompassChange) -> Void) -> BusSubscription {
        next += 1
        handlers[next] = handler
        return BusSubscription(id: next)
    }

    func unsubscribe(_ subscription: BusSubscription) {
        handlers[subscription.id] = nil
    }

    /// The compass's properties change.
    func change(_ change: CompassChange) {
        if let hasCompass = change.hasCompass {
            state.hasCompass = hasCompass
        }
        if let heading = change.heading {
            state.heading = heading
        }
        MainLoop.shared.post { [handlers] in
            for id in handlers.keys.sorted() {
                handlers[id]?(change)
            }
        }
    }
}
