import DBus
import DynamicLocation
import Foundation
import LinuxDBus
import LinuxHost
import SensorProxy

/// iio-sensor-proxy's compass on the system bus (`Plan.md` §11), or a fake
/// one in tests: `net.hadess.SensorProxy.Compass` at
/// `/net/hadess/SensorProxy/Compass`. Everything it answers arrives on the
/// main loop.
public protocol CompassBus: AnyObject {

    /// Whether there's a compass, and its heading.
    func state(reply: @escaping (Result<CompassState, BusError>) -> Void)

    /// Claims the compass, which the proxy then keeps reading.
    func claim(reply: @escaping (Result<Void, BusError>) -> Void)

    func release(reply: @escaping (Result<Void, BusError>) -> Void)

    /// Calls `handler` with what each `PropertiesChanged` signal changes.
    func subscribeToChanges(_ handler: @escaping (CompassChange) -> Void) -> BusSubscription

    func unsubscribe(_ subscription: BusSubscription)
}

/// The compass's properties.
public struct CompassState: Equatable, Sendable {

    /// `HasCompass`.
    public var hasCompass: Bool

    /// `CompassHeading`: degrees clockwise from magnetic north.
    public var heading: Double

    public init(hasCompass: Bool, heading: Double) {
        self.hasCompass = hasCompass
        self.heading = heading
    }
}

/// What a `PropertiesChanged` signal changes: `nil` for what it leaves.
public struct CompassChange: Equatable, Sendable {

    public var hasCompass: Bool?

    public var heading: Double?

    public init(hasCompass: Bool? = nil, heading: Double? = nil) {
        self.hasCompass = hasCompass
        self.heading = heading
    }
}

/// iio-sensor-proxy's compass on the system bus, through PureSwift/DBus's
/// generated `SensorProxy.Compass` client on LinuxDBus's connection:
/// nothing waits for it.
public final class SystemCompass: CompassBus {

    static let service = "net.hadess.SensorProxy"

    static let path = "/net/hadess/SensorProxy/Compass"

    static let interface = "net.hadess.SensorProxy.Compass"

    private let bus: Bus

    public init(bus: Bus = .system) {
        self.bus = bus
    }

    public func state(reply: @escaping (Result<CompassState, BusError>) -> Void) {
        // One `GetAll`, not a call for each property.
        bus.perform({ connection in
            let properties = try await SensorProxy.Compass(connection: connection).properties()
            return CompassState(hasCompass: properties["HasCompass"]?.flag ?? false,
                                heading: properties["CompassHeading"]?.doubleValue ?? -1)
        }, reply: reply)
    }

    public func claim(reply: @escaping (Result<Void, BusError>) -> Void) {
        bus.perform({ try await SensorProxy.Compass(connection: $0).claimCompass() }, reply: reply)
    }

    public func release(reply: @escaping (Result<Void, BusError>) -> Void) {
        bus.perform({ try await SensorProxy.Compass(connection: $0).releaseCompass() }, reply: reply)
    }

    /// A match rule on LinuxDBus's bus, which adds it again if the
    /// connection is made again.
    public func subscribeToChanges(_ handler: @escaping (CompassChange) -> Void) -> BusSubscription {
        let rule = MatchRule(sender: Self.service, path: Self.path, interface: "org.freedesktop.DBus.Properties",
                             member: "PropertiesChanged", arg0: Self.interface)
        return bus.subscribe(rule) { signal in
            guard signal.body.count > 1 else { return }
            let changed = signal.body[1].entries
            handler(CompassChange(hasCompass: changed["HasCompass"]?.flag, heading: changed["CompassHeading"]?.doubleValue))
        }
    }

    public func unsubscribe(_ subscription: BusSubscription) {
        bus.unsubscribe(subscription)
    }
}

/// The process's one compass, which every manager updating its heading
/// shares: claimed while one wants it, and released after. Main loop only.
final class LinuxCompass {

