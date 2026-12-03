import CFontConfig
import DynamicFonts
import FreeTypeSwift
import HarfBuzzSwift
import RuntimeFonts

// FreeType has its own types by these names.
typealias GlyphOutline = DynamicFonts.GlyphOutline
typealias GlyphImage = DynamicFonts.GlyphImage

/// Fonts over FreeType, HarfBuzz and Fontconfig: the Linux host's engine,
/// and any other host's that has those libraries.
///
/// ```swift
/// HostFontFace.engine = FreeTypeFontEngine()
/// HostFontsModule.register(in: runtime)
/// ```
///
/// Fontconfig finds fonts by name and the fallbacks for characters a face
/// lacks; FreeType gives metrics, images and outlines; HarfBuzz shapes.
/// Main thread only.
///
/// A line whose first run is right to left is laid out right to left, run
/// by run; a line that mixes directions isn't reordered as a bidi algorithm
/// would.
public final class FreeTypeFontEngine: FontEngine {

    let library: FreeTypeLibrary

    /// The faces in registered files, by normalized PostScript, family and
    /// full name.
    private var catalog: [String: FontFile] = [:]

    /// Every face made, by file, face index, size and scale, so a fallback
    /// is the same object each time shaping uses it.
    private var faces: [String: FreeTypeEngineFace] = [:]

    public init?() {
        guard let library = try? FreeTypeLibrary(), FcInit() != 0 else { return nil }
        self.library = library
    }

    // MARK: FontEngine

    public func makeFace(name: String?, size: Float, scale: Float, weight: Typeface.Weight, design: Typeface.Design)
        -> (any EngineFace)? {
        let file: FontFile
        if let name {
            guard let found = registered(named: name) ?? installed(named: name) else { return nil }
            file = found
        } else {
            guard let found = system(weight: weight, design: design) else { return nil }
            file = found
        }
        return face(file, size: size, scale: scale)
    }

    public func register(fontFiles paths: [String]) -> [String] {
        var names: [String] = []
        for path in paths {
            guard let descriptions = try? library.faceDescriptions(path: path), !descriptions.isEmpty else { continue }
            _ = path.withCString { FcConfigAppFontAddFile(nil, UnsafeRawPointer($0).assumingMemoryBound(to: FcChar8.self)) }
            for description in descriptions {
                let file = FontFile(path: path, index: description.index)
                if let postScriptName = description.postScriptName {
                    names.append(postScriptName)
                    catalog[Self.normalized(postScriptName)] = file
                }
                let full = Self.normalized(description.familyName + description.styleName)
                catalog[full] = catalog[full] ?? file
                let family = Self.normalized(description.familyName)
                if catalog[family] == nil || description.styleName == "Regular" {
                    catalog[family] = file
                }
            }
        }
        return names
    }

    // MARK: Faces

    func face(_ file: FontFile, size: Float, scale: Float) -> FreeTypeEngineFace? {
        let key = "\(file.path)#\(file.index)@\(size)@\(scale)"
        if let known = faces[key] {
            return known
        }
        guard let face = FreeTypeEngineFace(file: file, size: size, scale: scale, engine: self) else { return nil }
        faces[key] = face
        return face
    }

    /// The face Fontconfig picks for a character `base` lacks, at `base`'s
    /// size; nil when no font has it.
    func fallback(for scalar: Unicode.Scalar, from base: FreeTypeEngineFace) -> FreeTypeEngineFace? {
        guard let pattern = FcPatternCreate() else { return nil }
        defer { FcPatternDestroy(pattern) }
        if let family = base.familyName {
            Self.add(family, FC_FAMILY, to: pattern)
        }
        if let characters = FcCharSetCreate() {
            FcCharSetAddChar(characters, scalar.value)
            FcPatternAddCharSet(pattern, FC_CHARSET, characters)
            FcCharSetDestroy(characters)
        }
        guard let file = Self.match(pattern)?.file,
              file != base.file,
              let face = face(file, size: base.size, scale: base.scale),
              face.glyphIndex(scalar) != 0 else { return nil }
        return face
    }

