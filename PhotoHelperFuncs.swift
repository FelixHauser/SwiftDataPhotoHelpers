//
//  PhotoHelperFuncs_Fixed_claude.swift
//  RoadTripJournal / TestNuvol
//
//  HOW TO ADOPT
//  1. Add this file to the target that previously used PhotoHelperFuncs.swift.
//  2. Remove (or keep commented) PhotoHelperFuncs.swift from compilation.
//  3. All public function signatures are identical — no call-site changes required.

import Foundation
import SwiftUI
import ImageIO
import OSLog

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.app", category: "photos")

private nonisolated func logError(_ message: String) {
    Task { @MainActor in logger.error("\(message, privacy: .public)") }
}


// MARK: - ThumbnailCache

// ── Changes ───────────────────────────────────────────────────────────────
// • @unchecked Sendable added — NSCache is internally thread-safe; the
//   compiler cannot verify this, so @unchecked is the correct annotation
// • Cache cost formula corrected: was width×height×scale (dimensionless),
//   now width×height×scale²×4 so costs are in bytes and totalCostLimit
//   (100 MB) has a real effect on eviction
// ─────────────────────────────────────────────────────────────────────────

/// An in-memory LRU cache for decoded `UIImage` thumbnails.
///
/// Keyed by strings of the form `"\(filename)_\(Int(maxSize))"`.
/// The total memory limit is 100 MB; individual entry costs are computed
/// as RGBA bytes so the limit is meaningful.
///
/// Use `ThumbnailCache.shared` — do not instantiate directly.
nonisolated final class ThumbnailCache: @unchecked Sendable {

    /// The shared singleton instance.
    static let shared = ThumbnailCache()

    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit     = 300
        c.totalCostLimit = 100 * 1024 * 1024
        return c
    }()

    private init() {}

    /// Returns the cached image for `key`, or `nil` if not present.
    ///
    /// - Parameter key: Cache key in the form `"\(filename)_\(Int(maxSize))"`.
    func image(forKey key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    /// Stores `image` in the cache under `key`.
    ///
    /// Cost is computed as RGBA bytes so `totalCostLimit` drives eviction correctly.
    ///
    /// - Parameters:
    ///   - image: The image to cache.
    ///   - key: Cache key in the form `"\(filename)_\(Int(maxSize))"`.
    func setImage(_ image: UIImage, forKey key: String) {
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }

    /// Removes the cached image for `key`.
    ///
    /// - Parameter key: The cache key to evict.
    func removeImage(forKey key: String) {
        cache.removeObject(forKey: key as NSString)
    }

    /// Removes all images from the cache.
    func removeAllImages() {
        cache.removeAllObjects()
    }
}


// MARK: - Private helpers

// ── Changes ───────────────────────────────────────────────────────────────
// • Extracted from identical inline block duplicated in imageFromPath and
//   imageFromPathAsync — a fix in one now automatically applies to both
// ─────────────────────────────────────────────────────────────────────────

/// Scales `image` proportionally so its width matches `width` points,
/// preserving aspect ratio.
///
/// - Parameters:
///   - image: The source image to resize.
///   - width: The target width in points.
/// - Returns: A new `UIImage` rendered at the requested width.
private func resized(_ image: UIImage, toWidth width: Double) -> UIImage {
    let scale = width / image.size.width
    let size  = CGSize(width: width, height: image.size.height * scale)
    return UIGraphicsImageRenderer(size: size).image { _ in
        image.draw(in: CGRect(origin: .zero, size: size))
    }
}



// MARK: - File deletion

// ── Changes ───────────────────────────────────────────────────────────────
// • Early-return bug fixed: original always returned after the iCloud attempt,
//   permanently orphaning locally-stored files on devices with iCloud configured
// • NSFileCoordinator added: prevents races with the iCloud daemon (bird)
//   during deletion — without it a deleted file can reappear after a sync
// • Logger replaces print()
// ─────────────────────────────────────────────────────────────────────────

