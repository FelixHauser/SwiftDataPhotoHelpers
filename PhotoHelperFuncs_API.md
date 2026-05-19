# PhotoHelperFuncs — API Reference

Single-file photo helper for iCloud + local document storage on iOS.
Drop into any target that needs to save, load, thumbnail, or delete user photos.

---

## ThumbnailCache

```swift
nonisolated final class ThumbnailCache: @unchecked Sendable
```

In-memory LRU cache for decoded `UIImage` thumbnails. Backed by `NSCache`, which evicts automatically under memory pressure.

- **Singleton** — use `ThumbnailCache.shared`; do not instantiate directly.
- **Key format** — `"\(filename)_\(Int(maxSize))"` so different sizes of the same file get independent entries.
- **Count limit** — 300 images.
- **Memory limit** — 100 MB, computed as RGBA bytes (`width × height × scale² × 4`) so eviction kicks in at a meaningful threshold.
- **Thread safety** — `NSCache` is internally thread-safe; `@unchecked Sendable` is correct here because the compiler cannot verify this automatically.

### Methods

| Method | Description |
|---|---|
| `image(forKey:) -> UIImage?` | Returns the cached image, or `nil` if not present. |
| `setImage(_:forKey:)` | Stores an image. Cost is computed as RGBA bytes. |
| `removeImage(forKey:)` | Evicts a single entry. |
| `removeAllImages()` | Evicts all entries. |

---

## deletePhoto(filename:)

```swift
nonisolated func deletePhoto(filename: String)
```

Deletes the photo file from whichever storage location holds it.

- Checks the **iCloud ubiquity container** first. If the file exists there, performs a coordinated delete via `NSFileCoordinator` to signal the iCloud daemon and prevent the file from reappearing after sync.
- If the iCloud delete succeeds, **local storage is not touched**.
- Falls back to the **local Documents directory** if iCloud is not configured, the file was not in the container, or the coordinated delete fails.

**Parameter** — `filename`: bare filename as returned by `savePhoto` or `savePhotoAsync`. Not a full path.

> **Note** — Synchronous. `url(forUbiquityContainerIdentifier:)` may block on slow iCloud connections. Do not call from the main thread.

---

## downsampleImage(at:to:scale:)

```swift
nonisolated func downsampleImage(at fileURL: URL, to maxPointSize: CGFloat, scale: CGFloat) -> UIImage?
```

Decodes the minimum number of pixels needed for the requested display size using `CGImageSource`. The full-resolution image is **never loaded into RAM**.

- `kCGImageSourceCreateThumbnailWithTransform: true` — EXIF orientation is baked into the output pixels automatically. No manual rotation needed for iPhone photos.
- `kCGImageSourceShouldCacheImmediately: true` — the decoded bitmap is cached by ImageIO on first use.
- Output dimensions are in pixels (`maxPointSize × scale`), so the result is sharp on all display densities.

**Returns** — a `UIImage` at `scale`, oriented `.up`, or `nil` if the source cannot be read.

> This is the internal engine behind `loadThumbnail`. It is public so callers with a known URL can bypass the filename-to-URL resolution step.

---

## photoURL(filename:)

```swift
nonisolated func photoURL(filename: String) -> URL?
```

Resolves a bare filename to a readable on-disk URL, handling iCloud stubs transparently.

**Resolution order:**

1. Checks the **iCloud container** Documents directory.
2. If the file exists and its `ubiquitousItemDownloadingStatus` is `.current` (fully synced) or `.downloaded` (locally present, possibly not the latest version) → returns the URL.
3. If only a **stub** is present → calls `startDownloadingUbiquitousItem` to schedule a download, returns `nil`.
4. Falls back to the **local Documents directory**.

**Returns** — a readable `URL`, or `nil` if the data is not yet available locally (stub case).

> **Note** — Synchronous. Do not call from the main thread.

---

## imageFromPath(filename:resizeTo:)

```swift
func imageFromPath(filename: String?, resizeTo width: Double? = nil) -> Image?
```

Loads the full-resolution image and returns a SwiftUI `Image`. Optionally scales it to `width` points wide (preserving aspect ratio) using `UIGraphicsImageRenderer`.

> **Important** — This function decodes the **entire image** into memory before resizing. For display purposes, `loadThumbnail` is always more memory-efficient because it uses `CGImageSource` to decode only the pixels needed. Reserve this function for cases where you genuinely need full-resolution output as a SwiftUI `Image`.

> **Note** — Synchronous. Do not call from the main thread.

---

## imageFromPathAsync(filename:resizeTo:)

```swift
func imageFromPathAsync(filename: String?, resizeTo width: Double? = nil) async -> Image?
```

