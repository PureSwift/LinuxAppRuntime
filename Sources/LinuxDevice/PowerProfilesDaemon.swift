import DBus
import LinuxDBus
import PowerProfiles

/// power-profiles-daemon on the system bus (`Plan.md` §10), or a fake one
/// in tests: its active profile, which is `power-saver` in low power mode.
/// Everything it answers arrives on the main loop.
public protocol PowerProfilesBus: AnyObject {

    /// `ActiveProfile`: `power-saver`, `balanced` or `performance`.
    func activeProfile(reply: @escaping (Result<String, BusError>) -> Void)

    /// Calls `handler` with each new `ActiveProfile`.
    func subscribeToActiveProfile(_ handler: @escaping (String) -> Void) -> BusSubscription

    func unsubscribe(_ subscription: BusSubscription)
}

/// power-profiles-daemon's values.
public enum PowerProfilesDaemon {

    static let service = "org.freedesktop.UPower.PowerProfiles"

    static let path = "/org/freedesktop/UPower/PowerProfiles"

    static let interface = "org.freedesktop.UPower.PowerProfiles"

    /// The profile that is low power mode.
    public static let powerSaver = "power-saver"
}

/// power-profiles-daemon on the system bus, through PureSwift/DBus's
/// generated `PowerProfiles` client on LinuxDBus's connection: nothing
/// waits for it.
public final class SystemPowerProfiles: PowerProfilesBus {

    private let bus: Bus

    public init(bus: Bus = .system) {
        self.bus = bus
    }

    public func activeProfile(reply: @escaping (Result<String, BusError>) -> Void) {
        bus.perform({ try await PowerProfiles(connection: $0).activeProfile }, reply: reply)
    }

    /// A match rule on LinuxDBus's bus, which adds it again if the
    /// connection is made again.
    public func subscribeToActiveProfile(_ handler: @escaping (String) -> Void) -> BusSubscription {
        let rule = MatchRule(sender: PowerProfilesDaemon.service, path: PowerProfilesDaemon.path,
                             interface: "org.freedesktop.DBus.Properties", member: "PropertiesChanged",
                             arg0: PowerProfilesDaemon.interface)
        return bus.subscribe(rule) { signal in
            guard signal.body.count > 1, let profile = signal.body[1].entries["ActiveProfile"]?.text else { return }
            handler(profile)
        }
    }

    public func unsubscribe(_ subscription: BusSubscription) {
        bus.unsubscribe(subscription)
    }
}
