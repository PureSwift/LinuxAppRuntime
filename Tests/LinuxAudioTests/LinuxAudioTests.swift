import DynamicAudio
import DynamicFiles
import DynamicRuntime
import Foundation
import LinuxHost
import RuntimeAudio
import RuntimeNative
import Testing
@testable import LinuxAudio

/// SDL's `disk` driver, which writes the mix to a file in real time, set
/// before anything starts SDL's audio: 48 kHz stereo float, read back to
/// check what each voice and stream sounds like.
enum DiskDriver {

    static let file = NSTemporaryDirectory() + "/linux-audio-tests-\(getpid()).raw"

    static let isAvailable: Bool = {
        setenv("SDL_AUDIO_DRIVER", "disk", 1)
        setenv("SDL_AUDIO_DISK_OUTPUT_FILE", file, 1)
        setenv("SDL_AUDIO_FORMAT", "F32", 1)
        setenv("SDL_AUDIO_CHANNELS", "2", 1)
        setenv("SDL_AUDIO_FREQUENCY", "48000", 1)
        return LinuxAudio.isAvailable
    }()
}

/// What an output played: its frames, left and right.
struct Rendered {

    let left: [Float]

    let right: [Float]

    init(file: String) {
        let bytes = (try? Data(contentsOf: URL(fileURLWithPath: file))) ?? Data()
        let samples = bytes.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        left = stride(from: 0, to: samples.count - 1, by: 2).map { samples[$0] }
        right = stride(from: 1, to: samples.count, by: 2).map { samples[$0] }
    }

    /// The frames from the first that isn't silent to the last.
    var active: Range<Int> {
        let loud = { (index: Int) in abs(left[index]) + abs(right[index]) > 0.01 }
        guard let first = left.indices.first(where: loud), let last = left.indices.last(where: loud) else { return 0..<0 }
        return first..<(last + 1)
    }

    /// Seconds of sound.
    var seconds: Double {
        Double(active.count) / 48000
    }

    static func rms(_ samples: ArraySlice<Float>) -> Double {
        guard !samples.isEmpty else { return 0 }
        return (samples.reduce(0) { $0 + Double($1 * $1) } / Double(samples.count)).squareRoot()
    }

    var leftRMS: Double {
        Self.rms(left[active])
    }

    var rightRMS: Double {
        Self.rms(right[active])
    }
}

/// The guest's side of an output, called in process: this host links
/// AppRuntime without its guest exports, so `AudioEngine` can't reach it
/// here. The same calls, with the same callbacks.
final class Engine {

    /// The output keeps its delegate; the delegate doesn't keep the engine.
    final class Relay: AudioOutputDelegate {
        weak var engine: Engine?
        func didChangeState(_ state: Int32) {}
        func didFinish(_ voice: Int32) {
            engine?.finishing.removeValue(forKey: voice)?()
        }
    }

    final class Loaded: SoundLoadCallback {
        let completion: (Result<any Sound, AudioError>) -> Void
        init(_ completion: @escaping (Result<any Sound, AudioError>) -> Void) {
            self.completion = completion
        }
        func didLoad(_ sound: any Sound) {
            completion(.success(sound))
        }
        func didFail(_ code: Int32) {
            completion(.failure(AudioError(rawValue: code) ?? .unavailable))
        }
    }

    let output: HostAudioOutput

    var finishing: [Int32: () -> Void] = [:]

    init() {
        let relay = Relay()
        output = HostAudioOutput.make(relay)
        relay.engine = self
    }

    var state: AudioOutputState {
        AudioOutputState(rawValue: output.state()) ?? .unavailable
    }

    var volume: Float = 1 {
        didSet { output.setVolume(volume) }
    }

    func decode(_ bytes: [UInt8], streaming: Bool = false, completion: @escaping (Result<any Sound, AudioError>) -> Void) {
        output.decode(bytes, streaming: streaming, callback: Loaded(completion))
    }

    func load(_ path: String, streaming: Bool = false, completion: @escaping (Result<any Sound, AudioError>) -> Void) {
        output.load(FileDirectory.bundle.rawValue, path: path, streaming: streaming, callback: Loaded(completion))
    }

    @discardableResult
    func play(_ sound: any Sound, volume: Float = 1, pan: Float = 0, rate: Float = 1, loops: Int = 0,
              onFinish: (() -> Void)? = nil) -> (any Voice)? {
        let voice = output.play(sound, volume: volume, pan: pan, rate: rate, loops: Int32(loops))
        if let voice, let onFinish {
            finishing[voice.identifier()] = onFinish
        }
        return voice
    }

    func makeStream(sampleRate: Int, channels: Int) throws -> Stream {
        Stream(try #require(output.makeStream(Int32(sampleRate), channels: Int32(channels))))
    }

    /// A stream of 16-bit samples.
    final class Stream: AudioStreamDelegate {
        let stream: any AudioStream
        var onNeedsFrames: ((Int) -> Void)?
        init(_ stream: any AudioStream) {
            self.stream = stream
            stream.setDelegate(self)
        }
        func needsFrames(_ frames: Int32) {
            onNeedsFrames?(Int(frames))
        }
        var capacity: Int { Int(stream.capacity()) }
        var queuedFrames: Int { Int(stream.queuedFrames()) }
        func write(_ samples: [Int16]) -> Int {
            Int(stream.write(samples.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] }))
        }
    }
}