    /// iio-sensor-proxy's compass; replaceable for tests.
    nonisolated(unsafe) static var bus: any CompassBus = SystemCompass()

    nonisolated(unsafe) static var shared = LinuxCompass()

    /// Whether there's a compass: `nil` until the proxy has said.
    private(set) var available: Bool?

    private var checking = false

    /// The managers updating their heading.
    private var watchers: [ObjectIdentifier: Watcher] = [:]

    private struct Watcher {
        weak var manager: LinuxLocationManager?
    }

    private var claimed = false

    private var changes: BusSubscription?

    /// Asks the proxy whether there's a compass, if nobody has yet.
    func check() {
        guard available == nil, !checking else { return }
        checking = true
        Self.bus.state { [weak self] result in
            guard let self else { return }
            self.checking = false
            switch result {
            case .success(let state):
                self.available = state.hasCompass
            case .failure(let error):
                Self.log(error)
                self.available = false
            }
        }
    }

    /// Starts `manager`'s headings: the first claims the compass, and has
    /// its heading once it's claimed; each hears of every change after.
    /// Without a compass, it fails with `headingFailure`.
    func add(_ manager: LinuxLocationManager) {
        let first = watchers.isEmpty
        watchers[ObjectIdentifier(manager)] = Watcher(manager: manager)
        guard first else { return }
        let bus = Self.bus
        changes = bus.subscribeToChanges { [weak self] change in
            self?.changed(change)
        }
        bus.state { [weak self] result in
            guard let self, !self.watchers.isEmpty, !self.claimed else { return }
            guard case .success(let state) = result, state.hasCompass else {
                if case .failure(let error) = result {
                    Self.log(error)
                }
                self.available = false
                self.failAll()
                return
            }
            self.available = true
            bus.claim { [weak self] result in
                guard let self else { return }
                if case .failure(let error) = result {
                    Self.log(error)
                    self.failAll()
                    return
                }
                guard !self.watchers.isEmpty else {
                    self.release()
                    return
                }
                self.claimed = true
                // What it reads now it's claimed.
                bus.state { [weak self] result in
                    guard let self, self.claimed, case .success(let state) = result else { return }
                    self.deliver(state.heading)
                }
            }
        }
    }

    /// Stops `manager`'s headings, releasing the compass after the last.
    func remove(_ manager: LinuxLocationManager) {
        guard watchers.removeValue(forKey: ObjectIdentifier(manager)) != nil else { return }
        stopIfIdle()
    }

    private func changed(_ change: CompassChange) {
        if let hasCompass = change.hasCompass {
            available = hasCompass
            if !hasCompass {
                failAll()
                return
            }
        }
        if claimed, let heading = change.heading {
            deliver(heading)
        }
    }

    /// Hands a heading to every manager; the proxy's own placeholder, out
    /// of range, isn't one.
    private func deliver(_ degrees: Double) {
        guard degrees >= 0, degrees < 360 else { return }
        let heading = LinuxHeading(magneticHeading: degrees, milliseconds: Int64(Date().timeIntervalSince1970 * 1000))
        for watcher in watchers.values {
            watcher.manager?.headingUpdated(heading)
        }
    }

    /// Fails every manager's headings, and stops.
    private func failAll() {
        let managers = watchers.values.compactMap(\.manager)
        watchers = [:]
        stopIfIdle()
        for manager in managers {
            manager.fail(.headingFailure)
        }
    }

    private func stopIfIdle() {
        guard watchers.isEmpty else { return }
        if let changes {
            Self.bus.unsubscribe(changes)
            self.changes = nil
        }
        if claimed {
            claimed = false
            release()
        }
    }

    private func release() {
        Self.bus.release { result in
            if case .failure(let error) = result {
                HostLog.error("location: iio-sensor-proxy: ReleaseCompass: \(error)")
            }
        }
    }

    private static func log(_ error: BusError) {
        if !error.isServiceMissing {
            HostLog.error("location: iio-sensor-proxy: \(error)")
        }
    }
}
