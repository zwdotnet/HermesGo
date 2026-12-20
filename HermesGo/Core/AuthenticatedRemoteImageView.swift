import SwiftUI
import UIKit

/// Shared in-memory + disk-backed cache wrapper for authenticated remote chat images.
/// Keeps list thumbnails downsampled to bound RAM while retaining original bytes on disk for zoom preview.
final class RemoteImageMemoryCache {
    static let shared = RemoteImageMemoryCache()

    func image(forKey key: String, maxPixelSize: CGFloat? = nil) -> UIImage? {
        let diskKey = DiskImageCache.cacheKey(for: key)
        return DiskImageCache.shared.cachedImage(forKey: diskKey, maxPixelSize: maxPixelSize)
    }

    func store(_ image: UIImage, forKey key: String, maxPixelSize: CGFloat? = nil) {
        let diskKey = DiskImageCache.cacheKey(for: key)
        DiskImageCache.shared.storeInMemory(image, forKey: diskKey, maxPixelSize: maxPixelSize)
    }

    func clear() {
        DiskImageCache.shared.clearMemory()
    }
}

/// Authenticated remote thumbnail loader backed by `DiskImageCache` + downsampling.
/// Uses the app's configured authenticated loader (cookies / Bearer headers) instead of `AsyncImage`.
struct AuthenticatedRemoteImageView: View {
    let urlString: String
    let theme: AppTheme
    var isInlineCard: Bool = false
    let loadData: (String) async throws -> Data
    let onPreview: (UIImage) -> Void

    @State private var image: UIImage?
    @State private var isLoading: Bool = false
    @State private var failed: Bool = false
    @State private var reloadToken: Int = 0

    private var thumbnailMaxPixels: CGFloat {
        isInlineCard ? 960 : 320
    }

    var body: some View {
        Group {
            if let uiImg = image {
                Button {
                    Haptic.light()
                    let diskKey = DiskImageCache.cacheKey(for: urlString)
                    Task {
                        let full = await DiskImageCache.shared.loadImage(forKey: diskKey, maxPixelSize: nil)
                        onPreview(full ?? uiImg)
                    }
                } label: {
                    if isInlineCard {
                        Image(uiImage: uiImg)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: .infinity, maxHeight: 280, alignment: .leading)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .stroke(theme.border, lineWidth: 0.7)
                            )
                    } else {
                        Image(uiImage: uiImg)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 96, height: 96)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(theme.border, lineWidth: 0.7)
                            )
                    }
                }
                .buttonStyle(.plain)
            } else if failed {
                Button {
                    Haptic.light()
                    reloadToken &+= 1
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(theme.textSecondary)
                        Text(isInlineCard ? "图片加载失败 · 点击重试" : "重试")
                            .font(.system(size: 11.5))
                            .foregroundColor(theme.textTertiary)
                    }
                    .frame(width: isInlineCard ? nil : 96, height: isInlineCard ? 120 : 96)
                    .frame(maxWidth: isInlineCard ? .infinity : nil)
                    .background(
                        RoundedRectangle(cornerRadius: isInlineCard ? 14 : 12, style: .continuous)
                            .fill(theme.surfaceElevated)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: isInlineCard ? 14 : 12, style: .continuous)
                            .stroke(theme.border, lineWidth: 0.7)
                    )
                }
                .buttonStyle(.plain)
            } else {
                RoundedRectangle(cornerRadius: isInlineCard ? 14 : 12, style: .continuous)
                    .fill(theme.surfaceElevated)
                    .frame(width: isInlineCard ? nil : 96, height: isInlineCard ? 140 : 96)
                    .frame(maxWidth: isInlineCard ? .infinity : nil)
                    .overlay(
                        Group {
                            if isLoading {
                                ProgressView().scaleEffect(0.8)
                            } else {
                                Image(systemName: "photo")
                                    .foregroundColor(theme.textTertiary)
                            }
                        }
                    )
            }
        }
        .task(id: "\(urlString)#\(reloadToken)") {
            await loadIfNeeded()
        }
    }

    @MainActor
    private func loadIfNeeded() async {
        let diskKey = DiskImageCache.cacheKey(for: urlString)
        let targetPx = thumbnailMaxPixels

        if let memHit = DiskImageCache.shared.cachedImage(forKey: diskKey, maxPixelSize: targetPx) {
            image = memHit
            failed = false
            isLoading = false
            return
        }

        if let diskHit = await DiskImageCache.shared.loadImage(forKey: diskKey, maxPixelSize: targetPx) {
            guard !Task.isCancelled else { return }
            image = diskHit
            failed = false
            isLoading = false
            return
        }

        isLoading = true
        failed = false
        do {
            let data = try await loadData(urlString)
            guard !Task.isCancelled else { return }
            DiskImageCache.shared.storeData(data, forKey: diskKey)
            let decoded: UIImage? = await Task.detached(priority: .userInitiated) {
                DiskImageCache.downsample(data: data, maxPixelSize: targetPx)
            }.value
            guard !Task.isCancelled else { return }
            if let decoded = decoded {
                DiskImageCache.shared.storeInMemory(decoded, forKey: diskKey, maxPixelSize: targetPx)
                image = decoded
                failed = false
            } else {
                failed = true
            }
        } catch {
            if !Task.isCancelled {
                failed = true
            }
        }
        isLoading = false
    }
}
