import Foundation
import Photos
import UniformTypeIdentifiers

/// Saving received photos and videos to the photo library. It asks only to add (iOS's
/// "Add Photos Only"): droplet never sees the library. The file stays in droplet's Received
/// folder too.
enum PhotoSaver {
    enum Kind { case photo, video }

    /// A photo or video Photos can take, by its name (or else its type); nil for anything else.
    static func kind(name: String, mime: String) -> Kind? {
        let t = UTType(filenameExtension: (name as NSString).pathExtension) ?? UTType(mimeType: mime)
        guard let t else { return nil }
        if t.conforms(to: .movie) { return .video }
        if t.conforms(to: .image), !t.conforms(to: .svg), t != .ico { return .photo }
        return nil
    }

    struct Refused: LocalizedError {
        var errorDescription: String? { "droplet isn't allowed to add to Photos. Turn it on in Settings, droplet, Photos." }
    }

    /// Asks once (iOS remembers the answer). True if droplet may add to the library.
    static func allowed() async -> Bool {
        let s = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        return s == .authorized || s == .limited
    }

    static func save(_ url: URL, name: String, kind: Kind) async throws {
        guard await allowed() else { throw Refused() }
        try await PHPhotoLibrary.shared().performChanges {
            let opts = PHAssetResourceCreationOptions()
            opts.originalFilename = name
            opts.shouldMoveFile = false
            PHAssetCreationRequest.forAsset().addResource(with: kind == .video ? .video : .photo, fileURL: url, options: opts)
        }
    }
}
