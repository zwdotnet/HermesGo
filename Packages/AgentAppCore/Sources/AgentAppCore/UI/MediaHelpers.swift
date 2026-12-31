import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - iOS 15 Share Sheet Wrapper

public struct ShareSheet: UIViewControllerRepresentable {
    public let items: [Any]

    public init(items: [Any]) {
        self.items = items
    }

    public func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    public func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - Native iOS 15 Multi-File Document Picker (UIDocumentPickerViewController)

public struct DocumentFilePicker: UIViewControllerRepresentable {
    public var allowsMultipleSelection: Bool
    public let onPicked: ([URL]) -> Void
    @Environment(\.presentationMode) private var presentationMode

    public init(allowsMultipleSelection: Bool = true, onPicked: @escaping ([URL]) -> Void) {
        self.allowsMultipleSelection = allowsMultipleSelection
        self.onPicked = onPicked
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    public func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = allowsMultipleSelection
        picker.delegate = context.coordinator
        return picker
    }

    public func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    public final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: DocumentFilePicker

        init(_ parent: DocumentFilePicker) {
            self.parent = parent
        }

        public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            parent.presentationMode.wrappedValue.dismiss()
            guard !urls.isEmpty else { return }
            // Copy immediately into a dedicated temp staging folder so files survive after picker inbox cleanup
            let fm = FileManager.default
            let stagingDir = fm.temporaryDirectory.appendingPathComponent(
                "\(AgentAppIdentity.current.storageDirectoryName)PickedFiles",
                isDirectory: true
            )
            try? fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

            var copied: [URL] = []
            for src in urls {
                let accessed = src.startAccessingSecurityScopedResource()
                defer { if accessed { src.stopAccessingSecurityScopedResource() } }
                let safeName = InAppBrowserController.sanitizeDownloadFilename(src.lastPathComponent)
                let dst = stagingDir.appendingPathComponent("\(UUID().uuidString.prefix(8))_\(safeName)")
                try? fm.removeItem(at: dst)
                if (try? fm.copyItem(at: src, to: dst)) != nil {
                    copied.append(dst)
                } else {
                    copied.append(src)
                }
            }
            if !copied.isEmpty {
                parent.onPicked(copied)
            }
        }

        public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.presentationMode.wrappedValue.dismiss()
        }
    }
}

// MARK: - Image Preparation (Pixel Downscaling + Orientation Normalization)

public enum ImagePreparer {
    public static let defaultCompressedMaxLongEdge: CGFloat = 1800

    public static func prepareJPEGData(
        from image: UIImage,
        compress: Bool,
        maxLongEdge: CGFloat = defaultCompressedMaxLongEdge
    ) async -> Data? {
        await Task.detached(priority: .userInitiated) {
            let quality: CGFloat = compress ? 0.76 : 0.94
            let pixelW = image.size.width * image.scale
            let pixelH = image.size.height * image.scale
            let longEdge = max(pixelW, pixelH)

            let prepared: UIImage
            if compress && longEdge > maxLongEdge && longEdge > 1 {
                let ratio = maxLongEdge / longEdge
                let targetSize = CGSize(
                    width: max(1, (pixelW * ratio).rounded()),
                    height: max(1, (pixelH * ratio).rounded())
                )
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1.0
                format.opaque = true
                let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
                prepared = renderer.image { _ in
                    image.draw(in: CGRect(origin: .zero, size: targetSize))
                }
            } else if image.imageOrientation != .up {
                let targetSize = CGSize(width: max(1, pixelW.rounded()), height: max(1, pixelH.rounded()))
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1.0
                format.opaque = false
                let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
                prepared = renderer.image { _ in
                    image.draw(in: CGRect(origin: .zero, size: targetSize))
                }
            } else {
                prepared = image
            }
            return prepared.jpegData(compressionQuality: quality)
        }.value
    }
}

// MARK: - Native iOS 15 Multi-Image Picker (PHPickerViewController)

public struct MultiPhotoPicker: UIViewControllerRepresentable {
    public var maxSelection: Int
    public let onPicked: ([UIImage]) -> Void
    @Environment(\.presentationMode) private var presentationMode

    public init(maxSelection: Int = 4, onPicked: @escaping ([UIImage]) -> Void) {
        self.maxSelection = maxSelection
        self.onPicked = onPicked
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    public func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .images
        config.selectionLimit = max(1, maxSelection)
        config.preferredAssetRepresentationMode = .compatible
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    public func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    public final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: MultiPhotoPicker

        init(_ parent: MultiPhotoPicker) {
            self.parent = parent
        }

        public func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            parent.presentationMode.wrappedValue.dismiss()
            guard !results.isEmpty else { return }

            let group = DispatchGroup()
            let lock = NSLock()
            var ordered: [Int: UIImage] = [:]

            for (index, result) in results.enumerated() {
                let provider = result.itemProvider
                if provider.canLoadObject(ofClass: UIImage.self) {
                    group.enter()
                    provider.loadObject(ofClass: UIImage.self) { obj, _ in
                        if let img = obj as? UIImage {
                            lock.lock()
                            ordered[index] = img
                            lock.unlock()
                        }
                        group.leave()
                    }
                } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                    group.enter()
                    provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                        if let data = data, let img = UIImage(data: data) {
                            lock.lock()
                            ordered[index] = img
                            lock.unlock()
                        }
                        group.leave()
                    }
                }
            }

            group.notify(queue: .main) { [weak self] in
                guard let self = self else { return }
                let images = (0..<results.count).compactMap { ordered[$0] }
                if !images.isEmpty {
                    self.parent.onPicked(images)
                }
            }
        }
    }
}

