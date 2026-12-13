import Dispatch
import Foundation
import LinuxHost
@testable import LinuxHostApp
import RuntimeNetworking
import Testing
@testable import LinuxPackager

@Suite struct ValidatorTests {

    func diagnostics(_ fixture: Fixture, target: LinuxTarget = .arm64, allowMissing: Bool = false) throws -> [Diagnostic] {
        var validator = Validator(bundle: try fixture.bundle, target: target)
        validator.allowMissingContracts = allowMissing
        return validator.validate()
    }

    @Test func readsTheBundle() throws {
        let bundle = try Fixture().bundle
        #expect(bundle.info.identifier == "org.example.Demo")
        #expect(bundle.executable == "Demo")
        #expect(bundle.displayName == "Demo App")
        #expect(bundle.slice(.arm64) != nil && bundle.slice(.armv7) == nil)
        #expect(bundle.wasm != nil && bundle.icon != nil && bundle.resources != nil)
        #expect(throws: PackagerError.self) {
            try UniversalBundle(url: URL(fileURLWithPath: "/nonexistent.app"))
        }
    }

    @Test func aGoodBundlePasses() throws {
        #expect(try diagnostics(Fixture()).isEmpty)
        #expect(try diagnostics(Fixture(), target: .x86_64).isEmpty)
    }

    @Test func contractsThisHostLacks() throws {
        let fixture = try Fixture(contracts: [
            ("org.pureswift.notifications.Notifications", 1, "contract"),
            ("org.pureswift.ui.Renderer", 99, "contract"),
            ("org.pureswift.ui.RendererDelegate", 1, "contract"),
        ])
        let strict = try diagnostics(fixture)
        #expect(strict.filter { $0.severity == .error }.map(\.message) == [
            "org.pureswift.notifications.Notifications isn't implemented on Linux",
            "org.pureswift.ui.RendererDelegate is a different kind of interface on Linux",
        ])
        #expect(strict.contains { $0.severity == .warning && $0.message.contains("Renderer is version") })
        let lenient = try diagnostics(fixture, allowMissing: true)
        #expect(lenient.filter { $0.severity == .error }.count == 1, "the wrong kind is still an error")
    }

    /// AppRuntime's `RuntimeFormatting`, which the host registers as it is.
    @Test func formattingIsImplemented() throws {
        let fixture = try Fixture(contracts: [
            ("org.pureswift.ui.Renderer", 1, "contract"),
            ("org.pureswift.formatting.Locale", 1, "contract"),
            ("org.pureswift.formatting.NumberFormat", 1, "contract"),
            ("org.pureswift.formatting.DateFormat", 1, "contract"),
        ])
        #expect(try diagnostics(fixture).isEmpty)
    }

    /// GeoClue's (`LinuxLocation`).
    @Test func locationIsImplemented() throws {
        let fixture = try Fixture(contracts: [
            ("org.pureswift.ui.Renderer", 1, "contract"),
            ("org.pureswift.location.LocationManager", 1, "contract"),
            ("org.pureswift.location.LocationManagerDelegate", 1, "callback"),
            ("org.pureswift.location.Location", 1, "contract"),
            ("org.pureswift.location.Heading", 1, "contract"),
        ], capabilities: ["location"])
        #expect(try diagnostics(fixture).map(\.message) == [])
    }

    /// AppRuntime's `HostDocuments`, with the portal's pickers
    /// (`LinuxDocuments`).
    @Test func documentsAreImplemented() throws {
        let fixture = try Fixture(contracts: [
            ("org.pureswift.ui.Renderer", 1, "contract"),
            ("org.pureswift.documents.Documents", 1, "contract"),
            ("org.pureswift.documents.Grant", 1, "contract"),
            ("org.pureswift.documents.Callback", 1, "callback"),
            ("org.pureswift.documents.Delegate", 1, "callback"),
        ], capabilities: ["userFiles"])
        #expect(try diagnostics(fixture).map(\.message) == [])
    }

    @Test func motionIsImplemented() throws {
        let fixture = try Fixture(contracts: [
            ("org.pureswift.ui.Renderer", 1, "contract"),
            ("org.pureswift.motion.MotionManager", 1, "contract"),
            ("org.pureswift.motion.MotionManagerDelegate", 1, "callback"),
            ("org.pureswift.motion.Altimeter", 1, "contract"),
            ("org.pureswift.motion.AltimeterDelegate", 1, "callback"),
            ("org.pureswift.motion.Pedometer", 1, "contract"),
            ("org.pureswift.motion.PedometerDelegate", 1, "callback"),
            ("org.pureswift.motion.ActivityRecognizer", 1, "contract"),
            ("org.pureswift.motion.ActivityRecognizerDelegate", 1, "callback"),
        ], capabilities: ["motion"])
        #expect(try diagnostics(fixture).map(\.message) == [])
    }

    @Test func nfcIsImplemented() throws {
        let fixture = try Fixture(contracts: [
            ("org.pureswift.ui.Renderer", 1, "contract"),
            ("org.pureswift.nfc.Reader", 1, "contract"),
            ("org.pureswift.nfc.ReaderDelegate", 1, "callback"),
            ("org.pureswift.nfc.Tag", 1, "contract"),
            ("org.pureswift.nfc.NDEFMessage", 1, "contract"),
            ("org.pureswift.nfc.NDEFRecord", 1, "contract"),
        ], capabilities: ["nfc"])
        #expect(try diagnostics(fixture).map(\.message) == [])
    }

    @Test func mediaIsImplemented() throws {
        let fixture = try Fixture(contracts: [
            ("org.pureswift.ui.Renderer", 1, "contract"),
            ("org.pureswift.media.Playback", 1, "contract"),
            ("org.pureswift.media.PlaybackDelegate", 1, "callback"),
        ], capabilities: ["audio", "network"])
        #expect(try diagnostics(fixture).map(\.message) == [])
    }

    /// AppRuntime's `RuntimeNetworking`, over `FoundationNetworking`.
    @Test func networkingIsImplemented() throws {
        let fixture = try Fixture(contracts: [
            ("org.pureswift.ui.Renderer", 1, "contract"),
            ("org.pureswift.network.HTTPSession", 1, "contract"),
            ("org.pureswift.network.HTTPSessionConfiguration", 1, "contract"),
            ("org.pureswift.network.HTTPRequest", 1, "contract"),
            ("org.pureswift.network.HTTPResponse", 1, "contract"),
            ("org.pureswift.network.HTTPTask", 1, "contract"),
            ("org.pureswift.network.HTTPTaskDelegate", 1, "callback"),
            ("org.pureswift.network.HTTPCredential", 1, "contract"),
            ("org.pureswift.network.URL", 1, "contract"),
        ], capabilities: ["network"])
        #expect(try diagnostics(fixture).map(\.message) == [])
    }

    /// `URLSession`'s callbacks come from its own queues and must reach the
    /// guest on the main loop, which doesn't drain the main dispatch queue
    /// without a window.
    @Test func networkingDeliversOnTheMainLoop() {
        HostApp.configureModules()
        final class Flag: @unchecked Sendable { var value = false }
        let delivered = Flag()
        let timedOut = Flag()
        DispatchQueue.global().async {
            HostNetworkingModule.deliver { delivered.value = true }
        }
        let timer = MainLoop.shared.schedule(after: 5_000_000_000) { timedOut.value = true }
        MainLoop.shared.run { delivered.value || timedOut.value }
        MainLoop.shared.cancel(timer)
        #expect(delivered.value)
    }

    @Test func newerABIsAndBadNames() throws {
        let messages = try diagnostics(Fixture(identifier: "nodots", executable: "../Demo", abi: 99)).map(\.message)
        #expect(messages.contains { $0.contains("rt ABI 99") })
        #expect(messages.contains { $0.contains("isn't a reverse-DNS identifier") })
        #expect(messages.contains { $0.contains("isn't a file name") })
    }

    @Test func tamperedBundlesFail() throws {
        let fixture = try Fixture()
        try Data([1, 2, 3]).write(to: fixture.url.appendingPathComponent("icon.png"))
        try Data().write(to: fixture.url.appendingPathComponent("resources/extra.txt"))
        try FileManager.default.removeItem(at: fixture.url.appendingPathComponent("resources/en.lproj/Localizable.strings"))
        let problems = try fixture.bundle.codeResourceProblems()
        #expect(problems.sorted() == [
            "icon.png was modified",
            "resources/en.lproj/Localizable.strings is missing",
            "resources/extra.txt was added",
        ])
        #expect(try diagnostics(fixture).filter { $0.severity == .error }.count == 3)
        // The runner checks the library against the signature, so there
        // must be one.
        #expect(try diagnostics(Fixture(signed: false)).map(\.message)
                == ["the bundle isn't signed: it has no _CodeSignature/CodeResources, which the runner checks its library against"])
    }

    @Test func slicesMustBeForTheTarget() throws {
        let wrong = try diagnostics(Fixture(machine: LinuxTarget.x86_64.elfMachine))
        #expect(wrong.map(\.message) == ["linux-arm64 slice: it's for ELF machine 62, not 183 (aarch64)"])
        let object = try diagnostics(Fixture(elfType: 1))
        #expect(object.map(\.message) == ["linux-arm64 slice: it isn't a shared library (ELF type 1)"])
        let bits = try diagnostics(Fixture(), target: .armv7)
        #expect(bits.map(\.message) == ["the bundle has no linux-armv7 slice (lib/linux-armv7/libapp.so)"])
        #expect(try diagnostics(Fixture(targets: [.armv7]), target: .armv7).isEmpty)
        #expect(try diagnostics(Fixture(targets: [])).map(\.message) == ["the bundle has no linux-arm64 slice (lib/linux-arm64/libapp.so)"])
    }

    @Test func capabilitiesWithoutSupportWarn() throws {
        let messages = try diagnostics(Fixture(capabilities: ["audio", "bluetooth", "location", "motion", "nfc", "notifications"]))
        #expect(messages == [.warning("the app declares notifications, which the Linux host doesn't support yet")])
    }

    @Test func theHostAndThePackagerAgreeOnModules() {
        var host: [String] = []
        for module in HostApp.modules {
            host += module.contracts.map { $0.name }
        }
        var packager: [String] = []
        for module in HostContracts.modules {
            packager += module.contracts.map { $0.name }
        }
        #expect(packager == host)
    }
}

