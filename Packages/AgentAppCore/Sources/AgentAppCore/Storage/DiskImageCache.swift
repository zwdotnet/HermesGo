import CryptoKit
import Foundation
import ImageIO
import UIKit

/// Backend-agnostic disk + cost-bounded memory image cache with ImageIO thumbnail downsampling.
/// Keeps list scrolling memory flat while preserving full-resolution loading for fullscreen zoom preview.
public final class DiskImageCache {
    public static let shared = DiskImageCache()

    public static let defaultDiskByteLimit: UInt64 = 150 * 1024 * 1024 // 150 MB
    public static let defaultMemoryByteLimit: Int = 32 * 1024 * 1024   // 32 MB

    public let diskByteLimit: UInt64
    private let ioQueue = DispatchQueue(label: "\(AgentAppIdentity.current.subsystemPrefix).core.diskimagecache", qos: .utility)
    private let fileManager = FileManager.default
    private let cacheDirectoryURL: URL
    private var memoryWarningObserver: NSObjectProtocol?
    private var pendingPruneScheduled: Bool = false

    private let memoryCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = DiskImageCache.defaultMemoryByteLimit
        c.countLimit = 120
        return c
    }()

    public init(directoryURL: URL? = nil, diskByteLimit: UInt64 = DiskImageCache.defaultDiskByteLimit) {
        self.diskByteLimit = max(16 * 1024, diskByteLimit)
        if let customDir = directoryURL {
            self.cacheDirectoryURL = customDir
        } else {
            AgentAppIdentity.markStorageInitialized()
            let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            let storageDir = AgentAppIdentity.current.storageDirectoryName
            self.cacheDirectoryURL = caches.appendingPathComponent("\(storageDir)/ImageCache", isDirectory: true)
        }
        try? fileManager.createDirectory(at: cacheDirectoryURL, withIntermediateDirectories: true)

        self.memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.clearMemory()
        }

        ioQueue.async { [weak self] in
            self?.pruneDiskIfNeededLocked()
        }
    }

    // MARK: - Key Hashing

    public static func cacheKey(for identifier: String) -> String {
        let digest = SHA256.hash(data: Data(identifier.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func cacheKey(for data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func fileURL(forKey key: String) -> URL {
        cacheDirectoryURL.appendingPathComponent("\(key).img")
    }

    private static func memoryKey(forKey key: String, maxPixelSize: CGFloat?) -> NSString {
        if let px = maxPixelSize, px > 0 {
            return "\(key)@\(Int(px.rounded()))" as NSString
        }
        return "\(key)@full" as NSString
    }

    private static func imageCost(_ image: UIImage) -> Int {
        if let cg = image.cgImage {
            return max(1024, cg.bytesPerRow * cg.height)
        }
        let w = Int(image.size.width * image.scale)
        let h = Int(image.size.height * image.scale)
        return max(1024, w * h * 4)
    }

    // MARK: - ImageIO Downsampling

    public static func downsample(data: Data, maxPixelSize: CGFloat) -> UIImage? {
        guard !data.isEmpty else { return nil }
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else {
            return UIImage(data: data)
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize)
        ]
        if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
            return UIImage(cgImage: cgImage)
        }
        return UIImage(data: data)
    }

    public static func downsample(fileURL: URL, maxPixelSize: CGFloat) -> UIImage? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, options as CFDictionary) else {
            return (try? Data(contentsOf: fileURL)).flatMap { UIImage(data: $0) }
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize)
        ]
        if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
            return UIImage(cgImage: cgImage)
        }
        return (try? Data(contentsOf: fileURL)).flatMap { UIImage(data: $0) }
    }

    // MARK: - Memory Cache Access

    public func cachedImage(forKey key: String, maxPixelSize: CGFloat? = nil) -> UIImage? {
        memoryCache.object(forKey: Self.memoryKey(forKey: key, maxPixelSize: maxPixelSize))
    }

    public func storeInMemory(_ image: UIImage, forKey key: String, maxPixelSize: CGFloat? = nil) {
        memoryCache.setObject(
            image,
            forKey: Self.memoryKey(forKey: key, maxPixelSize: maxPixelSize),
            cost: Self.imageCost(image)
        )
    }

    public func clearMemory() {
        memoryCache.removeAllObjects()
    }

    // MARK: - Disk Persistence

    /// Synchronously writes image bytes on the cache I/O queue (safe to call from background parsing tasks)
    /// and coalesces disk-budget pruning onto `ioQueue` so continuous sync writes never exceed `diskByteLimit`.
    @discardableResult
    public func storeDataSync(_ data: Data, key overrideKey: String? = nil) -> String {
        let key = overrideKey ?? Self.cacheKey(for: data)
        let url = fileURL(forKey: key)
        ioQueue.sync {
            if !fileManager.fileExists(atPath: cacheDirectoryURL.path) {
                try? fileManager.createDirectory(at: cacheDirectoryURL, withIntermediateDirectories: true)
            }
            if !fileManager.fileExists(atPath: url.path) {
                try? data.write(to: url, options: .atomic)
                scheduleCoalescedPruneLocked()
            } else {
                try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            }
        }
        return key
    }

    public func storeData(_ data: Data, forKey key: String) {
        let url = fileURL(forKey: key)
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            if !self.fileManager.fileExists(atPath: self.cacheDirectoryURL.path) {
                try? self.fileManager.createDirectory(at: self.cacheDirectoryURL, withIntermediateDirectories: true)
            }
            try? data.write(to: url, options: .atomic)
            self.scheduleCoalescedPruneLocked()
        }
    }

    private func scheduleCoalescedPruneLocked() {
        guard !pendingPruneScheduled else { return }
        pendingPruneScheduled = true
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            self.pendingPruneScheduled = false
            self.pruneDiskIfNeededLocked()
        }
    }

    /// Drains all queued disk writes and coalesced LRU prune passes (deterministic for tests).
    public func flushSync() {
        ioQueue.sync {}
        ioQueue.sync {}
    }

    public func hasDiskEntry(forKey key: String) -> Bool {
        fileManager.fileExists(atPath: fileURL(forKey: key).path)
    }

    public func loadImageSync(forKey key: String, maxPixelSize: CGFloat? = nil) -> UIImage? {
        if let hit = cachedImage(forKey: key, maxPixelSize: maxPixelSize) {
            return hit
        }
        let url = fileURL(forKey: key)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        let decoded: UIImage?
        if let px = maxPixelSize {
            decoded = Self.downsample(fileURL: url, maxPixelSize: px)
        } else if let data = try? Data(contentsOf: url) {
            decoded = UIImage(data: data)
        } else {
            decoded = nil
        }
        if let img = decoded {
            storeInMemory(img, forKey: key, maxPixelSize: maxPixelSize)
            ioQueue.async { [weak self] in
                try? self?.fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            }
        }
        return decoded
    }

    public func loadImage(forKey key: String, maxPixelSize: CGFloat? = nil) async -> UIImage? {
        if let hit = cachedImage(forKey: key, maxPixelSize: maxPixelSize) {
            return hit
        }
        return await Task.detached(priority: .userInitiated) { [self] in
            self.loadImageSync(forKey: key, maxPixelSize: maxPixelSize)
        }.value
    }

    public func diskUsageBytes() -> UInt64 {
        ioQueue.sync {
            guard let files = try? fileManager.contentsOfDirectory(
                at: cacheDirectoryURL,
                includingPropertiesForKeys: [.fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { return 0 }
            var total: UInt64 = 0
            for url in files {
                if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                    total += UInt64(max(0, size))
                }
            }
            return total
        }
    }

    public func clearAll() {
        clearMemory()
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            if let files = try? self.fileManager.contentsOfDirectory(at: self.cacheDirectoryURL, includingPropertiesForKeys: nil) {
                for url in files {
                    try? self.fileManager.removeItem(at: url)
                }
            }
        }
    }

    private func pruneDiskIfNeededLocked() {
        guard let files = try? fileManager.contentsOfDirectory(
            at: cacheDirectoryURL,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var entries: [(url: URL, size: UInt64, date: Date)] = []
        var total: UInt64 = 0
        for url in files {
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = UInt64(max(0, vals?.fileSize ?? 0))
            let date = vals?.contentModificationDate ?? .distantPast
            entries.append((url, size, date))
            total += size
        }

        guard total > diskByteLimit else { return }
        let target = UInt64(Double(diskByteLimit) * 0.80)
        entries.sort { $0.date < $1.date }
        for item in entries where total > target {
            try? fileManager.removeItem(at: item.url)
            total = total >= item.size ? (total - item.size) : 0
        }
    }
}
