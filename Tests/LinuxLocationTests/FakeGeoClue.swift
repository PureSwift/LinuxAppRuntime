import DBus
import LinuxDBus
import LinuxHost
@testable import LinuxLocation

/// Plays GeoClue 2: a manager that makes clients, clients that take their
/// properties and start and stop, an agent that allows or refuses, and
/// locations on demand. Replies come on the next turn of the main loop, as
/// the system bus's do.
final class FakeGeoClue: GeoClueBus {

    struct Call: Equatable, CustomStringConvertible {
        var path: String
        var method: String
        var arguments: [DBusMessageArgument]

        var description: String {
            ([method] + arguments.map { $0.text ?? $0.int64Value.map(String.init) ?? "\($0)" }).joined(separator: " ")
        }
    }

    /// Whether GeoClue is on the bus.
    var available = true

    /// What the agent answers `Start` with, if it refuses.
    var refusal: BusError?

    /// `AvailableAccuracyLevel`.
    var availableAccuracy: UInt32 = GeoClue.Accuracy.exact.rawValue

    /// GeoClue 2.5 and later: `CreateClient`; before, only `GetClient`.
    var hasCreateClient = true

    /// GeoClue 2.4.4 and later.
    var hasTimeThreshold = true

    private(set) var calls: [Call] = []

    /// Each client's properties.
    private(set) var clients: [String: [String: DBusMessageArgument]] = [:]

    private(set) var active: Set<String> = []

    private(set) var locations: [String: [String: DBusMessageArgument]] = [:]

    private var subscribers: [UInt64: (path: String, handler: (String) -> Void)] = [:]

    private var nextClient = 0

    private var nextLocation = 0

    private var nextSubscriber: UInt64 = 0

    static let missing = BusError(name: "org.freedesktop.DBus.Error.ServiceUnknown",
                                  message: "The name org.freedesktop.GeoClue2 was not provided by any .service files")

    static let rejected = BusError(name: "org.freedesktop.DBus.Error.AccessDenied",
                                   message: "Agent rejected 'org.example.Maps' for user 'ada'.")

    static let disabled = BusError(name: "org.freedesktop.DBus.Error.AccessDenied", message: "Geolocation disabled for UID 1000")

    /// What was asked, as `Method arguments`, `Set Name value` for
    /// properties.
    var log: [String] {
        calls.map(\.description)
    }

    func methods(on path: String) -> [String] {
        calls.filter { $0.path == path }.map(\.method)
    }

    // MARK: GeoClueBus

    func createClient(reply: @escaping (Result<String, BusError>) -> Void) {
        manager("CreateClient", [], reply)
    }

    func getClient(reply: @escaping (Result<String, BusError>) -> Void) {
        manager("GetClient", [], reply)
    }

    func deleteClient(_ client: String) {
        manager("DeleteClient", [.path(client)]) { _ in }
    }

    func start(_ client: String, reply: @escaping (Result<Void, BusError>) -> Void) {
        call(client, "Start", reply)
    }

    func stop(_ client: String, reply: @escaping (Result<Void, BusError>) -> Void) {
        call(client, "Stop", reply)
    }

    /// A manager's method, answering a path or nothing.
    private func manager(_ method: String, _ arguments: [DBusMessageArgument], _ reply: @escaping (Result<String, BusError>) -> Void) {
        calls.append(Call(path: Self.managerPath, method: method, arguments: arguments))
        let result = answer(Self.managerPath, method, arguments).map { $0.first?.text ?? "" }
        MainLoop.shared.post { reply(result) }
    }

    /// A client's method, answering nothing.
    private func call(_ client: String, _ method: String, _ reply: @escaping (Result<Void, BusError>) -> Void) {
        calls.append(Call(path: client, method: method, arguments: []))
        let result = answer(client, method, []).map { _ in }
        MainLoop.shared.post { reply(result) }
    }

    static let managerPath = "/org/freedesktop/GeoClue2/Manager"

