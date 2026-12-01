import CoreGraphics
import Foundation
import PDFKit

/// Draws sidebar thumbnails on a private `PDFDocument`. One document at a time
/// per URL; the view turns the bitmap into an `NSImage` on the main thread.
actor SidebarThumbnailRenderer {
    static let shared = SidebarThumbnailRenderer()

    private var documents: [String: PDFDocument] = [:]

    func bitmap(documentURL url: URL, pageIndex: Int, maxWidth: CGFloat) -> PageThumbnailBitmap? {
        if Task.isCancelled { return nil }
        let key = url.path
        let document: PDFDocument
        if let existing = documents[key] {
            document = existing
        } else if let opened = PDFDocument(url: url) {
            documents[key] = opened
            document = opened
        } else {
            return nil
        }
        guard let page = document.page(at: pageIndex) else { return nil }
        let rendered = PDFRegionRenderer.pageThumbnailBitmap(page: page, maxWidth: maxWidth)
        if Task.isCancelled { return nil }
        return rendered
    }

    /// Releases the private document when `epoch` is still the one the caller bumped.
    /// A newer open of the same path keeps its document.
    func close(documentURL url: URL, epoch: UInt64) {
        guard DocumentPreparationGate.shared.epoch(url) == epoch else { return }
        documents[url.path] = nil
    }
}