@Suite(.serialized, .enabled(if: DiskDriver.isAvailable, "SDL3's audio or GStreamer isn't here"))
final class LinuxAudioTests {

    let root: String

    init() throws {
        root = NSTemporaryDirectory() + "/linux-audio-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        NativeRuntime.shared.capabilities = nil
        HostAudioOutput.reset()
        LinuxAudio.capabilityOverride = true
        LinuxAudio.configure()
        let root = self.root
        // The bundle is the test's directory; as `HostFiles` does, a file
        // that isn't there is not found.
        HostAudioOutput.findFile = { _, path throws(FileError) in
            let found = root + "/" + path
            guard FileManager.default.fileExists(atPath: found) else { throw .notFound }
            return found
        }
        HostAudioModule.register(in: NativeRuntime.shared)
    }

    deinit {
        HostAudioOutput.reset()
        LinuxAudio.capabilityOverride = nil
        try? FileManager.default.removeItem(atPath: root)
    }

    // MARK: Helpers

    /// Runs the main loop until `done`, for up to `seconds`.
    func run(for seconds: Double = 5, until done: () -> Bool) {
        var expired = false
        let timer = MainLoop.shared.schedule(after: Int64(seconds * 1e9)) { expired = true }
        defer { MainLoop.shared.cancel(timer) }
        MainLoop.shared.run { done() || expired }
    }

    func wait(_ seconds: Double) {
        run(for: seconds) { false }
    }

    /// A mono 16-bit WAV of a 440 Hz tone at half of full scale.
    static func tone(seconds: Double, rate: Int = 48000) -> [UInt8] {
        let samples = Int(Double(rate) * seconds)
        var bytes: [UInt8] = []
        func append(_ value: UInt32, _ size: Int) {
            for index in 0..<size { bytes.append(UInt8(truncatingIfNeeded: value >> (8 * index))) }
        }
        bytes += Array("RIFF".utf8); append(UInt32(36 + samples * 2), 4); bytes += Array("WAVE".utf8)
        bytes += Array("fmt ".utf8); append(16, 4); append(1, 2); append(1, 2); append(UInt32(rate), 4)
        append(UInt32(rate * 2), 4); append(2, 2); append(16, 2)
        bytes += Array("data".utf8); append(UInt32(samples * 2), 4)
        for index in 0..<samples {
            let value = Int16(16384 * sin(2 * Double.pi * 440 * Double(index) / Double(rate)))
            append(UInt32(UInt16(bitPattern: value)), 2)
        }
        return bytes
    }

    /// A sound decoded from bytes.
    func sound(_ engine: Engine, _ bytes: [UInt8], streaming: Bool = false) throws -> any Sound {
        var result: Result<any Sound, AudioError>?
        engine.decode(bytes, streaming: streaming) { result = $0 }
        run { result != nil }
        return try #require(result).get()
    }

    /// What an output played while `body` ran, read once it closed.
    func render(_ body: (Engine) throws -> Void) rethrows -> Rendered {
        try {
            let engine = Engine()
            #expect(engine.state == .running)
            try body(engine)
            // SDL's own buffer reaches the file before the output closes.
            withExtendedLifetime(engine) { wait(0.2) }
        }()
        return Rendered(file: DiskDriver.file)
    }

    /// Plays a sound to its end.
    func playToEnd(_ engine: Engine, _ sound: any Sound, volume: Float = 1, pan: Float = 0, rate: Float = 1, loops: Int = 0) {
        var finished = 0
        let voice = engine.play(sound, volume: volume, pan: pan, rate: rate, loops: loops) { finished += 1 }
        #expect(voice != nil)
        run { finished > 0 }
        #expect(finished == 1)
    }

    // MARK: Decoding

    @Test func decodesAWav() throws {
        let engine = Engine()
        let decoded = try sound(engine, Self.tone(seconds: 0.25, rate: 22050))
        #expect(abs(decoded.duration() - 0.25) < 0.01)
        #expect(decoded.channels() == 1)
        #expect(!decoded.isStreaming())
    }

    @Test func refusesBytesThatArentSound() {
        let engine = Engine()
        var result: Result<any Sound, AudioError>?
        engine.decode(Array("this is not a sound at all, only some words".utf8)) { result = $0 }
        run { result != nil }
        #expect(result.map { if case .failure(.unsupportedFormat) = $0 { true } else { false } } == true)
    }

    @Test func aMissingFileIsNotFound() {
        let engine = Engine()
        var result: Result<any Sound, AudioError>?
        engine.load("missing.wav") { result = $0 }
        run { result != nil }
        #expect(result.map { if case .failure(.notFound) = $0 { true } else { false } } == true)
    }

    // MARK: Voices

