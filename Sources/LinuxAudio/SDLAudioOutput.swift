import DynamicAudio
import Foundation
import LinuxHost
import RuntimeAudio

/// A sound decoded whole: 32-bit float at 48 kHz, interleaved.
final class DecodedSound: PlatformSound {

    let samples: [Float]

    let channels: Int

    init(samples: [Float], channels: Int) {
        self.samples = samples
        self.channels = channels
    }

    var frames: Int {
        samples.count / channels
    }

    var duration: Double {
        Double(frames) / Double(GStreamerDecoder.sampleRate)
    }
}

/// A sound decoded as it plays: each voice opens its own pipeline on the
/// file. Bytes the guest gave are kept in a file of their own until the
/// sound goes.
final class StreamedSound: PlatformSound {

    let path: String

    let channels: Int

    let duration: Double

    /// Whether `path` is a file made for this sound.
    let ownsFile: Bool

    init(path: String, channels: Int, duration: Double, ownsFile: Bool) {
        self.path = path
        self.channels = channels
        self.duration = duration
        self.ownsFile = ownsFile
    }

    deinit {
        if ownsFile {
            try? FileManager.default.removeItem(atPath: path)
        }
    }
}

/// One guest output: a logical SDL device, which SDL mixes every voice's
/// and stream's `SDL_AudioStream` into. The main loop keeps each voice
/// about a tenth of a second ahead, and asks streams for more; SDL's
/// thread runs no Swift. Main loop only.
final class SDLAudioOutput: PlatformAudioOutput {

    /// Interleaved stereo float, at the rate sounds are decoded to.
    static let format = SDL3Audio.Spec(format: SDL3Audio.f32, channels: 2, freq: Int32(GStreamerDecoder.sampleRate))

    /// How often the main loop feeds voices: 10 ms.
    static let pollInterval: Int64 = 10_000_000

    weak var owner: HostAudioOutput?

    let sdl: SDL3Audio

    let device: UInt32

    private(set) var state: AudioOutputState = .running

    private var voices: [ObjectIdentifier: SDLVoice] = [:]

    private var streams: [ObjectIdentifier: SDLStream] = [:]

    private var timer: MainLoop.TimerToken?

    init?(owner: HostAudioOutput, sdl: SDL3Audio) {
        var spec = Self.format
        let device = sdl.openAudioDevice(SDL3Audio.defaultPlayback, &spec)
        guard device != 0 else {
            HostLog.debug("audio: no device: \(sdl.lastError)")
            return nil
        }
        self.owner = owner
        self.sdl = sdl
        self.device = device
    }

    deinit {
        close()
    }

    /// Feeds every voice and checks every stream, while there are any.
    private func poll() {
        timer = nil
        for voice in Array(voices.values) {
            voice.feed()
        }
        for stream in Array(streams.values) {
            stream.check()
        }
        schedule()
    }

    private func schedule() {
        guard timer == nil, !voices.isEmpty || !streams.isEmpty else { return }
        timer = MainLoop.shared.schedule(after: Self.pollInterval) { [weak self] in
            self?.poll()
        }
    }

    // MARK: PlatformAudioOutput

    func resume() {
        // Only a browser waits for a user action.
    }

    func setVolume(_ volume: Float) {
        _ = sdl.setAudioDeviceGain(device, volume)
    }

    func setMixesWithOthers(_ mixes: Bool) {
        // The desktop's sound server always mixes apps.
    }

    func play(_ sound: any PlatformSound, volume: Float, pan: Float, rate: Float, loops: Int32,
              finished: @escaping () -> Void) -> (any PlatformVoice)? {
        let source: SDLVoice.Source
        switch sound {
        case let decoded as DecodedSound:
            source = .samples(decoded)
        case let streamed as StreamedSound:
            guard let gst = GStreamerDecoder.shared,
                  let pipeline = DecodingPipeline(gst, path: streamed.path) else { return nil }
            source = .pipeline(streamed, pipeline)
        default:
            return nil
        }
        var spec = Self.format
        guard let stream = sdl.createAudioStream(&spec, &spec) else { return nil }
        let voice = SDLVoice(output: self, stream: stream, source: source, loops: loops)
        let key = ObjectIdentifier(voice)
        voice.finished = { [weak self] in
            self?.voices[key] = nil
            finished()
        }
        voices[key] = voice
        voice.start(volume: volume, pan: pan, rate: rate)
        schedule()
        return voice
    }

    func makeStream(sampleRate: Int, channels: Int, low: @escaping () -> Void) -> (any PlatformStream)? {
        guard let stream = SDLStream(output: self, sampleRate: sampleRate, channels: channels, low: low) else {
            return nil
        }
        let key = ObjectIdentifier(stream)
        stream.closed = { [weak self] in
            self?.streams[key] = nil
        }
        streams[key] = stream
        schedule()
        return stream
    }

