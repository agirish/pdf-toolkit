import CoreGraphics
import CoreText
import Foundation
import PDFKit
import Testing
@testable import PDFToolkitCore

/// The two public pieces a host runs off its PDFKit queue to lay its own text layer:
/// `recognizeTextLines` (Vision, retried on the CPU) and `drawInvisibleTextLine` (Core Text).
@Suite struct PDFToolkitOCRLinesTests {

    private struct Refused: Error, Equatable { var on: OCRProcessor }

    /// A refused read is read again on the CPU, and the caller hears the first refusal: the Neural
    /// Engine can turn every request away for hours while the CPU still reads.
    @Test func aRefusedReadIsReadAgainOnTheCPU() throws {
        let image = try #require(Self.blankImage())
        var asked: [OCRProcessor] = [], heard: [Refused] = []
        let lines = try PDFToolkit.recognizeTextLines(in: image, onRetry: { heard.append($0 as! Refused) }) { _, processor in
            asked.append(processor)
            guard processor == .cpu else { throw Refused(on: processor) }
            return [RecognizedTextLine(text: "read on the CPU", box: CGRect(x: 0, y: 0, width: 1, height: 1))]
        }
        #expect(asked == [.any, .cpu])
        #expect(heard == [Refused(on: .any)])
        #expect(lines.map(\.text) == ["read on the CPU"])
    }

    /// A read that works the first time is not repeated, and nobody hears of a retry.
    @Test func aReadThatWorksIsReadOnce() throws {
        let image = try #require(Self.blankImage())
        var asked: [OCRProcessor] = [], retried = false
        _ = try PDFToolkit.recognizeTextLines(in: image, onRetry: { _ in retried = true }) { _, processor in
            asked.append(processor)
            return []
        }
        #expect(asked == [.any])
        #expect(!retried)
    }