Async version of `imageFromPath`. File I/O runs on the global concurrent pool via `loadPhotoAsync`, so the calling actor is not blocked.

Same memory caveat applies: the full image is decoded before any resize. Prefer `loadThumbnail` for display.

---

## loadPhoto(filename:)

```swift
func loadPhoto(filename: String) -> Data?
```

Synchronously loads raw image data for `filename`. Tries the iCloud container first via a coordinated `NSFileCoordinator` read (prevents partial data during sync), then falls back to local Documents.

**Returns** — raw `Data`, or `nil` if the file is not found.

> **Note** — Synchronous. Do not call from the main thread. This function exists to support `imageFromPath`. For all other use cases, prefer `loadPhotoAsync`.

---

## loadPhotoAsync(filename:)

```swift
@concurrent
func loadPhotoAsync(filename: String) async -> Data?
```

Async version of `loadPhoto`. Runs on the global concurrent pool (`@concurrent`) so the calling actor — typically `@MainActor` in a SwiftUI view — is never blocked.

Uses `NSFileCoordinator` for iCloud reads. Falls back to local Documents.

**Returns** — raw `Data`, or `nil` if the file is not found.

> Use this when you need full-resolution data: share sheets, photo editors, saving to the Photos library, etc.

---

## loadThumbnail(filename:maxSize:scale:)

```swift
@concurrent
func loadThumbnail(filename: String, maxSize: CGFloat = 200, scale: CGFloat = 3.0) async -> UIImage?
```

**The primary display function.** Returns a memory-efficient `UIImage` thumbnail for `filename`, serving from `ThumbnailCache` when available.

- Calls `photoURL(filename:)` to resolve the URL (handles iCloud stubs and returns `nil` if the file is not yet downloaded).
- On cache miss, delegates to `loadThumbnail(fileURL:maxSize:scale:)` for downsampling.
- Cache key: `"\(filename)_\(Int(maxSize))"`.

**Parameters:**
- `maxSize` — longest dimension of the output thumbnail in points. Pass the actual display size (e.g. `160` for a card, `300` for a detail view) — only those pixels are decoded.
- `scale` — display scale factor. Pass `displayScale` from the SwiftUI environment for sharp rendering on all devices.

**Returns** — a cached or freshly decoded `UIImage`, or `nil` if the file is an iCloud stub not yet downloaded.

---

## loadThumbnail(fileURL:maxSize:scale:)

```swift
@concurrent
func loadThumbnail(fileURL: URL, maxSize: CGFloat = 200, scale: CGFloat = 3.0) async -> UIImage?
```

Same as `loadThumbnail(filename:)` but accepts a known URL directly, skipping the filename-to-URL resolution step. Use when you already have the URL (e.g. from `photoURL`).

Writes the result to `ThumbnailCache` on decode.

---

## savePhoto(photoData:)

```swift
func savePhoto(photoData: Data?) -> String?
```

Synchronously saves raw JPEG data and returns the generated filename (`UUID + ".jpg"`).

- Tries the **iCloud container** first via `NSFileCoordinator`. On success, iCloud picks up the file for sync immediately.
- Falls back to the **local Documents directory**.

**Returns** — the generated filename, or `nil` if both storage locations fail. Persist this filename in your data model.

> **Note** — Synchronous. Does not support the prefix naming scheme. Prefer `savePhotoAsync` in all new code.

---

## savePhotoAsync(photoData:prefix:)

```swift
@concurrent
func savePhotoAsync(photoData: Data?, prefix: String? = nil) async -> String?
```

**The primary save function.** Async version of `savePhoto` with an optional filename prefix.

- Filename format: `"\(sani(prefix))@\(UUID).jpg"`. The prefix (typically a trip name or entity name) can be recovered later via `String.tripFromFilename`.
- `prefix` is sanitised via `String.sani` before embedding — `@` is percent-encoded as `%40` so it cannot be confused with the `@` separator.
- Uses `NSFileCoordinator` for iCloud writes. Falls back to local Documents.

**Returns** — the generated filename. **Persist this in your data model** — it is the only way to retrieve or delete the file later.

---

## String Extensions (String+Sanitize.swift)

Supporting extensions used by `savePhotoAsync`.

| Property | Description |
|---|---|
| `sani` | Percent-encodes the string for safe embedding in a filename. Uses `urlPathAllowed` with `@` additionally excluded, so `@` encodes as `%40` and cannot be confused with the filename separator. |
| `unsani` | Reverses `sani`. Calls `removingPercentEncoding`. |
| `tripFromFilename` | Extracts the prefix from a filename generated by `savePhotoAsync`. Splits on the first `@` and decodes via `unsani`. |
