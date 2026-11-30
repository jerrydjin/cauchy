import PDFKit
import SwiftUI

struct PDFPageThumbnailView: View {
    let page: PDFPage
    let pageNumber: Int
    let isCurrentPage: Bool
    var maxWidth: CGFloat = 160
    let thumbnailCache: PageThumbnailCache
    var onSelect: () -> Void

    @State private var thumbnail: NSImage?

    var body: some View {
        Button(action: onSelect) {
            VStack(spacing: 6) {
                Group {
                    if let thumbnail {
                        Image(nsImage: thumbnail)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                    } else {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.secondary.opacity(0.12))
                            .overlay {
                                ProgressView()
                                    .controlSize(.small)
                            }
                    }
                }
                .frame(maxWidth: maxWidth)
                .padding(6)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.primary.opacity(0.04))
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(isCurrentPage ? Color.accentColor : Color.clear, lineWidth: 2)
                }

                Text("\(pageNumber)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(isCurrentPage ? Color.accentColor : Color.secondary)
            }
        }
        .buttonStyle(.plain)
        // The thumbnail image and the number under it read as two elements;
        // as one, VoiceOver announces a page rather than an unlabelled image.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Page \(pageNumber)")
        .accessibilityAddTraits(isCurrentPage ? [.isButton, .isSelected] : .isButton)
        .task(id: pageNumber) {
            let renderWidth = maxWidth * 2
            let pageIndex = pageNumber - 1
            if let cached = thumbnailCache.image(pageIndex: pageIndex, width: renderWidth) {
                thumbnail = cached
                return
            }
            let documentIdentity = page.document.map(ObjectIdentifier.init)
            let bitmap: PageThumbnailBitmap?
            if let url = page.document?.documentURL {
                bitmap = await SidebarThumbnailRenderer.shared.bitmap(
                    documentURL: url,
                    pageIndex: pageIndex,
                    maxWidth: renderWidth
                )
            } else if let data = page.dataRepresentation() {
                bitmap = await Task.detached {
                    guard let copy = PDFDocument(data: data),
                          let copyPage = copy.page(at: 0) else { return nil }
                    return PDFRegionRenderer.pageThumbnailBitmap(page: copyPage, maxWidth: renderWidth)
                }.value
            } else {
                bitmap = nil
            }
            guard !Task.isCancelled,
                  page.document.map(ObjectIdentifier.init) == documentIdentity,
                  let image = bitmap?.nsImage() else { return }
            thumbnailCache.store(image, pageIndex: pageIndex, width: renderWidth)
            thumbnail = image
        }
    }
}