@Suite struct PackagerTests {

    func packager(_ fixture: Fixture, runner: FakeRunner = FakeRunner(), output: URL? = nil) throws -> Packager {
        var options = Packager.Options(target: .arm64)
        options.output = output ?? FileManager.default.temporaryDirectory.appendingPathComponent("tree-\(UUID().uuidString)")
        return Packager(bundle: try fixture.bundle, options: options, runner: runner)
    }

    @Test func thinsTheBundleAndBuildsNothing() throws {
        let fixture = try Fixture()
        let runner = FakeRunner()
        let result = try packager(fixture, runner: runner).package()
        let root = result.root
        let files = FileManager.default

        let app = root.appendingPathComponent("lib/linux-app/org.example.Demo.app")
        #expect(result.bundle.path == app.path)
        #expect(try files.contentsOfDirectory(atPath: app.path).sorted()
                == ["Info.plist", "_CodeSignature", "icon.png", "lib", "resources"])
        #expect(try files.contentsOfDirectory(atPath: app.appendingPathComponent("lib").path) == ["linux-arm64"])
        #expect(try files.contentsOfDirectory(atPath: app.appendingPathComponent("lib/linux-arm64").path) == ["libapp.so"])
        #expect(files.fileExists(atPath: root.appendingPathComponent("share/icons/hicolor/256x256/apps/org.example.Demo.png").path))
        #expect(!files.fileExists(atPath: root.appendingPathComponent("bin").path), "no program of its own")
        let entry = try String(contentsOf: root.appendingPathComponent("share/applications/org.example.Demo.desktop"), encoding: .utf8)
        #expect(entry.contains("Exec=linux-app-host org.example.Demo %u\n"))
        #expect(entry.contains("Name=Demo App\n"))
        #expect(runner.commands.isEmpty, "nothing compiled or linked")