    // MARK: Finding fonts

    struct Match {
        var file: FontFile
        var names: [String]
    }

    func registered(named name: String) -> FontFile? {
        catalog[Self.normalized(name)]
    }

    /// An installed font whose PostScript, family or full name is `name`:
    /// Fontconfig always answers with something, so its answer is checked.
    func installed(named name: String) -> FontFile? {
        let wanted = Self.normalized(name)
        for object in [FC_POSTSCRIPT_NAME, FC_FAMILY, FC_FULLNAME] {
            guard let pattern = FcPatternCreate() else { return nil }
            defer { FcPatternDestroy(pattern) }
            Self.add(name, object, to: pattern)
            if let match = Self.match(pattern), match.names.contains(where: { Self.normalized($0) == wanted }) {
                return match.file
            }
        }
        return nil
    }

    /// The system's font: Fontconfig's sans-serif, serif or monospace at the
    /// weight. Fontconfig has no rounded design, so rounded is sans-serif.
    func system(weight: Typeface.Weight, design: Typeface.Design) -> FontFile? {
        guard let pattern = FcPatternCreate() else { return nil }
        defer { FcPatternDestroy(pattern) }
        let family = switch design {
        case .serif: "serif"
        case .monospaced: "monospace"
        default: "sans-serif"
        }
        Self.add(family, FC_FAMILY, to: pattern)
        FcPatternAddInteger(pattern, FC_WEIGHT, FcWeightFromOpenType(weight.rawValue))
        return Self.match(pattern)?.file
    }

    static func match(_ pattern: OpaquePointer) -> Match? {
        FcConfigSubstitute(nil, pattern, FcMatchPattern)
        FcDefaultSubstitute(pattern)
        var result = FcResultNoMatch
        guard let matched = FcFontMatch(nil, pattern, &result) else { return nil }
        defer { FcPatternDestroy(matched) }
        guard result == FcResultMatch, let path = string(FC_FILE, of: matched) else { return nil }
        var index: Int32 = 0
        FcPatternGetInteger(matched, FC_INDEX, 0, &index)
        var names: [String] = []
        for object in [FC_POSTSCRIPT_NAME, FC_FAMILY, FC_FULLNAME] {
            var n: Int32 = 0
            while let name = string(object, of: matched, at: n) {
                names.append(name)
                n += 1
            }
        }
        return Match(file: FontFile(path: path, index: Int(index & 0xFFFF)), names: names)
    }

    static func string(_ object: String, of pattern: OpaquePointer, at n: Int32 = 0) -> String? {
        var value: UnsafeMutablePointer<FcChar8>?
        guard FcPatternGetString(pattern, object, n, &value) == FcResultMatch, let value else { return nil }
        return String(cString: value)
    }

    static func add(_ value: String, _ object: String, to pattern: OpaquePointer) {
        _ = value.withCString {
            FcPatternAddString(pattern, object, UnsafeRawPointer($0).assumingMemoryBound(to: FcChar8.self))
        }
    }

    /// Lower case, without spaces, hyphens or underscores: how a name is
    /// compared.
    static func normalized(_ name: String) -> String {
        String(name.lowercased().filter { $0 != " " && $0 != "-" && $0 != "_" })
    }
}

/// A face in a font file.
struct FontFile: Hashable {
    var path: String
    var index: Int
}

/// One face at a size, for `FreeTypeFontEngine`.
final class FreeTypeEngineFace: EngineFace {

    let file: FontFile

    let size: Float

    let scale: Float

    unowned let engine: FreeTypeFontEngine

    /// Sized at the size times the scale, for images.
    var freeType: FreeTypeFace

    /// Sized at the size, so shaping answers in points.
    let harfBuzz: HarfBuzzFont

    let familyName: String?

    let unitsPerEm: Float

