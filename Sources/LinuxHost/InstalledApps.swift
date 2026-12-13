import Foundation

/// Where `linux-app install` puts an app, and how the runner finds it by
/// its identifier (`Plan.md` §4, `Packager.md` §4):
/// `<prefix>/lib/linux-app/<identifier>.app`, the app's bundle thinned to
/// what this machine runs.
public enum InstalledApps {

    /// The apps' directory under a prefix.
    public static let directory = "lib/linux-app"

    /// The installed bundle of `identifier` under `prefix`.
    public static func bundle(identifier: String, prefix: String) -> String {
        prefix + "/" + directory + "/" + identifier + ".app"
    }

    /// The prefix of apps installed for every user while the system runs
    /// (`linux-app install --system`): `/var/lib/linux-app`, which stays
    /// writable where `/usr` is the system image's, read-only.
    public static let systemPrefix = "/var"

    /// Where an install under `prefix` puts its desktop entry and icon:
    /// `<prefix>/share`, but under `/var` the apps' own
    /// `/var/lib/linux-app/.exports/share`, as Flatpak keeps its system
    /// apps', for the session to add to `XDG_DATA_DIRS`. It's hidden: the
    /// apps' directory is a folder people browse, such as `/data/apps`,
    /// which a system image links `/var/lib/linux-app` to.
    public static func dataDirectory(prefix: String) -> String {
        let prefix = prefix.count > 1 && prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix
        if prefix == systemPrefix {
            return prefix + "/" + directory + "/.exports/share"
        }
        return prefix + "/share"
    }

    /// The prefixes searched, in order: `LINUXAPPRUNTIME_PREFIXES` (a
    /// colon-separated list) if it's set; otherwise the user's
    /// (`~/.local`), the runner's own (`<prefix>/bin/linux-app-host`), then
    /// `/usr/local`, `/var` (`systemPrefix`) and `/usr`. An app installed
    /// while the system runs is found before the system image's copy.
    public static func prefixes(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        runner: String? = runnerPath()
    ) -> [String] {
        if let list = environment["LINUXAPPRUNTIME_PREFIXES"], !list.isEmpty {
            return list.split(separator: ":").map(String.init)
        }
        var prefixes: [String] = []
        if let home = environment["HOME"], home.hasPrefix("/") {
            prefixes.append(home + "/.local")
        }
        if let runner {
            let bin = (runner as NSString).deletingLastPathComponent
            if (bin as NSString).lastPathComponent == "bin" {
                prefixes.append((bin as NSString).deletingLastPathComponent)
            }
        }
        for prefix in ["/usr/local", systemPrefix, "/usr"] where !prefixes.contains(prefix) {
            prefixes.append(prefix)
        }
        return prefixes
    }

    /// The first installed bundle of `identifier` in `prefixes`.
    public static func find(identifier: String, prefixes: [String] = prefixes()) -> String? {
        guard isIdentifier(identifier) else { return nil }
        return prefixes.lazy
            .map { bundle(identifier: identifier, prefix: $0) }
            .first { FileManager.default.fileExists(atPath: $0 + "/Info.plist") }
    }

    /// A bundle identifier, which names a directory: `org.example.App`.
    public static func isIdentifier(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count >= 2 && parts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        }
    }

    /// This process's executable, with links resolved.
    public static func runnerPath() -> String? {
        let path = (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe"))
            ?? CommandLine.arguments.first.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        return path.flatMap { $0.hasPrefix("/") ? $0 : nil }
    }
}
