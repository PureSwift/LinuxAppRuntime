import DynamicDevice
import LinuxDBus
import LinuxHost
import Testing
@testable import LinuxDevice

/// Plays power-profiles-daemon: answers on the main loop, as the bus does.
final class FakePowerProfiles: PowerProfilesBus {

    var profile: String

    /// Fails every call, as the bus does without the daemon.
    var error: BusError?

    private var handlers: [UInt64: (String) -> Void] = [:]

    private var next: UInt64 = 0

    init(_ profile: String = "balanced") {
        self.profile = profile
    }

    /// No daemon on the bus.
    static func missing() -> FakePowerProfiles {
        let daemon = FakePowerProfiles()
        daemon.error = BusError(name: "org.freedesktop.DBus.Error.ServiceUnknown")
        return daemon
    }

    var subscribers: Int { handlers.count }

    func activeProfile(reply: @escaping (Result<String, BusError>) -> Void) {
        let answer: Result<String, BusError> = error.map { .failure($0) } ?? .success(profile)
        MainLoop.shared.post { reply(answer) }
    }

    func subscribeToActiveProfile(_ handler: @escaping (String) -> Void) -> BusSubscription {
        next += 1
        handlers[next] = handler
        return BusSubscription(id: next)
    }

    func unsubscribe(_ subscription: BusSubscription) {
        handlers[subscription.id] = nil
    }

    /// Someone picks another profile.
    func change(_ profile: String) {
        self.profile = profile
        MainLoop.shared.post { [handlers] in
            for id in handlers.keys.sorted() {
                handlers[id]?(profile)
            }
        }
    }
}

extension LinuxDeviceTests {

    @Test func lowPowerIsThePowerSaverProfile() throws {
        LinuxDevice.reset()
        defer { LinuxDevice.reset() }
        let daemon = FakePowerProfiles("power-saver")
        LinuxDevice.powerProfiles = daemon
        LinuxDevice.system = try Machine.laptop().system
        let device = LinuxDevice.current()
        let delegate = RecordingDelegate()
        device.setDelegate(delegate)
        defer { device.setDelegate(nil) }
        #expect(!device.isLowPowerModeEnabled(), "the firmware's until the daemon answers: nothing waits for it")
        MainLoop.shared.drain()
        #expect(device.isLowPowerModeEnabled())
        #expect(delegate.events == ["lowPower true"])

        // A new profile is told at once, without waiting to look again.
        daemon.change("performance")
        MainLoop.shared.drain()
        #expect(!device.isLowPowerModeEnabled())
        #expect(delegate.events == ["lowPower true", "lowPower false"])
        daemon.change("balanced")
        MainLoop.shared.drain()
        #expect(delegate.events.count == 2, "each change once")

        LinuxDevice.reset()
        #expect(daemon.subscribers == 0)
    }

    @Test func withoutTheDaemonLowPowerIsTheFirmwares() throws {
        LinuxDevice.reset()
        defer { LinuxDevice.reset() }
        let machine = try Machine.laptop()
        try machine.write("sys/firmware/acpi/platform_profile", "low-power\n")
        LinuxDevice.system = machine.system
        let device = LinuxDevice.current()
        MainLoop.shared.drain()
        #expect(device.isLowPowerModeEnabled())
    }
}