    /// Refused on both, the CPU's error is the one thrown: no failure passes for a blank page.
    @Test func refusedOnBothThrowsTheCPUsError() throws {
        let image = try #require(Self.blankImage())
        #expect(throws: Refused(on: .cpu)) {
            _ = try PDFToolkit.recognizeTextLines(in: image) { _, processor in throw Refused(on: processor) }
        }
    }

    /// Vision held to the CPU reads a printed word, with its box where it was drawn.
    @Test func theCPUReadsAPrintedLine() async throws {
        let dir = FixtureDir()
        let vector = dir.url("vector.pdf")
        try PDFFixtures.writePDF(markers: ["MARKERPAGE1"], to: vector)
        let page = try #require(PDFDocument(url: vector)?.page(at: 0))
        let image = try #require(PDFToolkit.renderPageBitmap(page, maxPixelDimension: 1650))
        let lines = try await VisionLane.run {
            try PDFToolkit.recognizeTextLines(in: image, languages: ["en-US"], on: .cpu)
        }
        let line = try #require(lines.first { $0.text.uppercased().contains("MARKERPAGE1") }, "the CPU read \(lines)")
        // Drawn at x 72 of 612, its baseline at half the page's height.
        #expect(abs(line.box.minX * 612 - 72) < 15, "the line is at \(line.box)")
        #expect(abs(line.box.midY * 792 - 404) < 20, "the line is at \(line.box)")
    }

    /// Drawn in a named font, the invisible line's highlight in PDFKit spans the rect that font's
    /// line fills, end to end. PDFKit sizes the highlight by the font's natural width and ignores
    /// the stretch, so this is what naming the page's font buys.
    @Test func theHighlightSpansItsRect() throws {
        let text = "Lighthouse keeper rota"
        let font = CTFontCreateWithName("Helvetica" as CFString, 40, nil)
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let rect = CGRect(x: 60, y: 300, width: width, height: CTFontGetAscent(font) + CTFontGetDescent(font))
        let document = try #require(PDFDocument(data: try Self.pdf { PDFToolkit.drawInvisibleTextLine(text, in: rect, fontName: "Helvetica", context: $0) }))
        let page = try #require(document.page(at: 0))
        #expect(page.string == text)
        let found = try #require(document.findString("Lighthouse keeper rota", withOptions: []).first)
        let bounds = found.bounds(for: page)
        #expect(abs(bounds.minX - rect.minX) < 2, "highlighted \(bounds) over \(rect)")
        #expect(abs(bounds.maxX - rect.maxX) < rect.width * 0.03, "highlighted \(bounds) over \(rect)")
        #expect(abs(bounds.minY - rect.minY) < 2 && abs(bounds.maxY - rect.maxY) < 2, "highlighted \(bounds) over \(rect)")
    }

    /// With no font named, the line is in the system font, as `ocrData` draws it (on macOS 26,
    /// PDFKit reads a stretched Helvetica layer on a scan back letter-spaced).
    @Test func theDefaultFontIsTheSystemFont() throws {
        let drawn = try Self.pdf {
            PDFToolkit.drawInvisibleTextLine("Lamps lit before dusk", in: CGRect(x: 60, y: 140, width: 280, height: 30), context: $0)
        }
        let page = try #require(CGPDFDocument(CGDataProvider(data: drawn as CFData)!)?.page(at: 1))
        let fonts = try #require(Self.fontNames(on: page))
        #expect(!fonts.isEmpty && fonts.allSatisfy { !$0.contains("Helvetica") }, "the line is in \(fonts)")
        let named = try Self.pdf {
            PDFToolkit.drawInvisibleTextLine("Lamps lit before dusk", in: CGRect(x: 60, y: 140, width: 280, height: 30),
                                             fontName: "Helvetica", context: $0)
        }
        let namedPage = try #require(CGPDFDocument(CGDataProvider(data: named as CFData)!)?.page(at: 1))
        #expect(try #require(Self.fontNames(on: namedPage)).contains { $0.contains("Helvetica") })
    }

    /// The `/BaseFont` of every font in the page's resources.
    private static func fontNames(on page: CGPDFPage) -> [String]? {
        guard let dictionary = page.dictionary else { return nil }
        var resources: CGPDFDictionaryRef?, fonts: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources), let resources,
              CGPDFDictionaryGetDictionary(resources, "Font", &fonts), let fonts else { return [] }
        final class Names { var all: [String] = [] }
        let names = Names()
        CGPDFDictionaryApplyBlock(fonts, { _, object, info in
            var font: CGPDFDictionaryRef?, base: UnsafePointer<CChar>?
            if CGPDFObjectGetValue(object, .dictionary, &font), let font,
               CGPDFDictionaryGetName(font, "BaseFont", &base), let base {
                Unmanaged<Names>.fromOpaque(info!).takeUnretainedValue().all.append(String(cString: base))
            }
            return true
        }, Unmanaged.passUnretained(names).toOpaque())
        return names.all
    }

    /// The line draws nothing: the page renders pixel for pixel as a blank one.
    @Test func theLineIsInvisible() throws {
        let blank = try Self.pdf { _ in }
        let drawn = try Self.pdf {
            PDFToolkit.drawInvisibleTextLine("Lamps lit before dusk", in: CGRect(x: 60, y: 140, width: 280, height: 30), context: $0)
        }
        let a = try #require(PDFDocument(data: blank)?.page(at: 0)).thumbnail(of: CGSize(width: 612, height: 792), for: .mediaBox)
        let b = try #require(PDFDocument(data: drawn)?.page(at: 0)).thumbnail(of: CGSize(width: 612, height: 792), for: .mediaBox)
        #expect(a.tiffRepresentation == b.tiffRepresentation)
        #expect(PDFDocument(data: drawn)?.page(at: 0)?.string == "Lamps lit before dusk")
    }

    /// A rect too thin to hold a line draws no text at all.
    @Test func aDegenerateRectDrawsNoText() throws {
        let drawn = try Self.pdf {
            PDFToolkit.drawInvisibleTextLine("nothing", in: CGRect(x: 60, y: 140, width: 280, height: 0.2), context: $0)
            PDFToolkit.drawInvisibleTextLine("nothing", in: CGRect(x: 60, y: 140, width: 0, height: 30), context: $0)
        }
        #expect((PDFDocument(data: drawn)?.page(at: 0)?.string ?? "").isEmpty)
    }

    /// One letter-size page drawn by `draw`.
    private static func pdf(_ draw: (CGContext) -> Void) throws -> Data {
        let data = NSMutableData()
        var box = CGRect(origin: .zero, size: PDFFixtures.letter)
        let consumer = try #require(CGDataConsumer(data: data as CFMutableData))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        draw(context)
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    private static func blankImage() -> CGImage? {
        let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        context?.setFillColor(CGColor(gray: 1, alpha: 1))
        context?.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        return context?.makeImage()
    }
}