    let metrics: FontMetrics

    /// The face each character this one lacks fell back to, or nil when
    /// none has it.
    private var fallbacks: [Unicode.Scalar: FreeTypeEngineFace?] = [:]

    init?(file: FontFile, size: Float, scale: Float, engine: FreeTypeFontEngine) {
        guard var freeType = try? engine.library.face(path: file.path, index: file.index),
              let harfBuzzFace = try? HarfBuzzFace(path: file.path, index: file.index),
              let harfBuzz = try? HarfBuzzFont(face: harfBuzzFace, size: size) else { return nil }
        if freeType.isScalable {
            guard (try? freeType.setCharSize(pointSize: Double(size * scale))) != nil else { return nil }
        } else {
            // A bitmap font, as colour emoji often are: the strike nearest
            // the size wanted.
            let pixels = Double(size * scale)
            let strikes = freeType.bitmapStrikes
            guard let nearest = strikes.indices.min(by: {
                abs(Double(strikes[$0].height) - pixels) < abs(Double(strikes[$1].height) - pixels)
            }), (try? freeType.selectBitmapStrike(at: nearest)) != nil else { return nil }
        }
        let unitsPerEm = Float(max(freeType.unitsPerEM, 1))
        let points = size / unitsPerEm
        let ascent = Float(freeType.designAscender) * points
        let descent = -Float(freeType.designDescender) * points
        let lineHeight = Float(freeType.designLineHeight) * points
        func height(of scalar: Unicode.Scalar) -> Float {
            guard let glyph = harfBuzz.glyph(for: scalar), let extents = harfBuzz.extents(of: glyph) else { return 0 }
            return extents.yBearing
        }
        self.metrics = FontMetrics(ascent: ascent, descent: descent, lineGap: max(0, lineHeight - ascent - descent),
                                   capHeight: height(of: "H"), xHeight: height(of: "x"), unitsPerEm: unitsPerEm)
        self.familyName = freeType.familyName.isEmpty ? nil : freeType.familyName
        self.freeType = freeType
        self.harfBuzz = harfBuzz
        self.unitsPerEm = unitsPerEm
        self.file = file
        self.size = size
        self.scale = scale
        self.engine = engine
    }

    func glyphIndex(_ scalar: Unicode.Scalar) -> UInt32 {
        freeType.glyphIndex(for: scalar)
    }

    func glyphs(for characters: String) -> [UInt32] {
        characters.unicodeScalars.map(glyphIndex)
    }

    // MARK: Shaping

