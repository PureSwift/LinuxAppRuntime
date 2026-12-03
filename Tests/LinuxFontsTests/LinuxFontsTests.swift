import DynamicFonts
import DynamicRuntime
import Foundation
import RuntimeFonts
import Testing
@testable import LinuxFonts

/// `Fixtures/Inter-Regular-Shaping.ttf` is Inter (SIL Open Font License,
/// `Inter-OFL.txt`) at regular weight: printable ASCII with its OpenType
/// layout tables.
@Suite(.serialized) struct LinuxFontsTests {

    static let fixtures = Bundle.module.url(forResource: "Fixtures", withExtension: nil)!.path

    static let shaping = fixtures + "/Inter-Regular-Shaping.ttf"

    /// One engine, with Inter registered, as the bundle's fonts are.
    nonisolated(unsafe) static let engine: FreeTypeFontEngine = {
        let engine = FreeTypeFontEngine()!
        _ = engine.register(fontFiles: [shaping])
        return engine
    }()

    func inter(size: Float = 32, scale: Float = 1) throws -> FreeTypeEngineFace {
        let face = Self.engine.makeFace(name: "Inter", size: size, scale: scale, weight: .regular, design: .default)
        return try #require(face as? FreeTypeEngineFace)
    }

    @Test func registersFontsByName() throws {
        let names = FreeTypeFontEngine()!.register(fontFiles: [Self.shaping, Self.fixtures + "/Inter-OFL.txt"])
        #expect(names == ["Inter-Regular"])
        for name in ["Inter", "Inter-Regular", "inter regular"] {
            #expect(Self.engine.makeFace(name: name, size: 12, scale: 1, weight: .regular, design: .default) != nil)
        }
    }

    @Test func refusesNamesItDoesNotHave() {
        #expect(Self.engine.makeFace(name: "No Such Font 9a7b", size: 12, scale: 1, weight: .regular, design: .default) == nil)
    }

    @Test func findsTheSystemFont() throws {
        for design in [Typeface.Design.default, .serif, .rounded, .monospaced] {
            let face = try #require(Self.engine.makeFace(name: nil, size: 17, scale: 2, weight: .bold, design: design))
            #expect(face.metrics.ascent > 0)
            #expect(face.glyphs(for: "A") != [0])
        }
    }

    @Test func measuresInPoints() throws {
        let metrics = try inter(size: 32).metrics
        // Inter: ascent 0.97 em, descent 0.24, cap height 0.727, x height 0.545.
        #expect(abs(metrics.ascent - 31) < 1)
        #expect(abs(metrics.descent - 7.75) < 1)
        #expect(metrics.lineGap >= 0)
        #expect(abs(metrics.capHeight - 23.3) < 1)
        #expect(abs(metrics.xHeight - 17.4) < 1)
        #expect(metrics.unitsPerEm == 2048)
        // Doubling the scale changes images, not points.
        #expect(try inter(size: 32, scale: 2).metrics == metrics)
    }

    @Test func mapsCharactersWithoutShaping() throws {
        let glyphs = try inter().glyphs(for: "Ab é")
        #expect(glyphs.count == 4)
        #expect(glyphs[0] != 0 && glyphs[1] != 0 && glyphs[2] != 0)
        // The fixture is ASCII only.
        #expect(glyphs[3] == 0)
    }

    @Test func shapesWithKerningAndContextualAlternates() throws {
        let face = try inter()
        let kerned = face.shape("AV", features: [])
        let unkerned = face.shape("AV", features: ["-kern"])
        #expect(kerned.count == 2 && unkerned.count == 2)
        #expect(kerned[0].advance < unkerned[0].advance)
        #expect(kerned.map(\.cluster) == [0, 1])
        #expect(kerned.allSatisfy { $0.face == nil })
        // Inter's "->" becomes one arrow through calt.
        #expect(face.shape("->", features: []).count == 1)
        #expect(face.shape("->", features: ["-calt"]).count == 2)
    }

    @Test func fallsBackForCharactersTheFaceLacks() throws {
        let face = try inter()
        let shaped = face.shape("Aé", features: [])
        #expect(shaped.count >= 2)
        #expect(shaped[0].face == nil)
        // é is two UTF-8 bytes after A, from another face if one has it.
        let last = try #require(shaped.last)
        #expect(last.cluster == 1)
        if let fallback = last.face {
            #expect(last.glyph != 0)
            // The same face object each time.
            #expect(face.shape("é", features: []).first?.face === fallback)
        }
    }

    @Test func rasterizesAtTheSizeTimesTheScale() throws {
        let glyph = try inter().glyphs(for: "H")[0]
        let one = try inter(size: 32, scale: 1).rasterize(glyph)
        let two = try inter(size: 32, scale: 2).rasterize(glyph)
        #expect(!one.isColor && one.pixels.count == one.width * one.height)
        #expect(abs(one.bearingY - 23) <= 1)
        #expect(abs(two.height - one.height * 2) <= 2)
        #expect(one.pixels.contains(255))
        // A space has no ink.
        #expect(try inter().rasterize(inter().glyphs(for: " ")[0]) == .empty)
    }

    @Test func outlinesInPoints() throws {
        let face = try inter(size: 32)
        let outline = try #require(face.outline(face.glyphs(for: "O")[0]))
        guard case .move = outline.elements.first else {
            Issue.record("an outline starts with a move")
            return
        }
        #expect(outline.elements.contains(.close))
        let ys = outline.elements.compactMap { element -> Float? in
            if case .line(let p) = element { return p.y }
            if case .quad(_, let p) = element { return p.y }
            if case .cubic(_, _, let p) = element { return p.y }
            return nil
        }
        #expect((ys.max() ?? 0) > 20 && (ys.max() ?? 0) < 26)
        #expect(face.outline(face.glyphs(for: " ")[0]) == nil)
    }

    /// The contract's answers, from `HostFontFace` over this engine. The
    /// guest's side, through `Typeface`, is AppRuntime's to test: this
    /// package builds it without `GuestExports`.
    @Test func servesTheContract() throws {
        HostFontFace.engine = Self.engine
        let registrar = RecordingRegistrar()
        LinuxFonts.register(in: registrar)
        #expect(registrar.registered == ["org.pureswift.fonts.Face"])
        #expect(LinuxFonts.contracts.map(\.name) == registrar.registered)

        let face = try #require(HostFontFace.make(name: "Inter", size: 32, scale: 2, weight: 400, design: 0))
        let metrics = try FontRecords.decodeMetrics(face.metrics())
        #expect(abs(metrics.capHeight - 23.3) < 1)
        let line = try FontRecords.decodeShaped(face.shape("AV", features: ""))
        #expect(line.count == 2 && line.allSatisfy { $0.face == face.identifier() })
        let images = try FontRecords.decodeImages(face.rasterize(FontRecords.encode(line.map(\.glyph))))
        #expect(images.count == 2 && images[0].height > 40)
        #expect(!face.outline(Int32(bitPattern: line[0].glyph.index)).isEmpty)
        #expect(HostFontFace.make(name: "No Such Font 9a7b", size: 12, scale: 1, weight: 400, design: 0) == nil)
    }
}

/// Records what a module registers.
final class RecordingRegistrar: ContractRegistrar {

    var registered: [String] = []

    func register(_ descriptor: ContractDescriptor, statics: StaticMethodTable?) {
        registered.append(descriptor.name)
    }
}
