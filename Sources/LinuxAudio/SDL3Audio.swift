#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import LinuxHost

/// SDL3's audio, opened at run time, as GStreamer is (`Plan.md` §15.1).
///
/// Opened rather than linked, so a host without a window has sound too,
/// and a system without SDL3 still runs its apps silently. SDL mixes every
/// stream bound to a device on its own thread, and resamples each. No SDL
/// thread calls into the host: the host fills streams from its main loop.
final class SDL3Audio {

    typealias Pointer = UnsafeMutableRawPointer

    typealias CString = UnsafePointer<CChar>

    /// `SDL_AudioSpec`, passed by its address: three `int`s, laid out as C
    /// lays them out.
    struct Spec {
        var format: Int32
        var channels: Int32
        var freq: Int32
    }

    let initSubSystem: @convention(c) (UInt32) -> Bool
    let quitSubSystem: @convention(c) (UInt32) -> Void
    let getError: @convention(c) () -> CString?
    let getCurrentAudioDriver: @convention(c) () -> CString?
    let openAudioDevice: @convention(c) (UInt32, UnsafeRawPointer?) -> UInt32
    let closeAudioDevice: @convention(c) (UInt32) -> Void
    let setAudioDeviceGain: @convention(c) (UInt32, Float) -> Bool
    let createAudioStream: @convention(c) (UnsafeRawPointer?, UnsafeRawPointer?) -> Pointer?
    let destroyAudioStream: @convention(c) (Pointer) -> Void
    let bindAudioStream: @convention(c) (UInt32, Pointer) -> Bool
    let unbindAudioStream: @convention(c) (Pointer) -> Void
    let putAudioStreamData: @convention(c) (Pointer, UnsafeRawPointer, Int32) -> Bool
    let getAudioStreamQueued: @convention(c) (Pointer) -> Int32
    let flushAudioStream: @convention(c) (Pointer) -> Bool
    let clearAudioStream: @convention(c) (Pointer) -> Bool
    let setAudioStreamGain: @convention(c) (Pointer, Float) -> Bool
    let setAudioStreamFrequencyRatio: @convention(c) (Pointer, Float) -> Bool

    /// `SDL_INIT_AUDIO`, `SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK`, and the
    /// formats: `SDL_AUDIO_S16LE` and `SDL_AUDIO_F32LE`.
    static let initAudio: UInt32 = 0x10
    static let defaultPlayback: UInt32 = 0xFFFF_FFFF
    static let s16: Int32 = 0x8010, f32: Int32 = 0x8120

    /// SDL3, with its audio started; nil when it isn't installed or has no
    /// audio driver that works.
    static let shared: SDL3Audio? = SDL3Audio()

    private init?() {
        guard let sdl = dlopen("libSDL3.so.0", RTLD_NOW | RTLD_LOCAL) else {
            HostLog.debug("audio: SDL3 isn't installed")
            return nil
        }
        var missing: [String] = []
        func bind<T>(_ name: String, _: T.Type) -> T {
            guard let symbol = dlsym(sdl, name) else {
                missing.append(name)
                return unsafeBitCast(SDL3Audio.missingFunction, to: T.self)
            }
            return unsafeBitCast(symbol, to: T.self)
        }
        initSubSystem = bind("SDL_InitSubSystem", (@convention(c) (UInt32) -> Bool).self)
        quitSubSystem = bind("SDL_QuitSubSystem", (@convention(c) (UInt32) -> Void).self)
        getError = bind("SDL_GetError", (@convention(c) () -> CString?).self)
        getCurrentAudioDriver = bind("SDL_GetCurrentAudioDriver", (@convention(c) () -> CString?).self)
        openAudioDevice = bind("SDL_OpenAudioDevice", (@convention(c) (UInt32, UnsafeRawPointer?) -> UInt32).self)
        closeAudioDevice = bind("SDL_CloseAudioDevice", (@convention(c) (UInt32) -> Void).self)
        setAudioDeviceGain = bind("SDL_SetAudioDeviceGain", (@convention(c) (UInt32, Float) -> Bool).self)
        createAudioStream = bind("SDL_CreateAudioStream", (@convention(c) (UnsafeRawPointer?, UnsafeRawPointer?) -> Pointer?).self)
        destroyAudioStream = bind("SDL_DestroyAudioStream", (@convention(c) (Pointer) -> Void).self)
        bindAudioStream = bind("SDL_BindAudioStream", (@convention(c) (UInt32, Pointer) -> Bool).self)
        unbindAudioStream = bind("SDL_UnbindAudioStream", (@convention(c) (Pointer) -> Void).self)
        putAudioStreamData = bind("SDL_PutAudioStreamData", (@convention(c) (Pointer, UnsafeRawPointer, Int32) -> Bool).self)
        getAudioStreamQueued = bind("SDL_GetAudioStreamQueued", (@convention(c) (Pointer) -> Int32).self)
        flushAudioStream = bind("SDL_FlushAudioStream", (@convention(c) (Pointer) -> Bool).self)
        clearAudioStream = bind("SDL_ClearAudioStream", (@convention(c) (Pointer) -> Bool).self)
        setAudioStreamGain = bind("SDL_SetAudioStreamGain", (@convention(c) (Pointer, Float) -> Bool).self)
        setAudioStreamFrequencyRatio = bind("SDL_SetAudioStreamFrequencyRatio", (@convention(c) (Pointer, Float) -> Bool).self)
        guard missing.isEmpty else {
            HostLog.debug("audio: SDL3 lacks \(missing.joined(separator: ", "))")
            return nil
        }
        // Counted: Cacao's own start of SDL for video is untouched.
        guard initSubSystem(Self.initAudio) else {
            HostLog.debug("audio: SDL3's audio didn't start: \(lastError)")
            return nil
        }
        HostLog.debug("audio: SDL3's \(getCurrentAudioDriver().map { String(cString: $0) } ?? "unknown") driver")
    }

    private static let missingFunction: @convention(c) () -> Void = { }

    /// What SDL last said went wrong.
    var lastError: String {
        getError().map { String(cString: $0) } ?? ""
    }

    /// Puts float samples into a stream.
    @discardableResult
    func put(_ stream: Pointer, _ samples: UnsafeBufferPointer<Float>) -> Bool {
        guard let base = samples.baseAddress, !samples.isEmpty else { return true }
        return putAudioStreamData(stream, base, Int32(samples.count * MemoryLayout<Float>.size))
    }
}