    /// Characters drawn with the one before, whichever face that is: marks,
    /// joiners and variation selectors.
    static func joinsPrevious(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark, .format:
            return true
        default:
            return (0xFE00 ... 0xFE0F).contains(scalar.value) || (0xE0100 ... 0xE01EF).contains(scalar.value)
        }
    }

    func fallback(for scalar: Unicode.Scalar) -> FreeTypeEngineFace? {
        if let known = fallbacks[scalar] {
            return known
        }
        let found = engine.fallback(for: scalar, from: self)
        fallbacks[scalar] = .some(found)
        return found
    }

    /// The line split where the face changes: each run's face and its UTF-8
    /// range.
    func runs(of line: String) -> [(face: FreeTypeEngineFace, start: Int, end: Int)] {
        var runs: [(face: FreeTypeEngineFace, start: Int, end: Int)] = []
        var offset = 0
        for scalar in line.unicodeScalars {
            let length = UTF8.width(scalar)
            let face: FreeTypeEngineFace
            if let last = runs.last, Self.joinsPrevious(scalar) || scalar.properties.isWhitespace {
                face = last.face
            } else if glyphIndex(scalar) != 0 {
                face = self
            } else {
                face = fallback(for: scalar) ?? self
            }
            if let last = runs.last, last.face === face {
                runs[runs.count - 1].end = offset + length
            } else {
                runs.append((face, offset, offset + length))
            }
            offset += length
        }
        return runs
    }

    func shape(_ line: String, features: [String]) -> [EngineShapedGlyph] {
        let features = features.compactMap(Feature.init)
        let bytes = Array(line.utf8)
        var shapedRuns: [[EngineShapedGlyph]] = []
        var direction: Direction?
        for run in runs(of: line) {
            let text = String(decoding: bytes[run.start ..< run.end], as: UTF8.self)
            let shaped = run.face.harfBuzz.shape(text, features: features)
            direction = direction ?? shaped.direction
            shapedRuns.append(shaped.glyphs.map { glyph in
                EngineShapedGlyph(glyph: glyph.glyph, face: run.face === self ? nil : run.face,
                                  advance: glyph.xAdvance, offsetX: glyph.xOffset, offsetY: glyph.yOffset,
                                  cluster: run.start + glyph.cluster)
            })
        }
        if direction == .rightToLeft {
            shapedRuns.reverse()
        }
        return shapedRuns.flatMap { $0 }
    }

    // MARK: Images and outlines

    func rasterize(_ glyph: UInt32) -> GlyphImage {
        guard let loaded = try? freeType.glyph(at: glyph, flags: [.noHinting, .color], render: .normal),
              let bitmap = loaded.bitmap, bitmap.width > 0, bitmap.rows > 0,
              bitmap.width <= FontRecords.maximumImageSide, bitmap.rows <= FontRecords.maximumImageSide else {
            return .empty
        }
        let width = bitmap.width
        var pixels: [UInt8] = []
        var isColor = false
        switch bitmap.pixelMode {
        case .gray:
            pixels.reserveCapacity(width * bitmap.rows)
            for row in 0 ..< bitmap.rows {
                let start = row * bitmap.bytesPerRow
                pixels.append(contentsOf: bitmap.pixels[start ..< start + width])
            }
        case .mono:
            pixels.reserveCapacity(width * bitmap.rows)
            for row in 0 ..< bitmap.rows {
                for column in 0 ..< width {
                    let byte = bitmap.pixels[row * bitmap.bytesPerRow + column / 8]
                    pixels.append(byte & (0x80 >> UInt8(column % 8)) != 0 ? 255 : 0)
                }
            }
        case .bgra:
            // FreeType's colour is premultiplied BGRA; images are
            // premultiplied RGBA.
            isColor = true
            pixels.reserveCapacity(width * bitmap.rows * 4)
            for row in 0 ..< bitmap.rows {
                for column in 0 ..< width {
                    let start = row * bitmap.bytesPerRow + column * 4
                    pixels.append(bitmap.pixels[start + 2])
                    pixels.append(bitmap.pixels[start + 1])
                    pixels.append(bitmap.pixels[start])
                    pixels.append(bitmap.pixels[start + 3])
                }
            }
        case .lcd, .lcdVertical:
            return .empty
        }
        return GlyphImage(width: width, height: bitmap.rows, bearingX: bitmap.left, bearingY: bitmap.top,
                          isColor: isColor, pixels: pixels)
    }

    func outline(_ glyph: UInt32) -> GlyphOutline? {
        guard let loaded = try? freeType.glyph(at: glyph, flags: [.noScale, .noHinting]),
              let outline = loaded.outline, !outline.elements.isEmpty else { return nil }
        let points = Double(size / unitsPerEm)
        func point(_ p: OutlinePoint) -> GlyphOutline.Point {
            GlyphOutline.Point(Float(p.x * points), Float(p.y * points))
        }
        return GlyphOutline(outline.elements.map { element in
            switch element {
            case .moveTo(let p): .move(point(p))
            case .lineTo(let p): .line(point(p))
            case .quadCurveTo(let control, let to): .quad(control: point(control), to: point(to))
            case .curveTo(let control1, let control2, let to):
                .cubic(control1: point(control1), control2: point(control2), to: point(to))
            case .close: .close
            }
        })
    }
}