    @Test func aCentredMonoSoundIsInBothEars() throws {
        let rendered = try render { engine in
            playToEnd(engine, try sound(engine, Self.tone(seconds: 0.2)))
        }
        // Half of full scale is 0.354 RMS; each side gets cos(π/4) of it.
        #expect(abs(rendered.leftRMS - 0.25) < 0.02)
        #expect(abs(rendered.rightRMS - 0.25) < 0.02)
        #expect(abs(rendered.seconds - 0.2) < 0.02)
    }

    @Test func panPutsAMonoSoundOnOneSide() throws {
        let left = try render { engine in
            playToEnd(engine, try sound(engine, Self.tone(seconds: 0.2)), pan: -1)
        }
        #expect(abs(left.leftRMS - 0.354) < 0.02)
        #expect(left.rightRMS < 0.01)
        let right = try render { engine in
            playToEnd(engine, try sound(engine, Self.tone(seconds: 0.2)), pan: 1)
        }
        #expect(right.leftRMS < 0.01)
        #expect(abs(right.rightRMS - 0.354) < 0.02)
    }

    @Test func volumeScalesTheVoiceAndTheOutput() throws {
        let voice = try render { engine in
            playToEnd(engine, try sound(engine, Self.tone(seconds: 0.2)), volume: 0.5)
        }
        #expect(abs(voice.leftRMS - 0.125) < 0.015)
        let output = try render { engine in
            engine.volume = 0.5
            playToEnd(engine, try sound(engine, Self.tone(seconds: 0.2)))
        }
        #expect(abs(output.leftRMS - 0.125) < 0.015)
    }

    @Test func loopsPlayItAgain() throws {
        let rendered = try render { engine in
            playToEnd(engine, try sound(engine, Self.tone(seconds: 0.1)), loops: 2)
        }
        #expect(abs(rendered.seconds - 0.3) < 0.02)
    }

    @Test func rateChangesHowLongItLasts() throws {
        let rendered = try render { engine in
            playToEnd(engine, try sound(engine, Self.tone(seconds: 0.2)), rate: 2)
        }
        #expect(abs(rendered.seconds - 0.1) < 0.02)
    }

    @Test func stopEndsAVoiceThatLoopsForEver() throws {
        let engine = Engine()
        let looping = try sound(engine, Self.tone(seconds: 0.05))
        var finished = 0
        let voice = try #require(engine.play(looping, loops: -1) { finished += 1 })
        wait(0.2)
        #expect(voice.isPlaying())
        #expect(finished == 0)
        voice.stop()
        run { finished > 0 }
        #expect(finished == 1)
        #expect(!voice.isPlaying())
        #expect(HostAudioOutput.voiceCount == 0)
    }

    @Test func pausingHoldsItsPlace() throws {
        let engine = Engine()
        let tone = try sound(engine, Self.tone(seconds: 0.2))
        var finished = false
        let voice = try #require(engine.play(tone) { finished = true })
        voice.setPaused(true)
        wait(0.4)
        #expect(!finished, "a paused voice doesn't run out")
        #expect(!voice.isPlaying())
        voice.setPaused(false)
        run { finished }
        #expect(finished)
    }

    @Test func aStreamingSoundPlaysFromItsFile() throws {
        try Data(Self.tone(seconds: 0.3)).write(to: URL(fileURLWithPath: root + "/music.wav"))
        let rendered = try render { engine in
            var result: Result<any Sound, AudioError>?
            engine.load("music.wav", streaming: true) { result = $0 }
            run { result != nil }
            let music = try #require(result).get()
            #expect(music.isStreaming())
            #expect(abs(music.duration() - 0.3) < 0.01)
            playToEnd(engine, music, loops: 1)
        }
        #expect(abs(rendered.seconds - 0.6) < 0.03)
        #expect(abs(rendered.leftRMS - 0.25) < 0.02)
    }

    // MARK: Streams

    @Test func aStreamPlaysWhatsWrittenAndAsksForMore() throws {
        let rendered = try render { engine in
            let stream = try engine.makeStream(sampleRate: 24000, channels: 1)
            #expect(stream.capacity == 4800)
            var asked: [Int] = []
            stream.onNeedsFrames = { asked.append($0) }
            let samples = (0..<4800).map { Int16(16384 * sin(2 * Double.pi * 440 * Double($0) / 24000)) }
            #expect(stream.write(samples) == 4800)
            #expect(stream.write(samples) == 0, "it's full")
            run { !asked.isEmpty }
            #expect(asked.count == 1)
            #expect(stream.queuedFrames < 2400)
            run(for: 1) { stream.queuedFrames == 0 }
        }
        // SDL copies a mono stream to both sides.
        #expect(abs(rendered.seconds - 0.2) < 0.03)
        #expect(abs(rendered.leftRMS - 0.354) < 0.03)
    }

    // MARK: The capability

    @Test func withoutTheCapabilityThereIsNoSound() {
        LinuxAudio.capabilityOverride = false
        let engine = Engine()
        #expect(engine.state == .unavailable)
        #expect(LinuxAudio.platform.lastOutput == nil || LinuxAudio.platform.lastOutput?.state == .unavailable)
    }
}
