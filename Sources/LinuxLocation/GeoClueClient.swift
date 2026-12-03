import DBus
import LinuxDBus
import LinuxHost

/// One GeoClue client: made on first use (`CreateClient`, or `GetClient`
/// from a GeoClue before 2.5), given the app's desktop ID and the
/// requested accuracy and thresholds, then started and stopped. Main loop
/// only.
///
/// GeoClue asks its agent whether the app may have its location when the
/// client starts, so `Start` is where a refusal shows up.
final class GeoClueClient {

    let bus: any GeoClueBus

    /// The app's desktop file's name, without `.desktop`.
    let desktopID: String

    private(set) var accuracy = GeoClue.Accuracy.exact

    private(set) var distanceThreshold: UInt32 = 0

    /// The client's object path, once it's made and set up.
    private(set) var path: String?

    /// Whether `GetClient` made it, so it's shared with the process's
    /// other clients and isn't deleted.
    private var shared = false

    /// Whether it started, and hasn't stopped since.
    private(set) var isActive = false

    /// Waiting for `Start`'s reply.
    private var starting: [(Result<Void, BusError>) -> Void]?

    private var subscription: BusSubscription?

    /// Called with the path of each new `Location` object.
    var onLocation: (String) -> Void = { _ in }

    init(bus: any GeoClueBus, desktopID: String) {
        self.bus = bus
        self.desktopID = desktopID
    }

    // MARK: Settings

    /// Sets `RequestedAccuracyLevel` now if the client exists; otherwise
    /// it's set when it's made. GeoClue reads it on `Start`.
    func setAccuracy(_ accuracy: GeoClue.Accuracy) {
        self.accuracy = accuracy
        if let path {
            set(path, .accuracy(accuracy))
        }
    }

    /// Sets `DistanceThreshold`, which applies to the next update.
    func setDistanceThreshold(_ meters: UInt32) {
        distanceThreshold = meters
        if let path {
            set(path, .distanceThreshold(meters))
        }
    }

    private func set(_ path: String, _ setting: GeoClue.Setting) {
        bus.set(path, setting) { result in
            if case .failure(let error) = result {
                HostLog.error("location: GeoClue didn't take \(setting.name): \(error)")
            }
        }
    }

    // MARK: Starting and stopping

    /// Starts the client, making it first if need be; `completion` gets
    /// `Start`'s outcome. Calls while it starts wait for the same reply.
    func start(_ completion: @escaping (Result<Void, BusError>) -> Void) {
        if isActive {
            completion(.success(()))
            return
        }
        if starting != nil {
            starting?.append(completion)
            return
        }
        starting = [completion]
        prepare { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                self.finishStarting(.failure(error))
            case .success(let path):
                self.bus.start(path) { [weak self] result in
                    self?.finishStarting(result)
                }
            }
        }
    }

    private func finishStarting(_ result: Result<Void, BusError>) {
        if case .success = result {
            isActive = true
        }
        let waiting = starting ?? []
        starting = nil
        for completion in waiting {
            completion(result)
        }
    }

    /// Stops the client if it's running.
    func stop() {
        guard isActive, let path else { return }
        isActive = false
        bus.stop(path) { result in
            if case .failure(let error) = result {
                HostLog.debug("location: GeoClue's Stop: \(error)")
            }
        }
    }

    /// Stops and deletes the client.
    func close() {
        stop()
        if let subscription {
            bus.unsubscribe(subscription)
            self.subscription = nil
        }
        if let path, !shared {
            bus.deleteClient(path)
        }
        path = nil
    }

    // MARK: Making the client

    /// The client's path, made and set up the first time.
    private func prepare(_ completion: @escaping (Result<String, BusError>) -> Void) {
        if let path {
            completion(.success(path))
            return
        }
        create { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let path):
                self.configure(path) { [weak self] result in
                    guard let self else { return }
                    switch result {
                    case .failure:
                        if !self.shared {
                            self.bus.deleteClient(path)
                        }
                    case .success:
                        self.path = path
                        self.subscription = self.bus.subscribeToLocations(path) { [weak self] location in
                            self?.onLocation(location)
                        }
                    }
                    completion(result.map { path })
                }
            }
        }
    }

    private func create(_ completion: @escaping (Result<String, BusError>) -> Void) {
        bus.createClient { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let path):
                completion(.success(path))
            case .failure(let error) where error.isUnknownMember:
                self.bus.getClient { [weak self] result in
                    self?.shared = true
                    completion(result)
                }
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }

    /// Sets the desktop ID, which GeoClue needs, then the accuracy and
    /// thresholds, in order. An older GeoClue without `TimeThreshold` is
    /// fine.
    private func configure(_ path: String, _ completion: @escaping (Result<Void, BusError>) -> Void) {
        let settings: [(setting: GeoClue.Setting, required: Bool)] = [
            (.desktopID(desktopID), true),
            (.accuracy(accuracy), true),
            (.distanceThreshold(distanceThreshold), false),
            (.timeThreshold(0), false),
        ]
        func apply(_ index: Int) {
            guard index < settings.count else {
                completion(.success(()))
                return
            }
            let setting = settings[index]
            bus.set(path, setting.setting) { result in
                if case .failure(let error) = result {
                    if setting.required || !error.isUnknownMember {
                        HostLog.error("location: GeoClue didn't take \(setting.setting.name): \(error)")
                    }
                    if setting.required {
                        completion(.failure(error))
                        return
                    }
                }
                apply(index + 1)
            }
        }
        apply(0)
    }
}
