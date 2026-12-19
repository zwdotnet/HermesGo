import SwiftUI
import UIKit

/// Shared in-memory cache for authenticated remote chat images.
final class RemoteImageMemoryCache {
    static let shared = RemoteImageMemoryCache()

    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 80
        return c
    }()

    func image(forKey key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    func store(_ image: UIImage, forKey key: String) {
        cache.setObject(image, forKey: key as NSString)
    }

    func clear() {
        cache.removeAllObjects()
    }
}

/// Authenticated remote thumbnail loader that uses the app's configured URLSession (cookies / Bearer headers)
/// instead of `AsyncImage`'s unauthenticated `URLSession.shared`, with one-tap fullscreen preview & failure retry.
struct AuthenticatedRemoteImageView: View {
    let urlString: String
    let theme: AppTheme
    let loadData: (String) async throws -> Data
    let onPreview: (UIImage) -> Void

    @State private var image: UIImage?
    @State private var isLoading: Bool = false
    @State private var failed: Bool = false
    @State private var reloadToken: Int = 0

    var body: some View {
        Group {
            if let uiImg = image {
                Button {
                    Haptic.light()
                    onPreview(uiImg)
                } label: {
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
                        Text("重试")
                            .font(.system(size: 11))
                            .foregroundColor(theme.textTertiary)
                    }
                    .frame(width: 96, height: 96)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(theme.surfaceElevated)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(theme.border, lineWidth: 0.7)
                    )
                }
                .buttonStyle(.plain)
            } else {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(theme.surfaceElevated)
                    .frame(width: 96, height: 96)
                    .overlay(
                        Group {
                            if isLoading {
                                ProgressView().scaleEffect(0.75)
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
        if let cached = RemoteImageMemoryCache.shared.image(forKey: urlString) {
            image = cached
            failed = false
            isLoading = false
            return
        }
        isLoading = true
        failed = false
        do {
            let data = try await loadData(urlString)
            guard !Task.isCancelled else { return }
            let decoded: UIImage? = await Task.detached(priority: .userInitiated) {
                UIImage(data: data)
            }.value
            guard !Task.isCancelled else { return }
            if let decoded = decoded {
                RemoteImageMemoryCache.shared.store(decoded, forKey: urlString)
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
