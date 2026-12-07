#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import LinuxHost

/// The part of GStreamer that decodes sound to samples, opened at run
/// time: a pipeline from a file through `decodebin` to an `appsink` of
/// 32-bit float at 48 kHz, one or two channels. `LinuxMedia` opens the
/// same libraries for its players; each keeps its own bindings.
final class GStreamerDecoder {

    typealias Pointer = UnsafeMutableRawPointer

    typealias CString = UnsafePointer<CChar>

    /// What sounds are decoded to.
    static let sampleRate = 48000

    let parseLaunch: @convention(c) (CString, UnsafeMutablePointer<Pointer?>?) -> Pointer?
    let binGetByName: @convention(c) (Pointer, CString) -> Pointer?
    let objectUnref: @convention(c) (Pointer) -> Void
    let elementSetState: @convention(c) (Pointer, Int32) -> Int32
    let elementGetState: @convention(c) (Pointer, UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?, UInt64) -> Int32
    let elementQueryDuration: @convention(c) (Pointer, Int32, UnsafeMutablePointer<Int64>?) -> Int32
    let miniObjectUnref: @convention(c) (Pointer) -> Void
    let sampleGetBuffer: @convention(c) (Pointer) -> Pointer?
    let sampleGetCaps: @convention(c) (Pointer) -> Pointer?
    let capsGetStructure: @convention(c) (Pointer, UInt32) -> Pointer?
    let structureGetInt: @convention(c) (Pointer, CString, UnsafeMutablePointer<Int32>) -> Int32
    let bufferMap: @convention(c) (Pointer, Pointer, Int32) -> Int32
    let bufferUnmap: @convention(c) (Pointer, Pointer) -> Void
    let errorFree: @convention(c) (Pointer) -> Void
    let appSinkTryPullSample: @convention(c) (Pointer, UInt64) -> Pointer?
    let appSinkTryPullPreroll: @convention(c) (Pointer, UInt64) -> Pointer?
    let appSinkIsEOS: @convention(c) (Pointer) -> Int32

    /// GstState and GstStateChangeReturn; GST_FORMAT_TIME; GST_MAP_READ;
    /// and a `GstMapInfo`'s size, `data` and `size`, as `LinuxMedia`'s
    /// binding has them, checked against GStreamer 1.26.
    static let null: Int32 = 1, paused: Int32 = 3, playing: Int32 = 4, changeFailure: Int32 = 0
    static let formatTime: Int32 = 3, mapRead: Int32 = 1
    static let mapInfoSize = 104, mapDataOffset = 16, mapSizeOffset = 24

    /// How long a decode waits for GStreamer before giving up.
    static let timeout: UInt64 = 10_000_000_000

    static let shared: GStreamerDecoder? = GStreamerDecoder()

    private init?() {
        let names = ["libgstreamer-1.0.so.0", "libgstapp-1.0.so.0", "libglib-2.0.so.0"]
        let libraries = names.map { dlopen($0, RTLD_NOW | RTLD_LOCAL) }
        guard let gst = libraries[0], let app = libraries[1], let glib = libraries[2] else {
            HostLog.debug("audio: GStreamer isn't installed")
            return nil
        }
        var missing: [String] = []
        func bind<T>(_ library: Pointer, _ name: String, _: T.Type) -> T {
            guard let symbol = dlsym(library, name) else {
                missing.append(name)
                return unsafeBitCast(GStreamerDecoder.missingFunction, to: T.self)
            }
            return unsafeBitCast(symbol, to: T.self)
        }
        let initCheck = bind(gst, "gst_init_check", (@convention(c) (Pointer?, Pointer?, UnsafeMutablePointer<Pointer?>?) -> Int32).self)
        parseLaunch = bind(gst, "gst_parse_launch", (@convention(c) (CString, UnsafeMutablePointer<Pointer?>?) -> Pointer?).self)
        binGetByName = bind(gst, "gst_bin_get_by_name", (@convention(c) (Pointer, CString) -> Pointer?).self)
        objectUnref = bind(gst, "gst_object_unref", (@convention(c) (Pointer) -> Void).self)
        elementSetState = bind(gst, "gst_element_set_state", (@convention(c) (Pointer, Int32) -> Int32).self)
        elementGetState = bind(gst, "gst_element_get_state",
                               (@convention(c) (Pointer, UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?, UInt64) -> Int32).self)
        elementQueryDuration = bind(gst, "gst_element_query_duration", (@convention(c) (Pointer, Int32, UnsafeMutablePointer<Int64>?) -> Int32).self)
        miniObjectUnref = bind(gst, "gst_mini_object_unref", (@convention(c) (Pointer) -> Void).self)
        sampleGetBuffer = bind(gst, "gst_sample_get_buffer", (@convention(c) (Pointer) -> Pointer?).self)
        sampleGetCaps = bind(gst, "gst_sample_get_caps", (@convention(c) (Pointer) -> Pointer?).self)
        capsGetStructure = bind(gst, "gst_caps_get_structure", (@convention(c) (Pointer, UInt32) -> Pointer?).self)
        structureGetInt = bind(gst, "gst_structure_get_int", (@convention(c) (Pointer, CString, UnsafeMutablePointer<Int32>) -> Int32).self)
        bufferMap = bind(gst, "gst_buffer_map", (@convention(c) (Pointer, Pointer, Int32) -> Int32).self)
        bufferUnmap = bind(gst, "gst_buffer_unmap", (@convention(c) (Pointer, Pointer) -> Void).self)
        errorFree = bind(glib, "g_error_free", (@convention(c) (Pointer) -> Void).self)
        appSinkTryPullSample = bind(app, "gst_app_sink_try_pull_sample", (@convention(c) (Pointer, UInt64) -> Pointer?).self)
        appSinkTryPullPreroll = bind(app, "gst_app_sink_try_pull_preroll", (@convention(c) (Pointer, UInt64) -> Pointer?).self)
        appSinkIsEOS = bind(app, "gst_app_sink_is_eos", (@convention(c) (Pointer) -> Int32).self)
        guard missing.isEmpty else {
            HostLog.debug("audio: GStreamer lacks \(missing.joined(separator: ", "))")
            return nil
        }
        var error: Pointer?
        guard initCheck(nil, nil, &error) != 0 else {
            if let error { errorFree(error) }
            return nil
        }
    }

