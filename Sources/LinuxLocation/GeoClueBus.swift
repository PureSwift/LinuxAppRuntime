import DBus
import GeoClue2
import LinuxDBus

/// GeoClue 2 on the system bus (`Plan.md` §11), or a fake one in tests:
/// what the location host asks of it, by name. Everything it answers
/// arrives on the main loop.
public protocol GeoClueBus: AnyObject {

    /// A client of the app's own (`Manager.CreateClient`).
    func createClient(reply: @escaping (Result<String, BusError>) -> Void)

    /// The process's one client (`Manager.GetClient`), for a GeoClue
    /// before 2.5, which has no `CreateClient`.
    func getClient(reply: @escaping (Result<String, BusError>) -> Void)

    /// Deletes a client `createClient` made.
    func deleteClient(_ client: String)

    /// Sets one of a client's properties.
    func set(_ client: String, _ setting: GeoClue.Setting, reply: @escaping (Result<Void, BusError>) -> Void)

    func start(_ client: String, reply: @escaping (Result<Void, BusError>) -> Void)

    func stop(_ client: String, reply: @escaping (Result<Void, BusError>) -> Void)

    /// A `Location` object's properties.
    func location(_ path: String, reply: @escaping (Result<[String: DBusMessageArgument], BusError>) -> Void)

    /// The manager's `AvailableAccuracyLevel`: `none` when GeoClue has no
    /// source.
    func availableAccuracy(reply: @escaping (Result<UInt32, BusError>) -> Void)

    /// Calls `handler` with the path of each `Location` a client's
    /// `LocationUpdated` names.
    func subscribeToLocations(_ client: String, _ handler: @escaping (String) -> Void) -> BusSubscription

    func unsubscribe(_ subscription: BusSubscription)
}

/// GeoClue's values. Its names are PureSwift/DBus's generated `GeoClue2`
/// client's.
public enum GeoClue {

    /// `GClueAccuracyLevel`.
    public enum Accuracy: UInt32, Sendable {
        case none = 0
        case country = 1
        case city = 4
        case neighborhood = 5
        case street = 6
        case exact = 8
    }

    /// A client's writable properties.
    public enum Setting: Equatable, Sendable {
        case desktopID(String)
        case accuracy(Accuracy)
        /// In meters.
        case distanceThreshold(UInt32)
        /// In seconds.
        case timeThreshold(UInt32)

        /// The property's name.
        public var name: String {
            switch self {
            case .desktopID: "DesktopId"
            case .accuracy: "RequestedAccuracyLevel"
            case .distanceThreshold: "DistanceThreshold"
            case .timeThreshold: "TimeThreshold"
            }
        }
    }

    /// The altitude of a location without one (`-G_MAXDOUBLE`).
    public static let unknownAltitude = -Double.greatestFiniteMagnitude
}

/// GeoClue on the system bus, through PureSwift/DBus's generated
/// `GeoClue2` client on LinuxDBus's connection: nothing waits for it.
public final class SystemGeoClue: GeoClueBus {

    static let service = "org.freedesktop.GeoClue2"

    static let client = "org.freedesktop.GeoClue2.Client"

    private let bus: Bus

    public init(bus: Bus = .system) {
        self.bus = bus
    }

    public func createClient(reply: @escaping (Result<String, BusError>) -> Void) {
        bus.perform({ try await GeoClue2.Manager(connection: $0).createClient().rawValue }, reply: reply)
    }

    public func getClient(reply: @escaping (Result<String, BusError>) -> Void) {
        bus.perform({ try await GeoClue2.Manager(connection: $0).getClient().rawValue }, reply: reply)
    }

    public func deleteClient(_ client: String) {
        guard let path = DBusObjectPath(rawValue: client) else { return }
        bus.perform({ try await GeoClue2.Manager(connection: $0).deleteClient(client: path) }) { _ in }
    }

    public func set(_ client: String, _ setting: GeoClue.Setting, reply: @escaping (Result<Void, BusError>) -> Void) {
        bus.perform({ connection in
            let geoClue = try GeoClue2.Client(connection: connection, path: client)
            switch setting {
            case .desktopID(let id): try await geoClue.setDesktopId(id)
            case .accuracy(let accuracy): try await geoClue.setRequestedAccuracyLevel(accuracy.rawValue)
            case .distanceThreshold(let meters): try await geoClue.setDistanceThreshold(meters)
            case .timeThreshold(let seconds): try await geoClue.setTimeThreshold(seconds)
            }
        }, reply: reply)
    }

    public func start(_ client: String, reply: @escaping (Result<Void, BusError>) -> Void) {
        bus.perform({ try await GeoClue2.Client(connection: $0, path: client).start() }, reply: reply)
    }

    public func stop(_ client: String, reply: @escaping (Result<Void, BusError>) -> Void) {
        bus.perform({ try await GeoClue2.Client(connection: $0, path: client).stop() }, reply: reply)
    }

    public func location(_ path: String, reply: @escaping (Result<[String: DBusMessageArgument], BusError>) -> Void) {
        // One `GetAll`, not a call for each property.
        bus.perform({ try await GeoClue2.Location(connection: $0, path: path).properties() }, reply: reply)
    }

    public func availableAccuracy(reply: @escaping (Result<UInt32, BusError>) -> Void) {
        bus.perform({ try await GeoClue2.Manager(connection: $0).availableAccuracyLevel }, reply: reply)
    }

    /// A match rule on LinuxDBus's bus, which adds it again if the
    /// connection is made again.
    public func subscribeToLocations(_ client: String, _ handler: @escaping (String) -> Void) -> BusSubscription {
        bus.subscribe(MatchRule(sender: Self.service, path: client, interface: Self.client, member: "LocationUpdated")) { signal in
            // (o old, o new)
            guard signal.body.count >= 2, let new = signal.body[1].text, new != "/" else { return }
            handler(new)
        }
    }

    public func unsubscribe(_ subscription: BusSubscription) {
        bus.unsubscribe(subscription)
    }
}
