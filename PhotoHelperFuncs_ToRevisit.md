

## Functions to Remove

### `imageFromPath(filename:resizeTo:)` and `imageFromPathAsync(filename:resizeTo:)`

**Why redundant:**
Both functions load the full-resolution image into memory and then optionally resize it using `UIGraphicsImageRenderer`. This means the entire JPEG is decoded before any scaling — expensive in both memory and time. `loadThumbnail` does the same display job using `CGImageSource`, which decodes only the pixels needed for the requested size. It is strictly cheaper, and it caches the result.

The only thing `imageFromPath` adds over `loadThumbnail` is returning a SwiftUI `Image` directly, but that is a one-liner:
```swift
// Replace this:
let image = await imageFromPathAsync(filename: path, resizeTo: 160)

// With this:
let uiImage = await loadThumbnail(filename: path, maxSize: 160, scale: displayScale)
let image   = uiImage.map { Image(uiImage: $0) }
```

For full-resolution display (full-screen photo viewer, share sheet, export), use `loadPhotoAsync` instead:
```swift
let data    = await loadPhotoAsync(filename: path)
let uiImage = data.flatMap { UIImage(data: $0) }
```

---

### `loadPhoto(filename:)` synchronous

**Why redundant:**
Its only caller in the file is `imageFromPath`. If `imageFromPath` is removed, `loadPhoto` has no purpose. `loadPhotoAsync` does everything `loadPhoto` does, without the main-thread risk. There is no scenario in a SwiftUI / async-first codebase where the synchronous version is preferable.

**Migration:** replace all call sites with `await loadPhotoAsync(filename:)`.

---

### `resized(_:toWidth:)` private helper

**Why redundant:**
Only exists to serve `imageFromPath` and `imageFromPathAsync`. Removed automatically when those two functions go.

---

### `savePhoto(photoData:)` synchronous

**Why redundant:**
- Does not support the prefix naming scheme (`savePhotoAsync` generates `"\(prefix)@\(UUID).jpg"`; `savePhoto` generates bare `"\(UUID).jpg"`).
- Synchronous — dangerous to call from the main thread; `savePhotoAsync` is the safe replacement.
- In a SwiftUI / SwiftData app there is never a good reason to call the synchronous version.

**Migration:**
```swift
// Replace this:
let filename = savePhoto(photoData: data)

// With this:
let filename = await savePhotoAsync(photoData: data, prefix: tripName)
```

If existing records were saved without a prefix (bare UUID filenames), `String.tripFromFilename` returns an empty string for them — that is harmless. The filename itself is still valid for loading and deletion.

---

## Functions to Keep

| Function | Role |
|---|---|
| `ThumbnailCache` | In-memory LRU cache. Used internally by `loadThumbnail`. |
| `deletePhoto(filename:)` | Coordinated iCloud + local delete. No async replacement needed. |
| `downsampleImage(at:to:scale:)` | CGImageSource engine. Internal to `loadThumbnail`. |
| `photoURL(filename:)` | URL resolution + stub detection. Used internally and useful standalone. |
| `loadPhotoAsync(filename:)` | Full-resolution raw data. For share sheets, editors, export. |
| `loadThumbnail(filename:maxSize:scale:)` | **Primary display function.** Cached, memory-efficient. |
| `loadThumbnail(fileURL:maxSize:scale:)` | Same, from a known URL. |
| `savePhotoAsync(photoData:prefix:)` | **Primary save function.** Async, prefixed filenames, NSFileCoordinator. |

---

## Migration Checklist for RoadTripJournal

Before deleting the redundant functions, audit RoadTripJournal for these call sites:

- [ ] `imageFromPath(filename:resizeTo:)` — replace with `loadThumbnail` + `Image(uiImage:)`
- [ ] `imageFromPathAsync(filename:resizeTo:)` — same replacement
- [ ] `loadPhoto(filename:)` — replace with `await loadPhotoAsync(filename:)`
- [ ] `savePhoto(photoData:)` — replace with `await savePhotoAsync(photoData:prefix:)`

After migration:
- [ ] Delete `imageFromPath`, `imageFromPathAsync`, `loadPhoto`, `resized`, `savePhoto` from `PhotoHelperFuncs.swift`
- [ ] Confirm build is clean and zero warnings

---

## Notes on `downsampleImage` and `photoURL`

Both are currently `nonisolated` public functions. They could be made `private` if no call site in RoadTripJournal uses them directly (both are primarily helpers for `loadThumbnail`). Check before hiding them.
