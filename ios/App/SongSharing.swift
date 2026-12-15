import SwiftUI
import ArrifyCore
import LinkPresentation

enum SongShareContext { @TaskLocal static var delivery: UUID? }

struct SongSharePresentation: Identifiable {
    let id = UUID()
    let share: SongShare
    let cover: UIImage?
}

/// Share a single URL, with preview metadata supplied separately. Extra plain
/// strings/images would become separate Messages attachments rather than a link.
final class SongShareItemSource: NSObject, UIActivityItemSource {
    let share: SongShare
    private let coverData: Data?
    private let iconData: Data?
    @MainActor init(share: SongShare, cover: UIImage?) {
        self.share = share
        coverData = cover?.jpegData(compressionQuality: 0.9)
        iconData = UIImage(named: "BrandLogo")?.pngData()
        super.init()
    }
    func activityViewControllerPlaceholderItem(_ controller: UIActivityViewController) -> Any { share.url }
    func activityViewController(_ controller: UIActivityViewController, itemForActivityType type: UIActivity.ActivityType?) -> Any? { share.url }
    func activityViewController(_ controller: UIActivityViewController, subjectForActivityType type: UIActivity.ActivityType?) -> String { share.previewTitle }
    func activityViewControllerLinkMetadata(_ controller: UIActivityViewController) -> LPLinkMetadata? {
        let metadata = LPLinkMetadata()
        metadata.originalURL = share.url; metadata.url = share.url
        metadata.title = share.previewTitle
        if let coverData { metadata.imageProvider = NSItemProvider(item: coverData as NSData, typeIdentifier: "public.jpeg") }
        if let iconData { metadata.iconProvider = NSItemProvider(item: iconData as NSData, typeIdentifier: "public.png") }
        return metadata
    }
}

struct SongShareSheet: UIViewControllerRepresentable {
    let presentation: SongSharePresentation
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let source = SongShareItemSource(share: presentation.share, cover: presentation.cover)
        let controller = UIActivityViewController(activityItems: [source], applicationActivities: nil)
        controller.view.accessibilityIdentifier = "songShareSheet"
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
