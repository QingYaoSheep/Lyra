import SwiftUI

/// Uses the existing AsyncImage path for remote images, and system-provided
/// local files for Apple Music artwork. A new URL never displays an old cover.
struct PlaybackArtworkImage<Content: View, Placeholder: View>: View {
    let url: URL?
    @ViewBuilder var content: (Image) -> Content
    @ViewBuilder var placeholder: () -> Placeholder
    @State private var localImage: UIImage?
    @State private var loadedURL: URL?

    var body: some View {
        if let url, url.isFileURL {
            Group {
                if loadedURL == url, let localImage {
                    content(Image(uiImage: localImage))
                } else {
                    placeholder()
                }
            }
            .task(id: url) {
                // Mini player, full-screen player and reflection can all mount during a zoom.
                // Reuse one bounded ImageIO decode, including when those requests overlap.
                let frame = await ImmersiveStillArtworkCache.shared.load(url)
                guard !Task.isCancelled else { return }
                localImage = frame.map { UIImage(cgImage: $0.image) }
                loadedURL = url
            }
        } else {
            AsyncImage(url: url, content: content, placeholder: placeholder)
        }
    }
}