        // The thinned bundle still matches its signature, for what it kept.
        let thinned = try UniversalBundle(url: app)
        #expect(thinned.codeResourceProblems().allSatisfy { $0.hasSuffix("is missing") })
        let digest = try AppLibrary.signedDigest(bundle: app.path, file: "lib/linux-arm64/libapp.so")
        #expect(digest.count == 32)

        // Packaging again replaces it.
        _ = try packager(fixture, output: root).package()
        #expect(!files.fileExists(atPath: app.deletingLastPathComponent().appendingPathComponent(".org.example.Demo.app.new").path))
    }

    @Test func installsForTheRunner() throws {
        let fixture = try Fixture()
        let prefix = FileManager.default.temporaryDirectory.appendingPathComponent("prefix with space-\(UUID().uuidString)")
        let runner = URL(fileURLWithPath: "/opt/linux app/bin/linux-app-host")
        let result = try packager(fixture).install(prefix: prefix, runner: runner)
        #expect(result.bundle.path == InstalledApps.bundle(identifier: "org.example.Demo", prefix: prefix.path))
        let entry = try String(contentsOf: prefix.appendingPathComponent("share/applications/org.example.Demo.desktop"), encoding: .utf8)
        #expect(entry.contains("Exec=\"/opt/linux app/bin/linux-app-host\" org.example.Demo %u"))
        // The runner finds it by its identifier.
        #expect(InstalledApps.find(identifier: "org.example.Demo", prefixes: ["/nonexistent", prefix.path]) == result.bundle.path)
        #expect(InstalledApps.find(identifier: "org.example.Other", prefixes: [prefix.path]) == nil)
        #expect(InstalledApps.find(identifier: "../etc", prefixes: [prefix.path]) == nil)
    }

    @Test func replacesAShortcutAndNotWhatItNames() throws {
        let fixture = try Fixture()
        let files = FileManager.default
        let base = files.temporaryDirectory.appendingPathComponent("shortcut-\(UUID().uuidString)")
        // The system image's copy, and the folder of apps with a shortcut to it.
        let system = base.appendingPathComponent("usr/lib/linux-app/org.example.Demo.app")
        try files.createDirectory(at: system, withIntermediateDirectories: true)
        try Data("image".utf8).write(to: system.appendingPathComponent("Info.plist"))
        let prefix = base.appendingPathComponent("var")
        let shortcut = URL(fileURLWithPath: InstalledApps.bundle(identifier: "org.example.Demo", prefix: prefix.path))
        try files.createDirectory(at: shortcut.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createSymbolicLink(at: shortcut, withDestinationURL: system)

        let result = try packager(fixture).install(prefix: prefix, runner: URL(fileURLWithPath: "/usr/bin/linux-app-host"))
        #expect(result.bundle.path == shortcut.path)
        #expect((try? files.destinationOfSymbolicLink(atPath: shortcut.path)) == nil, "the installed copy, not a link")
        #expect(files.fileExists(atPath: shortcut.appendingPathComponent("lib/linux-arm64/libapp.so").path))
        #expect(try String(contentsOf: system.appendingPathComponent("Info.plist"), encoding: .utf8) == "image")
        #expect(try files.contentsOfDirectory(atPath: system.path) == ["Info.plist"])
    }

    @Test func installsForEveryUserUnderVar() {
        // Desktop entries and icons of /var/lib/linux-app's apps are in its
        // exports, not a /var/share nothing reads.
        #expect(Packager.dataDirectory(URL(fileURLWithPath: Packager.systemPrefix)).path == "/var/lib/linux-app/.exports/share")
        #expect(Packager.dataDirectory(URL(fileURLWithPath: "/var/")).path == "/var/lib/linux-app/.exports/share")
        #expect(Packager.dataDirectory(URL(fileURLWithPath: "/usr/local")).path == "/usr/local/share")
    }

    @Test func refusesInvalidBundles() throws {
        let fixture = try Fixture(contracts: [("org.example.Missing", 1, "contract")])
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("refused-\(UUID().uuidString)")
        #expect(throws: PackagerError.self) {
            try packager(fixture, output: output).package()
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    @Test func archives() throws {
        var packager = try packager(Fixture())
        packager.options.archive = true
        let result = try packager.package()
        #expect(result.archive?.lastPathComponent == "org.example.Demo-1.2-linux-arm64.tar.gz")
    }

    @Test func findsTheRunner() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("runner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let program = directory.appendingPathComponent("linux-app-host")
        try Data("#!/bin/sh\n".utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        #expect(try Runner.locate(nil, environment: ["PATH": "/nonexistent:\(directory.path)"], tool: nil) == program)
        #expect(try Runner.locate(nil, environment: [:], tool: directory.appendingPathComponent("linux-app").path) == program)
        #expect(throws: PackagerError.self) {
            try Runner.locate(nil, environment: ["PATH": "/nonexistent"], tool: nil)
        }
    }

    @Test func desktopEntriesNameTheAppInEachLanguage() throws {
        let fixture = try Fixture(signed: false)
        let plist = fixture.url.appendingPathComponent("Info.plist")
        var info = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any])
        info["RTDisplayNameKey"] = "app.name"
        info["CFBundleLocalizations"] = ["en", "pt-BR", "zh-Hans"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: plist)
        for (language, name) in [("pt-BR", "Demonstração"), ("zh-Hans", "演示")] {
            let directory = fixture.url.appendingPathComponent("resources/\(language).lproj")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try "\"app.name\" = \"\(name)\";".write(to: directory.appendingPathComponent("Manifest.strings"), atomically: true, encoding: .utf8)
        }
        let bundle = try fixture.bundle
        #expect(bundle.localizedDisplayNames == ["pt_BR": "Demonstração", "zh_CN": "演示"])
        var entry = DesktopEntry(identifier: "a.b", name: "Demo", exec: "demo", version: "1")
        entry.localizedNames = bundle.localizedDisplayNames
        #expect(entry.text.contains("Name=Demo\nName[pt_BR]=Demonstração\nName[zh_CN]=演示\nExec=demo %u\n"))
        let runner = DesktopEntry(identifier: "a.b", name: "Demo", exec: "/usr/bin/linux-app-host", arguments: ["a.b"], version: "1")
        #expect(runner.text.contains("Exec=/usr/bin/linux-app-host a.b %u\n"))
    }

    /// The document types' MIME types, which a file manager offers the app
    /// for; groups and extensions can't be said there.
    @Test func desktopEntriesNameTheDocumentTypes() throws {
        let fixture = try Fixture(signed: false)
        let plist = fixture.url.appendingPathComponent("Info.plist")
        var info = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any])
        info["RTDocumentTypes"] = [
            ["Name": "Text", "Types": ["text/plain", ".txt", "text/markdown"], "Role": "editor"],
            ["Name": "Pictures", "Types": ["image/*", "text/plain", "image/png"], "Role": "viewer"],
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: plist)
        let bundle = try fixture.bundle
        #expect(bundle.documentMimeTypes == ["text/plain", "text/markdown", "image/png"])
        var entry = DesktopEntry(identifier: "a.b", name: "Demo", exec: "demo", version: "1")
        #expect(!entry.text.contains("MimeType="))
        entry.mimeTypes = bundle.documentMimeTypes
        #expect(entry.text.contains("\nMimeType=text/plain;text/markdown;image/png;\n"))
        for type in ["*/*", "image/*", "text", "/plain", "text/", "a/b/c", "text/plain;x", "text/ plain"] {
            #expect(!UniversalBundle.isMimeType(type), "\(type)")
        }
    }

    @Test func desktopEntriesEscape() {
        #expect(DesktopEntry.escape(" lead\\tab\t") == "\\slead\\\\tab\\t")
        #expect(DesktopEntry.quote("/opt/My App/bin/x") == "\"/opt/My App/bin/x\"")
        #expect(DesktopEntry.quote("/usr/bin/100%") == "/usr/bin/100%%")
        #expect(DesktopEntry.quote("/a/$HOME") == "\"/a/\\\\$HOME\"", "escaped inside quotes, then as a string")
    }

    @Test func targets() {
        #expect(LinuxTarget.target(machine: "aarch64") == .arm64)
        #expect(LinuxTarget.target(machine: "x86_64") == .x86_64)
        #expect(LinuxTarget.target(machine: "riscv64") == nil)
        #expect(LinuxTarget.native != nil)
    }
}