/// Deletes the photo file for `filename` from whichever storage location holds it.
///
/// Checks the iCloud container first. If the file is found there and the
/// coordinated deletion succeeds, local storage is not touched. If iCloud is not
/// configured, the file was not in the container, or the deletion fails, the
/// local documents directory is tried.
///
/// - Parameter filename: The bare filename (not a full path) as returned by
///   `savePhoto(_:)` or `savePhotoAsync(_:prefix:)`.
/// - Note: Synchronous. `url(forUbiquityContainerIdentifier:)` may block on
///   slow iCloud connections — do not call from the main thread.
nonisolated func deletePhoto(filename: String) {
    var deleted = false

    if let iCloudBase = FileManager.default.url(forUbiquityContainerIdentifier: nil)?
            .appending(component: "Documents") {
        let fileURL = iCloudBase.appending(component: filename)

        if FileManager.default.fileExists(atPath: fileURL.path) {
            let coordinator = NSFileCoordinator()
            var coordinationError: NSError?

            coordinator.coordinate(writingItemAt: fileURL, options: .forDeleting,
                                   error: &coordinationError) { coordinatedURL in
                do {
                    try FileManager.default.removeItem(at: coordinatedURL)
                    deleted = true
                } catch {
                    logError("iCloud delete failed: \(error.localizedDescription)")
                }
            }

            if let e = coordinationError {
                logError("iCloud delete coordination error: \(e.localizedDescription)")
            }
        }
    }

    if !deleted {
        let localURL = URL.documentsDirectory.appending(component: filename)
        try? FileManager.default.removeItem(at: localURL)
    }
}


// MARK: - Image downsampling

/// Decodes only the pixels needed for `maxPointSize` using `CGImageSource`,
/// producing a memory-efficient thumbnail without loading the full-resolution
/// image into RAM.
///
/// `kCGImageSourceCreateThumbnailWithTransform` is set to `true`, so EXIF
/// orientation metadata is baked into the output pixels automatically.
///
/// - Parameters:
///   - fileURL: The on-disk URL of the source image file.
///   - maxPointSize: The longest dimension of the output thumbnail in points.
///   - scale: The display scale factor (e.g. `UIScreen.main.scale`).
/// - Returns: A `UIImage` thumbnail, or `nil` if the source could not be read.
nonisolated func downsampleImage(at fileURL: URL, to maxPointSize: CGFloat, scale: CGFloat) -> UIImage? {
    let maxPixelSize = maxPointSize * scale

    let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, sourceOptions) else { return nil }

    let downsampleOptions = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceShouldCacheImmediately:         true,
        kCGImageSourceCreateThumbnailWithTransform:   true,
        kCGImageSourceThumbnailMaxPixelSize:          maxPixelSize
    ] as CFDictionary

    guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, downsampleOptions) else { return nil }
    return UIImage(cgImage: cgImage, scale: scale, orientation: .up)
}


// MARK: - URL resolution

// ── Changes ───────────────────────────────────────────────────────────────
// • Stub detection added: fileExists() returns true for iCloud placeholders;
//   now checks ubiquitousItemDownloadingStatus before returning an iCloud URL
// • Accepts both .current and .downloaded: .downloaded means data is present
//   locally (though potentially not the latest synced version), which is better
//   than returning nil and showing nothing to the user
// • startDownloadingUbiquitousItem called on stub detection so the next call
//   may succeed once the download completes
// • appending(component:) replaces appendingPathComponent(_:)
// • URL.documentsDirectory replaces FileManager.default.urls(for:in:)[0]
// ─────────────────────────────────────────────────────────────────────────

/// Returns the on-disk URL for `filename`, or `nil` if the file is not locally available.
///
/// Checks the iCloud container first. Returns that URL if the file's download
/// status is `.current` (fully synced) or `.downloaded` (locally present, possibly
/// not the latest version). If only a stub is present, triggers a download so the
/// next call may succeed, and returns `nil` so the caller can show a placeholder.
/// Falls back to the local documents directory when iCloud is not configured or
/// the file is not in the container.
///
/// - Parameter filename: The bare filename as returned by `savePhoto(_:)` or
///   `savePhotoAsync(_:prefix:)`.
/// - Returns: A readable file URL, or `nil` if the data is not yet available locally.
/// - Note: Synchronous. Do not call from the main thread.
nonisolated func photoURL(filename: String) -> URL? {
    if let iCloudBase = FileManager.default.url(forUbiquityContainerIdentifier: nil)?
            .appending(component: "Documents") {
        let fileURL = iCloudBase.appending(component: filename)

        if FileManager.default.fileExists(atPath: fileURL.path) {
            let values = try? fileURL.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
            let status = values?.ubiquitousItemDownloadingStatus

            if status == .current || status == .downloaded {
                return fileURL
            }

            try? FileManager.default.startDownloadingUbiquitousItem(at: fileURL)
            return nil
        }
    }

    let localURL = URL.documentsDirectory.appending(component: filename)
    return FileManager.default.fileExists(atPath: localURL.path) ? localURL : nil
}


