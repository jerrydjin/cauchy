import AppKit
import PDFKit
import XCTest
@testable import Cauchy

/// Structure, bibliography, and thumbnail pixels after the off-main preparation
/// match the synchronous functions. Fixtures are drawn here; nothing is fetched.
@MainActor
final class MainThreadPreparationTests: XCTestCase {
    private var url: URL!

    override func setUp() async throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cauchy-prep-\(UUID().uuidString).pdf")
        try Self.writePaper(to: url)
    }

    override func tearDown() async throws {
        if let url {
            let epoch = DocumentPreparationGate.shared.bump(url)
            await DocumentTextPreparation.shared.cancel(documentURL: url, epoch: epoch)
            await SidebarThumbnailRenderer.shared.close(documentURL: url, epoch: epoch)
            try? FileManager.default.removeItem(at: url)
        }
    }

    func testPreparedStructureMatchesTheSynchronousWalk() async throws {
        let document = try XCTUnwrap(PDFDocument(url: url))
        let direct = AskStructureLocator.structure(from: document)
        let prepared = await DocumentTextPreparation.shared.structure(for: url)
        XCTAssertFalse(direct.outline.isEmpty)
        XCTAssertEqual(prepared, direct)
        let again = await DocumentTextPreparation.shared.structure(for: url)
        XCTAssertEqual(again, direct)
    }

    func testPreparedBibliographyMatchesThePageWalk() async throws {
        let document = try XCTUnwrap(PDFDocument(url: url))
        let direct = BibliographyIndex.entries(in: document)
        let prepared = await DocumentTextPreparation.shared.bibliographyEntries(for: url)
        XCTAssertEqual(direct.first { $0.key == "IK99" }?.title, "Sums of powers")
        XCTAssertEqual(prepared, direct)

        let paper = direct.map(\.hoverBody).joined(separator: "\n")
        let citation = ExternalCitation(
            key: "IK99",
            author: nil,
            year: nil,
            qualifier: "Lemma 1.15",
            range: paper.startIndex..<paper.startIndex
        )
        XCTAssertEqual(
            BibliographyIndex.hoverText(for: citation, in: prepared ?? []),
            BibliographyIndex.hoverText(for: citation, in: direct)
        )
        XCTAssertEqual(
            BibliographyIndex.hoverText(for: citation, in: direct),
            "Sums of powers\nI. Khasin and K. Author, 1999\nLemma 1.15 in the cited paper"
        )
    }

    func testThumbnailBitmapMatchesTheMainThreadRender() async throws {
        let document = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(document.page(at: 0))
        let direct = try XCTUnwrap(PDFRegionRenderer.renderPageThumbnail(page: page, maxWidth: 120))
        let bitmap = try XCTUnwrap(PDFRegionRenderer.pageThumbnailBitmap(page: page, maxWidth: 120))
        let wrapped = try XCTUnwrap(bitmap.nsImage())
        XCTAssertEqual(try pixels(of: wrapped), try pixels(of: direct))

        let rendered = await SidebarThumbnailRenderer.shared.bitmap(
            documentURL: url,
            pageIndex: 0,
            maxWidth: 120
        )
        XCTAssertEqual(rendered, bitmap)
        let fromActor = try XCTUnwrap(rendered?.nsImage())
        XCTAssertEqual(try pixels(of: fromActor), try pixels(of: direct))
    }

    func testCancelDuringPreparationDoesNotPublishAPartialResult() async throws {
        let document = try XCTUnwrap(PDFDocument(url: url))
        let direct = AskStructureLocator.structure(from: document)
        let task = Task { await DocumentTextPreparation.shared.structure(for: url) }
        let epoch = DocumentPreparationGate.shared.bump(url)
        await DocumentTextPreparation.shared.cancel(documentURL: url, epoch: epoch)
        let raced = await task.value
        if let raced {
            XCTAssertEqual(raced, direct)
        }

        let rebuilt = await DocumentTextPreparation.shared.structure(for: url)
        XCTAssertEqual(rebuilt, direct)

        let draw = Task {
            await SidebarThumbnailRenderer.shared.bitmap(documentURL: url, pageIndex: 1, maxWidth: 80)
        }
        let drawEpoch = DocumentPreparationGate.shared.bump(url)
        await SidebarThumbnailRenderer.shared.close(documentURL: url, epoch: drawEpoch)
        _ = await draw.value
        let page = try XCTUnwrap(PDFDocument(url: url)?.page(at: 1))
        let again = await SidebarThumbnailRenderer.shared.bitmap(
            documentURL: url,
            pageIndex: 1,
            maxWidth: 80
        )
        XCTAssertEqual(again, PDFRegionRenderer.pageThumbnailBitmap(page: page, maxWidth: 80))
    }

    private func pixels(of image: NSImage) throws -> Data {
        let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let row = cg.width * 4
        var data = Data(count: cg.height * row)
        let drew = data.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: cg.width,
                height: cg.height,
                bitsPerComponent: 8,
                bytesPerRow: row,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
            return true
        }
        XCTAssertTrue(drew)
        return data
    }

    private static func writePaper(to url: URL) throws {
        let document = PDFDocument()
        document.insert(try page(pageRect, lines: [
            ("1. Introduction", true),
            ("A continuous function on a compact set attains its bounds.", false),
        ], mark: true), at: 0)
        document.insert(try page(pageRect, lines: [
            ("See [IK99, Lemma 1.15] and [12].", false),
        ], mark: false), at: 1)
        document.insert(try page(pageRect, lines: [
            ("References", false),
            ("[IK99] I. Khasin and K. Author, Sums of powers, Adv. Math. 12 (1999), 1–10.", false),
            ("[12] A. Baker, Another paper, Journal 3 (2010), 4–8.", false),
        ], mark: false), at: 2)

        let root = PDFOutline()
        let intro = PDFOutline()
        intro.label = "1. Introduction"
        if let first = document.page(at: 0) {
            intro.destination = PDFDestination(
                page: first,
                at: NSPoint(x: 0, y: first.bounds(for: .mediaBox).height)
            )
        }
        root.insertChild(intro, at: 0)
        document.outlineRoot = root
        XCTAssertTrue(document.write(to: url))
    }

    private static let pageRect = CGRect(x: 0, y: 0, width: 612, height: 792)

    private static func page(
        _ pageRect: CGRect,
        lines: [(String, Bool)],
        mark: Bool
    ) throws -> PDFPage {
        let data = NSMutableData()
        var media = pageRect
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &media, nil) else {
            throw XCTSkip("could not open a PDF context")
        }
        context.beginPDFPage(nil)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(pageRect)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        if mark {
            NSColor.black.setFill()
            NSRect(x: 48, y: 400, width: 180, height: 60).fill()
        }
        var baseline = pageRect.height - 96
        for (line, bold) in lines {
            let font = bold ? NSFont.boldSystemFont(ofSize: 16) : NSFont.systemFont(ofSize: 16)
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.black,
            ]
            NSString(string: line).draw(at: NSPoint(x: 72, y: baseline), withAttributes: attributes)
            baseline -= 22
        }
        NSGraphicsContext.restoreGraphicsState()
        context.endPDFPage()
        context.closePDF()
        return try XCTUnwrap(PDFDocument(data: data as Data)?.page(at: 0))
    }
}