    private func answer(_ path: String, _ method: String, _ arguments: [DBusMessageArgument]) -> Result<[DBusMessageArgument], BusError> {
        guard available else { return .failure(Self.missing) }
        switch method {
        case "CreateClient" where hasCreateClient:
            nextClient += 1
            let client = "/org/freedesktop/GeoClue2/Client/\(nextClient)"
            clients[client] = [:]
            return .success([.path(client)])
        case "GetClient":
            let client = "/org/freedesktop/GeoClue2/Client/0"
            clients[client] = clients[client] ?? [:]
            return .success([.path(client)])
        case "DeleteClient":
            if let client = arguments.first?.text {
                clients[client] = nil
                active.remove(client)
            }
            return .success([])
        case "Start":
            guard let client = clients[path] else { return .failure(unknownObject(path)) }
            guard client["DesktopId"] != nil else {
                return .failure(BusError(name: "org.freedesktop.DBus.Error.AccessDenied", message: "'DesktopId' property must be set"))
            }
            if let refusal {
                return .failure(refusal)
            }
            active.insert(path)
            return .success([])
        case "Stop":
            active.remove(path)
            return .success([])
        default:
            return .failure(BusError(name: "org.freedesktop.DBus.Error.UnknownMethod", message: method))
        }
    }

    private func unknownObject(_ path: String) -> BusError {
        BusError(name: "org.freedesktop.DBus.Error.UnknownObject", message: path)
    }

    func availableAccuracy(reply: @escaping (Result<UInt32, BusError>) -> Void) {
        calls.append(Call(path: Self.managerPath, method: "Get", arguments: [.string("AvailableAccuracyLevel")]))
        let result: Result<UInt32, BusError> = available ? .success(availableAccuracy) : .failure(Self.missing)
        MainLoop.shared.post { reply(result) }
    }

    func location(_ path: String, reply: @escaping (Result<[String: DBusMessageArgument], BusError>) -> Void) {
        let result: Result<[String: DBusMessageArgument], BusError>
        if !available {
            result = .failure(Self.missing)
        } else if let location = locations[path] {
            result = .success(location)
        } else {
            result = .failure(unknownObject(path))
        }
        MainLoop.shared.post { reply(result) }
    }

    func set(_ path: String, _ setting: GeoClue.Setting, reply: @escaping (Result<Void, BusError>) -> Void) {
        let name = setting.name
        let value: DBusMessageArgument = switch setting {
        case .desktopID(let id): .string(id)
        case .accuracy(let accuracy): .uint32(accuracy.rawValue)
        case .distanceThreshold(let meters): .uint32(meters)
        case .timeThreshold(let seconds): .uint32(seconds)
        }
        calls.append(Call(path: path, method: "Set", arguments: [.string(name), value]))
        let result: Result<Void, BusError>
        if !available {
            result = .failure(Self.missing)
        } else if clients[path] == nil {
            result = .failure(unknownObject(path))
        } else if name == "TimeThreshold" && !hasTimeThreshold {
            result = .failure(BusError(name: "org.freedesktop.DBus.Error.UnknownProperty", message: name))
        } else {
            clients[path]?[name] = value
            result = .success(())
        }
        MainLoop.shared.post { reply(result) }
    }

    func subscribeToLocations(_ client: String, _ handler: @escaping (String) -> Void) -> BusSubscription {
        nextSubscriber += 1
        subscribers[nextSubscriber] = (client, handler)
        return BusSubscription(id: nextSubscriber)
    }

    func unsubscribe(_ subscription: BusSubscription) {
        subscribers[subscription.id] = nil
    }

    var subscriptionCount: Int {
        subscribers.count
    }

    // MARK: Locations

    /// GeoClue finds a location: a new `Location` object, and
    /// `LocationUpdated` to each started client.
    func locate(
        latitude: Double, longitude: Double, accuracy: Double = 20, altitude: Double = GeoClue.unknownAltitude,
        speed: Double = -1, heading: Double = -1, timestamp: (UInt64, UInt64) = (1_700_000_000, 0)
    ) {
        nextLocation += 1
        let path = "/org/freedesktop/GeoClue2/Location/\(nextLocation)"
        locations[path] = [
            "Latitude": .double(latitude), "Longitude": .double(longitude), "Accuracy": .double(accuracy),
            "Altitude": .double(altitude), "Speed": .double(speed), "Heading": .double(heading),
            "Description": .string(""), "Timestamp": .structure([.uint64(timestamp.0), .uint64(timestamp.1)]),
        ]
        for client in active.sorted() {
            for subscriber in subscribers.values where subscriber.path == client {
                subscriber.handler(path)
            }
        }
    }
}
