import DynamicAudio
import DynamicRuntime
import Foundation
import LinuxHost
import RuntimeAudio
import RuntimeCore
import RuntimeHost
import RuntimeNative

/// The audio contracts (`Audio.md`, `Plan.md` §15.1): `AudioOutput`, its
/// sounds, voices and streams. Main loop only.
///
/// The contract is AppRuntime's `HostAudioOutput`, which finds each file,
/// decodes off the main loop, holds voices until they end and keeps to the
/// voice limit. This module gives it SDL3's audio to mix
/// (`SDLAudioOutput`) and GStreamer to decode. Without either, or without
/// the app's `audio` capability, every output is `unavailable`.
public enum LinuxAudio: HostModule {

    public static var contracts: [ContractDescriptor] {
        HostAudioModule.contracts
    }

    public static func register(in registrar: some ContractRegistrar) {
        // A sound in the bundle or the app's files is found through
        // `HostFiles`, whether or not the app uses `Files` itself.
        LinuxFiles.configureIfNeeded()
        configure()
        HostAudioModule.register(in: registrar)
    }

    /// Points `HostAudioOutput` at SDL3 and GStreamer, and its answers at
    /// the main loop, which doesn't drain the main dispatch queue.
    public static func configure() {
        HostAudioOutput.platform = platform
        HostAudioOutput.deliver = { MainLoop.shared.post($0) }
    }

    public static func permissionProviders() -> [Capability: any PermissionProvider] {
        HostAudioModule.permissionProviders()
    }

    /// Whether SDL3's audio starts and GStreamer loads.
    public static var isAvailable: Bool {
        SDL3Audio.shared != nil && GStreamerDecoder.shared != nil
    }

    // MARK: Settings

    /// In place of the app's capabilities, for tests: whether it may play.
    nonisolated(unsafe) public static var capabilityOverride: Bool? = nil

    nonisolated(unsafe) static let platform = SDLAudioPlatform()
}

/// `HostAudioOutput`'s platform: a logical SDL device per output, and
/// GStreamer to decode, to 48 kHz float.
final class SDLAudioPlatform: AudioPlatform {

    /// The output made last, for tests.
    weak var lastOutput: SDLAudioOutput?

    func makeOutput(for output: HostAudioOutput) -> (any PlatformAudioOutput)? {
        guard LinuxAudio.capabilityOverride ?? HostPermissions.declared.contains(.audio) else {
            HostLog.debug("audio: the app didn't ask for the audio capability")
            return nil
        }
        guard let sdl = SDL3Audio.shared, let made = SDLAudioOutput(owner: output, sdl: sdl) else {
            return nil
        }
        lastOutput = made
        return made
    }

    func decode(_ source: HostAudioSource, streaming: Bool,
                completion: @escaping (Result<any PlatformSound, AudioError>) -> Void) {
        completion(Self.decode(source, streaming: streaming))
    }

    static func decode(_ source: HostAudioSource, streaming: Bool) -> Result<any PlatformSound, AudioError> {
        guard let gst = GStreamerDecoder.shared else { return .failure(.unavailable) }
        let path: String
        let ownsFile: Bool
        switch source {
        case .file(let file):
            path = file
            ownsFile = false
        case .data(let bytes):
            // `decodebin` finds the format from the bytes themselves.
            guard let file = temporaryFile(bytes) else { return .failure(.unavailable) }
            path = file
            ownsFile = true
        }
        guard let pipeline = DecodingPipeline(gst, path: path) else {
            if ownsFile {
                try? FileManager.default.removeItem(atPath: path)
            }
            return .failure(.unsupportedFormat)
        }
        if streaming {
            return .success(StreamedSound(path: path, channels: pipeline.channels, duration: pipeline.duration, ownsFile: ownsFile))
        }
        let samples = pipeline.readAll()
        if ownsFile {
            try? FileManager.default.removeItem(atPath: path)
        }
        guard let samples else { return .failure(.unsupportedFormat) }
        return .success(DecodedSound(samples: samples, channels: pipeline.channels))
    }

    /// Writes bytes to a new file in the temporary directory.
    static func temporaryFile(_ bytes: [UInt8]) -> String? {
        let path = NSTemporaryDirectory() + "/linux-audio-\(UUID().uuidString)"
        guard FileManager.default.createFile(atPath: path, contents: Data(bytes)) else { return nil }
        return path
    }
}
