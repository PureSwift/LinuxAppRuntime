import DBus
import DynamicDevice
import LinuxDBus
import LinuxHost
import SensorProxy

/// iio-sensor-proxy on the system bus (`Plan.md` §10), or a fake one in
/// tests: what the device host asks of it, by name. Everything it answers
/// arrives on the main loop.
public protocol SensorProxyBus: AnyObject {

    /// Claims a sensor, which the proxy then keeps reading.
    func claim(_ sensor: IIOSensorProxy.Sensor, reply: @escaping (Result<Void, BusError>) -> Void)

    /// Releases a sensor `claim` claimed.
    func release(_ sensor: IIOSensorProxy.Sensor, reply: @escaping (Result<Void, BusError>) -> Void)

    /// Every property.
    func properties(reply: @escaping (Result<[String: DBusMessageArgument], BusError>) -> Void)

    /// Calls `handler` with the properties each `PropertiesChanged` signal
    /// changes.
    func subscribeToChanges(_ handler: @escaping ([String: DBusMessageArgument]) -> Void) -> BusSubscription

    func unsubscribe(_ subscription: BusSubscription)
}

/// iio-sensor-proxy's values. Its names are PureSwift/DBus's generated
/// `SensorProxy` client's; this isn't called that, so that the client's
/// name still reaches it here.
public enum IIOSensorProxy {

    static let service = "net.hadess.SensorProxy"

    static let path = "/net/hadess/SensorProxy"

    static let interface = "net.hadess.SensorProxy"

    /// The sensors the device host claims.
    public enum Sensor: Sendable {
        case accelerometer
        case proximity

        /// Its name in the proxy's methods: `ClaimProximity`.
        public var name: String {
            switch self {
            case .accelerometer: "Accelerometer"
            case .proximity: "Proximity"
            }
        }

        /// The property that says whether there is one.
        public var has: String {
            "Has" + name
        }
    }

    /// `AccelerometerOrientation`: which edge of the device is up, from its
    /// natural orientation, `normal`. `left-up` has the top to the right.
    public static func orientation(_ name: String) -> DeviceOrientation {
        switch name {
        case "normal": .portrait
        case "bottom-up": .portraitUpsideDown
        case "left-up": .landscapeRight
        case "right-up": .landscapeLeft
        default: .unknown
        }
    }
}

/// iio-sensor-proxy on the system bus, through PureSwift/DBus's generated
/// `SensorProxy` client on LinuxDBus's connection: nothing waits for it.
public final class SystemSensorProxy: SensorProxyBus {

    private let bus: Bus

    public init(bus: Bus = .system) {
        self.bus = bus
    }

    public func claim(_ sensor: IIOSensorProxy.Sensor, reply: @escaping (Result<Void, BusError>) -> Void) {
        bus.perform({ connection in
            let proxy = try SensorProxy(connection: connection)
            switch sensor {
            case .accelerometer: try await proxy.claimAccelerometer()
            case .proximity: try await proxy.claimProximity()
            }
        }, reply: reply)
    }

    public func release(_ sensor: IIOSensorProxy.Sensor, reply: @escaping (Result<Void, BusError>) -> Void) {
        bus.perform({ connection in
            let proxy = try SensorProxy(connection: connection)
            switch sensor {
            case .accelerometer: try await proxy.releaseAccelerometer()
            case .proximity: try await proxy.releaseProximity()
            }
        }, reply: reply)
    }

    public func properties(reply: @escaping (Result<[String: DBusMessageArgument], BusError>) -> Void) {
        // One `GetAll`, not a call for each property.
        bus.perform({ try await SensorProxy(connection: $0).properties() }, reply: reply)
    }

    /// A match rule on LinuxDBus's bus, which adds it again if the
    /// connection is made again.
    public func subscribeToChanges(_ handler: @escaping ([String: DBusMessageArgument]) -> Void) -> BusSubscription {
        let rule = MatchRule(sender: IIOSensorProxy.service, path: IIOSensorProxy.path, interface: "org.freedesktop.DBus.Properties",
                             member: "PropertiesChanged", arg0: IIOSensorProxy.interface)
        return bus.subscribe(rule) { signal in
            guard signal.body.count > 1 else { return }
            handler(signal.body[1].entries)
        }
    }

    public func unsubscribe(_ subscription: BusSubscription) {
        bus.unsubscribe(subscription)
    }
}