    func close() {
        if let timer {
            MainLoop.shared.cancel(timer)
            self.timer = nil
        }
        voices.values.forEach { $0.discard() }
        voices = [:]
        streams.values.forEach { $0.discard() }
        streams = [:]
        guard state != .unavailable else { return }
        state = .unavailable
        sdl.closeAudioDevice(device)
    }
}

/// A sound playing: an `SDL_AudioStream` of stereo float, fed from the
/// main loop with the voice's pan applied; SDL applies its volume (the
/// stream's gain) and its rate (the stream's frequency ratio). Pausing
/// takes it off the device. Main loop only.
final class SDLVoice: PlatformVoice {

    enum Source {
        case samples(DecodedSound)
        case pipeline(StreamedSound, DecodingPipeline)
    }

    /// What's kept queued: a tenth of a second.
    static let ahead = GStreamerDecoder.sampleRate / 10

    /// The most put at once.
    static let chunk = 2048

    /// How long a pipeline may give nothing before the voice ends.
    static let stallLimit: Int64 = 5_000_000_000

    private unowned let output: SDLAudioOutput

    private let stream: UnsafeMutableRawPointer

    private var source: Source

    /// Times it starts again after this one; −1 for ever.
    private var loops: Int32

    /// The next frame of a decoded sound.
    private var position = 0

    /// Whether this time through gave any samples: a sound with none
    /// doesn't loop for ever.
    private var gaveSamples = false

    /// When a pipeline last gave samples.
    private var lastSamples = MainLoop.now()

    private var pan: Float = 0

    private var paused = false

    /// Whether the source has nothing more to put.
    private var exhausted = false

    private(set) var isDone = false

    var finished: (() -> Void)?

    init(output: SDLAudioOutput, stream: UnsafeMutableRawPointer, source: Source, loops: Int32) {
        self.output = output
        self.stream = stream
        self.source = source
        self.loops = loops
    }

    private var sdl: SDL3Audio {
        output.sdl
    }

    private var channels: Int {
        switch source {
        case .samples(let sound): sound.channels
        case .pipeline(let sound, _): sound.channels
        }
    }

    func start(volume: Float, pan: Float, rate: Float) {
        self.pan = pan
        _ = sdl.setAudioStreamGain(stream, volume)
        _ = sdl.setAudioStreamFrequencyRatio(stream, rate)
        feed()
        guard !isDone else { return }
        _ = sdl.bindAudioStream(output.device, stream)
    }

    /// Frames waiting in the stream.
    private var queuedFrames: Int {
        Int(sdl.getAudioStreamQueued(stream)) / (2 * MemoryLayout<Float>.size)
    }

    /// Keeps it a tenth of a second ahead, and ends it once SDL has taken
    /// the last of it.
    func feed() {
        guard !isDone, !paused else { return }
        if !exhausted {
            while queuedFrames < Self.ahead, let samples = next() {
                put(samples)
            }
            if exhausted {
                // What SDL holds back to resample, it gives up now.
                _ = sdl.flushAudioStream(stream)
            }
        }
        if exhausted, queuedFrames == 0 {
            finish()
        }
    }

    /// The next samples, in the sound's channels; nil when there are none
    /// yet, or none left.
    private func next() -> [Float]? {
        switch source {
        case .samples(let sound):
            if position >= sound.frames {
                guard restart() else { return nil }
                position = 0
            }
            let count = min(Self.chunk, sound.frames - position)
            let start = position * sound.channels
            position += count
            gaveSamples = true
            return Array(sound.samples[start..<(start + count * sound.channels)])
        case .pipeline(let sound, let pipeline):
            if let samples = pipeline.pull(timeout: 0) {
                gaveSamples = true
                lastSamples = MainLoop.now()
                return samples
            }
            if pipeline.isAtEnd {
                guard restart(), let gst = GStreamerDecoder.shared,
                      let again = DecodingPipeline(gst, path: sound.path) else {
                    exhausted = true
                    return nil
                }
                source = .pipeline(sound, again)
                lastSamples = MainLoop.now()
            } else if MainLoop.now() - lastSamples > Self.stallLimit {
                HostLog.debug("audio: a sound stopped decoding")
                exhausted = true
            }
            return nil
        }
    }

    /// Whether it plays again, counting the loop.
    private func restart() -> Bool {
        guard loops != 0, gaveSamples else {
            exhausted = true
            return false
        }
        if loops > 0 {
            loops -= 1
        }
        gaveSamples = false
        return true
    }