    private static let missingFunction: @convention(c) () -> Void = { }

    /// The pipeline for a file: `channels` is the sound's, or one or two.
    static func description(for path: String) -> String {
        let quoted = path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "filesrc location=\"\(quoted)\" ! decodebin ! audioconvert ! audioresample"
            + " ! audio/x-raw,format=F32LE,layout=interleaved,rate=\(sampleRate),channels=[1,2]"
            + " ! appsink name=sink sync=false max-buffers=16"
    }
}

/// One file being decoded: its pipeline, pulled from its `appsink`.
final class DecodingPipeline {

    let gst: GStreamerDecoder

    private let pipeline: GStreamerDecoder.Pointer

    private let sink: GStreamerDecoder.Pointer

    /// 1 or 2.
    let channels: Int

    /// Seconds; 0 when GStreamer can't say.
    let duration: Double

    /// Starts decoding `path`; nil when it isn't sound GStreamer reads.
    init?(_ gst: GStreamerDecoder, path: String) {
        guard let pipeline = GStreamerDecoder.description(for: path).withCString({ gst.parseLaunch($0, nil) }) else {
            return nil
        }
        guard let sink = "sink".withCString({ gst.binGetByName(pipeline, $0) }) else {
            gst.objectUnref(pipeline)
            return nil
        }
        self.gst = gst
        self.pipeline = pipeline
        self.sink = sink
        // Paused, it reads as far as its first samples: a file that isn't
        // sound fails here.
        _ = gst.elementSetState(pipeline, GStreamerDecoder.paused)
        guard gst.elementGetState(pipeline, nil, nil, GStreamerDecoder.timeout) != GStreamerDecoder.changeFailure,
              let preroll = gst.appSinkTryPullPreroll(sink, GStreamerDecoder.timeout) else {
            _ = gst.elementSetState(pipeline, GStreamerDecoder.null)
            gst.objectUnref(sink)
            gst.objectUnref(pipeline)
            return nil
        }
        var channels: Int32 = 1
        if let caps = gst.sampleGetCaps(preroll), let structure = gst.capsGetStructure(caps, 0) {
            _ = "channels".withCString { gst.structureGetInt(structure, $0, &channels) }
        }
        gst.miniObjectUnref(preroll)
        self.channels = Int(min(max(channels, 1), 2))
        var nanoseconds: Int64 = 0
        duration = gst.elementQueryDuration(pipeline, GStreamerDecoder.formatTime, &nanoseconds) != 0 && nanoseconds > 0
            ? Double(nanoseconds) / 1e9 : 0
        _ = gst.elementSetState(pipeline, GStreamerDecoder.playing)
    }

    deinit {
        _ = gst.elementSetState(pipeline, GStreamerDecoder.null)
        gst.objectUnref(sink)
        gst.objectUnref(pipeline)
    }

    /// Whether it has given its last samples.
    var isAtEnd: Bool {
        gst.appSinkIsEOS(sink) != 0
    }

    /// The next samples, interleaved, waiting up to `timeout` nanoseconds;
    /// nil at the end, or when none came in time.
    func pull(timeout: UInt64) -> [Float]? {
        guard let sample = gst.appSinkTryPullSample(sink, timeout) else { return nil }
        defer { gst.miniObjectUnref(sample) }
        guard let buffer = gst.sampleGetBuffer(sample) else { return [] }
        let info = UnsafeMutableRawPointer.allocate(byteCount: GStreamerDecoder.mapInfoSize, alignment: 8)
        defer { info.deallocate() }
        guard gst.bufferMap(buffer, info, GStreamerDecoder.mapRead) != 0 else { return [] }
        defer { gst.bufferUnmap(buffer, info) }
        guard let data = info.load(fromByteOffset: GStreamerDecoder.mapDataOffset, as: UnsafeRawPointer?.self) else { return [] }
        let size = info.load(fromByteOffset: GStreamerDecoder.mapSizeOffset, as: Int.self)
        let count = size / MemoryLayout<Float>.size
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: count))
    }

    /// Everything left; nil when it stopped short of the end.
    func readAll() -> [Float]? {
        var samples: [Float] = []
        while let chunk = pull(timeout: GStreamerDecoder.timeout) {
            samples += chunk
        }
        return isAtEnd ? samples : nil
    }
}