// MARK: - Synchronous image loading

// ── Changes ───────────────────────────────────────────────────────────────
// • Resize logic extracted to shared resized(_:toWidth:) helper
// ─────────────────────────────────────────────────────────────────────────

/// Loads the image at `filename` and optionally scales it to `width` points
/// wide, preserving aspect ratio.
///
/// - Parameters:
///   - filename: The bare filename as returned by `savePhoto(_:)`.
///   - width: Optional target width in points. Pass `nil` to load at the
///     original resolution.
/// - Returns: A SwiftUI `Image`, or `nil` if the file is missing or cannot
///   be decoded.
/// - Note: Synchronous. Do not call from the main thread.
/// - SeeAlso: `imageFromPathAsync(filename:resizeTo:)`
func imageFromPath(filename: String?, resizeTo width: Double? = nil) -> Image? {
    guard let path    = filename,
          let data    = loadPhoto(filename: path),
          let uiImage = UIImage(data: data)
    else { return nil }

    if let width {
        return Image(uiImage: resized(uiImage, toWidth: width))
    } else {
        return Image(uiImage: uiImage)
    }
}

// ── Changes ───────────────────────────────────────────────────────────────
// • Resize logic extracted to shared resized(_:toWidth:) helper
// ─────────────────────────────────────────────────────────────────────────

/// Async version of `imageFromPath(filename:resizeTo:)`.
///
/// File I/O runs on the global concurrent pool (via `loadPhotoAsync`), so the
/// calling actor — typically `@MainActor` in a view — is not blocked.
///
/// - Parameters:
///   - filename: The bare filename as returned by `savePhotoAsync(_:prefix:)`.
///   - width: Optional target width in points. Pass `nil` to load at the
///     original resolution.
/// - Returns: A SwiftUI `Image`, or `nil` if the file is missing or cannot
///   be decoded.
/// - SeeAlso: `imageFromPath(filename:resizeTo:)`
func imageFromPathAsync(filename: String?, resizeTo width: Double? = nil) async -> Image? {
    guard let path    = filename,
          let data    = await loadPhotoAsync(filename: path),
          let uiImage = UIImage(data: data)
    else { return nil }

    if let width {
        return Image(uiImage: resized(uiImage, toWidth: width))
    } else {
        return Image(uiImage: uiImage)
    }
}


// MARK: - Raw data loading

// ── Changes ───────────────────────────────────────────────────────────────
// • NSFileCoordinator added for iCloud reads: the iCloud daemon may write to
//   or move files during sync; coordinating the read prevents partial data
// • URL.documentsDirectory replaces FileManager.default.urls(for:in:)[0]
// • appending(component:) replaces appendingPathComponent(_:)
// • Logger replaces print()
// ─────────────────────────────────────────────────────────────────────────

/// Synchronously loads the raw image data for `filename`.
///
/// Tries the iCloud container first via a coordinated read, then falls back to
/// the local documents directory.
///
/// - Parameter filename: The bare filename as returned by `savePhoto(_:)`.
/// - Returns: The raw `Data` for the image file, or `nil` if not found.
/// - Note: Synchronous. Do not call from the main thread.
/// - SeeAlso: `loadPhotoAsync(filename:)`
func loadPhoto(filename: String) -> Data? {
    if let iCloudBase = FileManager.default.url(forUbiquityContainerIdentifier: nil)?
            .appending(component: "Documents") {
        let fileURL = iCloudBase.appending(component: filename)

        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var result: Data?

        coordinator.coordinate(readingItemAt: fileURL, options: .withoutChanges,
                               error: &coordinationError) { coordinatedURL in
            result = try? Data(contentsOf: coordinatedURL)
        }

        if let e = coordinationError {
            logError("iCloud read coordination error: \(e.localizedDescription)")
        }

        if let data = result { return data }
    }

    let localURL = URL.documentsDirectory.appending(component: filename)
    return try? Data(contentsOf: localURL)
}

// ── Changes ───────────────────────────────────────────────────────────────
// • Task.detached { }.value replaced with @concurrent: moves execution off
//   the calling actor while preserving task-priority inheritance, which
//   Task.detached silently discards
// • NSFileCoordinator added for iCloud reads
// • URL.documentsDirectory and appending(component:) replace older APIs
// • Logger replaces print()
// ─────────────────────────────────────────────────────────────────────────