// MARK: - Recent Screenshot / Photo Quick-Attach Strip

public struct RecentPhotoSuggestion: Identifiable, Equatable {
    public let id: String
    public let thumbnail: UIImage
    public let isScreenshot: Bool
    public let createdAt: Date

    public init(id: String, thumbnail: UIImage, isScreenshot: Bool, createdAt: Date) {
        self.id = id
        self.thumbnail = thumbnail
        self.isScreenshot = isScreenshot
        self.createdAt = createdAt
    }

    public static func == (lhs: RecentPhotoSuggestion, rhs: RecentPhotoSuggestion) -> Bool {
        lhs.id == rhs.id && lhs.isScreenshot == rhs.isScreenshot && lhs.createdAt == rhs.createdAt
    }
}

/// Silently watches for freshly captured screenshots/photos (within 60s) when Photo Library permission
/// is already granted (`.authorized` or `.limited`), never triggering unsolicited permission dialogs.
@MainActor
public final class RecentPhotoStripMonitor: ObservableObject {
    public static let freshnessWindowSeconds: TimeInterval = 60

    @Published public var suggestion: RecentPhotoSuggestion?

    private var dismissedIds: Set<String> = []
    private var expiryTask: Task<Void, Never>?
    private var screenshotObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    private let isDemoMode: Bool

    public init(isDemoMode: Bool = false) {
        self.isDemoMode = isDemoMode
        guard !isDemoMode else { return }

        screenshotObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.userDidTakeScreenshotNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 900_000_000)
                self?.refresh()
            }
        }

        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
    }

    deinit {
        if let obs = screenshotObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = foregroundObserver { NotificationCenter.default.removeObserver(obs) }
        expiryTask?.cancel()
    }

    public func refresh() {
        guard !isDemoMode else { return }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            if suggestion != nil { suggestion = nil }
            return
        }

        let cutoff = Date().addingTimeInterval(-Self.freshnessWindowSeconds)
        let fetchOptions = PHFetchOptions()
        fetchOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        fetchOptions.predicate = NSPredicate(format: "mediaType == %d AND creationDate >= %@", PHAssetMediaType.image.rawValue, cutoff as NSDate)
        fetchOptions.fetchLimit = 3

        let dismissed = dismissedIds
        let assets = PHAsset.fetchAssets(with: fetchOptions)
        var chosen: PHAsset? = nil
        assets.enumerateObjects { asset, _, stop in
            if dismissed.contains(asset.localIdentifier) { return }
            if chosen == nil || asset.mediaSubtypes.contains(.photoScreenshot) {
                chosen = asset
                if asset.mediaSubtypes.contains(.photoScreenshot) {
                    stop.pointee = true
                }
            }
        }

        guard let asset = chosen, let created = asset.creationDate else {
            if suggestion != nil { suggestion = nil }
            return
        }

        if suggestion?.id == asset.localIdentifier {
            scheduleExpiry(for: created, assetId: asset.localIdentifier)
            return
        }

        let reqOptions = PHImageRequestOptions()
        reqOptions.deliveryMode = .highQualityFormat
        reqOptions.resizeMode = .fast
        reqOptions.isNetworkAccessAllowed = false

        let assetId = asset.localIdentifier
        let isShot = asset.mediaSubtypes.contains(.photoScreenshot)

        PHImageManager.default().requestImage(
            for: asset,
            targetSize: CGSize(width: 140, height: 140),
            contentMode: .aspectFill,
            options: reqOptions
        ) { [weak self] image, _ in
            guard let img = image else { return }
            Task { @MainActor [weak self] in
                guard let self = self, !self.dismissedIds.contains(assetId) else { return }
                withAnimation(MotionCurves.foldOpen) {
                    self.suggestion = RecentPhotoSuggestion(
                        id: assetId,
                        thumbnail: img,
                        isScreenshot: isShot,
                        createdAt: created
                    )
                }
                self.scheduleExpiry(for: created, assetId: assetId)
            }
        }
    }

    public func dismissCurrent() {
        if let id = suggestion?.id {
            dismissedIds.insert(id)
        }
        expiryTask?.cancel()
        withAnimation(MotionCurves.foldClose) {
            suggestion = nil
        }
    }

    public func consumeCurrent(completion: @escaping (UIImage) -> Void) {
        guard let current = suggestion else { return }
        let assetId = current.id
        let fallbackThumb = current.thumbnail
        dismissCurrent()

        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil)
        guard let asset = fetch.firstObject else {
            completion(fallbackThumb)
            return
        }

        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        options.isSynchronous = false

        PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
            let fullImage = data.flatMap { UIImage(data: $0) } ?? fallbackThumb
            DispatchQueue.main.async {
                completion(fullImage)
            }
        }
    }

    private func scheduleExpiry(for createdAt: Date, assetId: String) {
        expiryTask?.cancel()
        let remaining = max(2.0, Self.freshnessWindowSeconds + 5.0 - Date().timeIntervalSince(createdAt))
        expiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            guard !Task.isCancelled, let self = self else { return }
            if self.suggestion?.id == assetId {
                withAnimation(MotionCurves.foldClose) {
                    self.suggestion = nil
                }
            }
        }
    }
}