    /// Puts samples into the stream as stereo, panned: equal power for a
    /// mono sound, balance for a stereo one.
    private func put(_ samples: [Float]) {
        let angle = (Double(pan) + 1) * .pi / 4
        var stereo = [Float](repeating: 0, count: samples.count / channels * 2)
        if channels == 1 {
            let left = Float(cos(angle)), right = Float(sin(angle))
            for (index, sample) in samples.enumerated() {
                stereo[2 * index] = sample * left
                stereo[2 * index + 1] = sample * right
            }
        } else {
            let left = min(1, 1 - pan), right = min(1, 1 + pan)
            for index in 0..<(samples.count / 2) {
                stereo[2 * index] = samples[2 * index] * left
                stereo[2 * index + 1] = samples[2 * index + 1] * right
            }
        }
        stereo.withUnsafeBufferPointer { _ = sdl.put(stream, $0) }
    }

    private func finish() {
        guard !isDone else { return }
        isDone = true
        tearDown()
        let finished = self.finished
        self.finished = nil
        finished?()
    }

    private func tearDown() {
        sdl.destroyAudioStream(stream)
        // Its pipeline closes as it goes.
        if case .pipeline(let sound, _) = source {
            source = .samples(DecodedSound(samples: [], channels: sound.channels))
        }
    }

    /// The output went: no word to anyone.
    func discard() {
        guard !isDone else { return }
        isDone = true
        finished = nil
        tearDown()
    }

    // MARK: PlatformVoice

    var isPlaying: Bool {
        !isDone && !paused
    }

    func setPaused(_ paused: Bool) {
        guard !isDone, paused != self.paused else { return }
        self.paused = paused
        if paused {
            sdl.unbindAudioStream(stream)
        } else {
            _ = sdl.bindAudioStream(output.device, stream)
            feed()
        }
    }

    func setVolume(_ volume: Float) {
        guard !isDone else { return }
        _ = sdl.setAudioStreamGain(stream, volume)
    }

    /// From the next samples put: within a tenth of a second.
    func setPan(_ pan: Float) {
        self.pan = pan
    }

    func setRate(_ rate: Float) {
        guard !isDone else { return }
        _ = sdl.setAudioStreamFrequencyRatio(stream, rate)
    }

    func stop() {
        finish()
    }
}

/// A guest's queue of 16-bit PCM: an `SDL_AudioStream` from its format to
/// the device's, holding at most a fifth of a second. Main loop only.
final class SDLStream: PlatformStream {

    private unowned let output: SDLAudioOutput

    private let stream: UnsafeMutableRawPointer

    let channels: Int

    let capacity: Int

    private let low: () -> Void

    /// Whether it asked for more since it was last written to.
    private var asked = false

    private var paused = false

    private var isClosed = false

    var closed: (() -> Void)?

    init?(output: SDLAudioOutput, sampleRate: Int, channels: Int, low: @escaping () -> Void) {
        var source = SDL3Audio.Spec(format: SDL3Audio.s16, channels: Int32(channels), freq: Int32(sampleRate))
        var destination = SDLAudioOutput.format
        guard let stream = output.sdl.createAudioStream(&source, &destination) else { return nil }
        self.output = output
        self.stream = stream
        self.channels = channels
        self.capacity = sampleRate / 5
        self.low = low
        _ = output.sdl.bindAudioStream(output.device, stream)
    }

    private var sdl: SDL3Audio {
        output.sdl
    }

    /// Asks for more once it falls below half.
    func check() {
        guard !isClosed, !paused, !asked, queuedFrames < capacity / 2 else { return }
        asked = true
        low()
    }

    /// The stream went with its output: no word to anyone.
    func discard() {
        guard !isClosed else { return }
        isClosed = true
        closed = nil
        sdl.destroyAudioStream(stream)
    }

    // MARK: PlatformStream

    func write(_ samples: [UInt8]) -> Int {
        guard !isClosed else { return 0 }
        let frameSize = 2 * channels
        let frames = min(samples.count / frameSize, max(capacity - queuedFrames, 0))
        guard frames > 0 else { return 0 }
        samples.withUnsafeBytes {
            _ = sdl.putAudioStreamData(stream, $0.baseAddress!, Int32(frames * frameSize))
        }
        asked = false
        return frames
    }

    /// Frames still to play, in the stream's own format.
    var queuedFrames: Int {
        guard !isClosed else { return 0 }
        return Int(sdl.getAudioStreamQueued(stream)) / (2 * channels)
    }

    func setPaused(_ paused: Bool) {
        guard !isClosed, paused != self.paused else { return }
        self.paused = paused
        if paused {
            sdl.unbindAudioStream(stream)
        } else {
            _ = sdl.bindAudioStream(output.device, stream)
        }
    }

    func setVolume(_ volume: Float) {
        guard !isClosed else { return }
        _ = sdl.setAudioStreamGain(stream, volume)
    }

    func clear() {
        guard !isClosed else { return }
        _ = sdl.clearAudioStream(stream)
    }

    func close() {
        guard !isClosed else { return }
        let closed = self.closed
        discard()
        closed?()
    }
}