/// Async version of `loadPhoto(filename:)`.
///
/// Runs on the global concurrent pool so the calling actor is never blocked
/// by file I/O.
///
/// - Parameter filename: The bare filename as returned by `savePhotoAsync(_:prefix:)`.
/// - Returns: The raw `Data` for the image file, or `nil` if not found.
/// - SeeAlso: `loadPhoto(filename:)`
@concurrent
func loadPhotoAsync(filename: String) async -> Data? {
    if let iCloudBase = FileManager.default.url(forUbiquityContainerIdentifier: nil)?
            .appending(component: "Documents") {
        let fileURL = iCloudBase.appending(component: filename)

        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var result: Data?

        coordinator.coordinate(readingItemAt: fileURL, options: .withoutChanges,
                               error: &coordinationError) { coordinatedURL in
            result = try? Data(contentsOf: coordinatedURL)
        }

        if let e = coordinationError {
            logError("iCloud read coordination error: \(e.localizedDescription)")
        }

        if let data = result { return data }
    }

    let localURL = URL.documentsDirectory.appending(component: filename)
    return try? Data(contentsOf: localURL)
}


// MARK: - Thumbnail loading

// ── Changes ───────────────────────────────────────────────────────────────
// • @concurrent added: CPU-heavy downsampling runs on the concurrent pool
//   while preserving task-priority inheritance
// ─────────────────────────────────────────────────────────────────────────

/// Returns a thumbnail `UIImage` for `filename`, serving from the in-memory
/// `ThumbnailCache` when available and decoding from disk otherwise.
///
/// Cache key format: `"\(filename)_\(Int(maxSize))"`.
///
/// - Parameters:
///   - filename: The bare filename as returned by `savePhoto(_:)` or
///     `savePhotoAsync(_:prefix:)`.
///   - maxSize: The longest dimension of the thumbnail in points. Default `200`.
///   - scale: The display scale factor. Default `3.0` (3× Retina).
/// - Returns: A `UIImage` thumbnail, or `nil` if the file is not found or is
///   an iCloud stub not yet downloaded.
/// - SeeAlso: `loadThumbnail(fileURL:maxSize:scale:)`
@concurrent
func loadThumbnail(filename: String, maxSize: CGFloat = 200, scale: CGFloat = 3.0) async -> UIImage? {
    let cacheKey = "\(filename)_\(Int(maxSize))"
    if let cached = ThumbnailCache.shared.image(forKey: cacheKey) { return cached }

    guard let fileURL = photoURL(filename: filename) else { return nil }
    return await loadThumbnail(fileURL: fileURL, maxSize: maxSize, scale: scale)
}

// ── Changes ───────────────────────────────────────────────────────────────
// • Task.detached { }.value replaced with @concurrent
// ─────────────────────────────────────────────────────────────────────────

/// Decodes and caches a thumbnail for a known file URL.
///
/// The CPU-intensive `CGImageSource` downsampling runs on the global concurrent
/// pool. The result is stored in `ThumbnailCache` so subsequent calls for the
/// same file and size are served from memory.
///
/// - Parameters:
///   - fileURL: The on-disk URL of the source image.
///   - maxSize: The longest dimension of the thumbnail in points. Default `200`.
///   - scale: The display scale factor. Default `3.0` (3× Retina).
/// - Returns: A `UIImage` thumbnail, or `nil` if decoding fails.
/// - SeeAlso: `loadThumbnail(filename:maxSize:scale:)`
@concurrent
func loadThumbnail(fileURL: URL, maxSize: CGFloat = 200, scale: CGFloat = 3.0) async -> UIImage? {
    let filename = fileURL.lastPathComponent
    let cacheKey = "\(filename)_\(Int(maxSize))"

    if let cached = ThumbnailCache.shared.image(forKey: cacheKey) { return cached }

    let image = downsampleImage(at: fileURL, to: maxSize, scale: scale)

    if let image {
        ThumbnailCache.shared.setImage(image, forKey: cacheKey)
    }

    return image
}


// MARK: - Photo saving

// ── Changes ───────────────────────────────────────────────────────────────
// • NSFileCoordinator added for iCloud writes: signals the daemon so the file
//   is picked up for sync immediately after the write completes
// • Simplified return path: `return photoFilename` replaces the original
//   `if let name = photoFilename { return name }; return nil`
// • URL.documentsDirectory and appending(component:) replace older APIs
// • Logger replaces print()
// ─────────────────────────────────────────────────────────────────────────

/// Synchronously saves `photoData` to iCloud (preferred) or the local documents
/// directory (fallback), and returns the generated filename.
///
/// The caller must persist the returned filename — typically as a `SwiftData`
/// model attribute — to retrieve or delete the file later.
///
/// - Parameter photoData: The raw JPEG data to save. Passing `nil` returns `nil`.
/// - Returns: The generated filename (`UUID + ".jpg"`), or `nil` if both iCloud
///   and local storage fail.
/// - Note: Synchronous. Do not call from the main thread.
/// - SeeAlso: `savePhotoAsync(_:prefix:)`
func savePhoto(photoData: Data?) -> String? {
    guard let imageData = photoData else { return nil }

    let filename = UUID().uuidString + ".jpg"
    var photoFilename: String?

    if let iCloudBase = FileManager.default.url(forUbiquityContainerIdentifier: nil)?
            .appending(component: "Documents") {
        try? FileManager.default.createDirectory(at: iCloudBase, withIntermediateDirectories: true)
        let fileURL = iCloudBase.appending(component: filename)

        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var writeError: Error?

        coordinator.coordinate(writingItemAt: fileURL, options: .forReplacing,
                               error: &coordinationError) { coordinatedURL in
            do {
                try imageData.write(to: coordinatedURL)
            } catch {
                writeError = error
            }
        }

        if coordinationError == nil && writeError == nil {
            photoFilename = filename
        } else if let e = coordinationError ?? writeError {
            logError("Error saving to iCloud: \(e.localizedDescription)")
        }
    }

    if photoFilename == nil {
        let localURL = URL.documentsDirectory.appending(component: filename)
        do {
            try imageData.write(to: localURL)
            photoFilename = filename
        } catch {
            logError("Error saving locally: \(error.localizedDescription)")
        }
    }

    return photoFilename
}

// ── Changes ───────────────────────────────────────────────────────────────
// • Task.detached { }.value replaced with @concurrent
// • NSFileCoordinator added for iCloud writes
// • URL.documentsDirectory and appending(component:) replace older APIs
// • Logger replaces print()
// ─────────────────────────────────────────────────────────────────────────

/// Async version of `savePhoto(_:)` with an optional filename prefix.
///
/// Generates a filename of the form `"\(sani(prefix))@\(UUID).jpg"`. The prefix
/// — typically a sanitised trip name — can be recovered later via
/// `String.tripFromFilename`. Runs on the global concurrent pool.
///
/// The caller must persist the returned filename in the data model.
///
/// - Parameters:
///   - photoData: The raw JPEG data to save. Passing `nil` returns `nil`.
///   - prefix: An optional label (e.g. a trip name) prepended to the UUID.
///     Sanitised via `String.sani` before being embedded in the filename.
/// - Returns: The generated filename, or `nil` if both storage locations fail.
/// - SeeAlso: `savePhoto(_:)`
@concurrent
func savePhotoAsync(photoData: Data?, prefix: String? = nil) async -> String? {
    guard let imageData = photoData else { return nil }

    let filename = (prefix?.sani ?? "") + "@" + UUID().uuidString + ".jpg"
    var photoFilename: String?

    if let iCloudBase = FileManager.default.url(forUbiquityContainerIdentifier: nil)?
            .appending(component: "Documents") {
        try? FileManager.default.createDirectory(at: iCloudBase, withIntermediateDirectories: true)
        let fileURL = iCloudBase.appending(component: filename)

        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var writeError: Error?

        coordinator.coordinate(writingItemAt: fileURL, options: .forReplacing,
                               error: &coordinationError) { coordinatedURL in
            do {
                try imageData.write(to: coordinatedURL)
            } catch {
                writeError = error
            }
        }

        if coordinationError == nil && writeError == nil {
            photoFilename = filename
        } else if let e = coordinationError ?? writeError {
            logError("Error saving to iCloud: \(e.localizedDescription)")
        }
    }

    if photoFilename == nil {
        let localURL = URL.documentsDirectory.appending(component: filename)
        do {
            try imageData.write(to: localURL)
            photoFilename = filename
        } catch {
            logError("Error saving locally: \(error.localizedDescription)")
        }
    }

    return photoFilename
}

