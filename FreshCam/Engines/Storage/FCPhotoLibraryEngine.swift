import Foundation
import Photos
import UIKit
import ImageIO
import UniformTypeIdentifiers

/// Non-destructive local vault (`FreshCamVault`) + zero-reencode `PHAssetCreationRequest` Photos exporter.
/// Saving raw HEIC bytes directly ensures Apple Adaptive HDR Gain Map, Depth, Mattes, and Styles 3 boxes stay intact!
@MainActor
public final class FCPhotoLibraryEngine: ObservableObject {
    @Published public private(set) var items: [FCVaultItem] = []
    @Published public private(set) var latestThumbnail: UIImage? = nil
    @Published public private(set) var lastError: String? = nil

    public let vaultURL: URL
    private let indexURL: URL
    private var thumbnailCache: [UUID: UIImage] = [:]

    public init(directory: URL? = nil) {
        let root = directory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("FreshCamVault", isDirectory: true)
        self.vaultURL = root
        self.indexURL = root.appendingPathComponent("vault_index.json")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        loadIndex()
    }

    public func url(for fileName: String) -> URL {
        vaultURL.appendingPathComponent(fileName, isDirectory: false)
    }

    public func thumbnail(for item: FCVaultItem) -> UIImage? {
        if let cached = thumbnailCache[item.id] { return cached }
        let fileURL = url(for: item.displayFileName)
        guard let src = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 360
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let ui = UIImage(cgImage: cg)
        thumbnailCache[item.id] = ui
        return ui
    }

    public func saveNewCapture(
        displayHEIC: Data,
        originalData: Data,
        originalExtension: String,
        rawDNGData: Data?,
        modeLabel: String,
        lensLabel: String,
        pipelineBadge: String,
        hasHDRGainMap: Bool,
        hasPortraitDepth: Bool,
        hasStyles3: Bool,
        recipe: FCEditRecipe,
        exportToPhotos: Bool = true
    ) async throws -> FCVaultItem {
        let id = UUID()
        let dispName = "\(id.uuidString)_disp.heic"
        let origName = "\(id.uuidString)_orig.\(originalExtension)"
        let rawName: String? = rawDNGData == nil ? nil : "\(id.uuidString).dng"

        try displayHEIC.write(to: url(for: dispName), options: .atomic)
        try originalData.write(to: url(for: origName), options: .atomic)
        if let rawDNGData, let rawName {
            try rawDNGData.write(to: url(for: rawName), options: .atomic)
        }

        var localID: String? = nil
        if exportToPhotos {
            localID = await exportHEICToSystemPhotos(data: displayHEIC, pairedDNG: rawDNGData)
        }

        let item = FCVaultItem(
            id: id,
            createdAt: Date(),
            displayFileName: dispName,
            originalFileName: origName,
            rawDNGFileName: rawName,
            modeLabel: modeLabel,
            lensLabel: lensLabel,
            pipelineBadge: pipelineBadge,
            hasHDRGainMap: hasHDRGainMap,
            hasPortraitDepth: hasPortraitDepth,
            hasStyles3: hasStyles3,
            recipe: recipe,
            photoKitLocalIdentifier: localID
        )

        items.insert(item, at: 0)
        persistIndex()
        latestThumbnail = UIImage(data: displayHEIC)
        return item
    }

    /// Updates a vault item's display image & recipe and exports the freshly rendered HEIC
    /// (with Skin/Texture + Adaptive HDR Gain Map + Styles 3) directly to the main iPhone Photos gallery!
    public func updateAndExportToPhotos(
        item: FCVaultItem,
        exported: FCExportedHEIC,
        newRecipe: FCEditRecipe
    ) async throws -> Bool {
        let newDispName = "\(item.id.uuidString)_edit_\(Int(Date().timeIntervalSince1970)).heic"
        try exported.data.write(to: url(for: newDispName), options: .atomic)
        let oldDisp = item.displayFileName

        let photoID = await exportHEICToSystemPhotos(data: exported.data, pairedDNG: nil)

        thumbnailCache.removeValue(forKey: item.id)
        if let idx = items.firstIndex(where: { $0.id == item.id }) {
            items[idx].displayFileName = newDispName
            items[idx].recipe = newRecipe
            if let photoID { items[idx].photoKitLocalIdentifier = photoID }
            persistIndex()
            if idx == 0 { latestThumbnail = thumbnail(for: items[idx]) ?? UIImage(data: exported.data) }
        }
        try? FileManager.default.removeItem(at: url(for: oldDisp))
        return photoID != nil
    }

    public func delete(_ item: FCVaultItem) {
        items.removeAll { $0.id == item.id }
        persistIndex()
        try? FileManager.default.removeItem(at: url(for: item.displayFileName))
        try? FileManager.default.removeItem(at: url(for: item.originalFileName))
        if let raw = item.rawDNGFileName {
            try? FileManager.default.removeItem(at: url(for: raw))
        }
        refreshLatestThumbnail()
    }

    /// Saves raw HEIC bytes byte-for-byte via `PHAssetCreationRequest` so iOS NEVER re-encodes
    /// and strips Adaptive HDR Gain Maps, Portrait Depth, Semantic Mattes, or Styles 3 boxes!
    public func exportHEICToSystemPhotos(data: Data, pairedDNG: Data?) async -> String? {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            lastError = "Photos add permission not granted."
            return nil
        }

        return await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            let idBox = FCValueBox<String?>(nil)

            PHPhotoLibrary.shared().performChanges({
                let req = PHAssetCreationRequest.forAsset()
                let heicOpts = PHAssetResourceCreationOptions()
                heicOpts.uniformTypeIdentifier = UTType.heic.identifier
                req.addResource(with: .photo, data: data, options: heicOpts)

                if let pairedDNG {
                    let dngOpts = PHAssetResourceCreationOptions()
                    dngOpts.uniformTypeIdentifier = "com.adobe.raw-image"
                    req.addResource(with: .alternatePhoto, data: pairedDNG, options: dngOpts)
                }
                idBox.set(req.placeholderForCreatedAsset?.localIdentifier)
            }) { success, error in
                if let error {
                    FCLogger.storage.error("Photos save failed: \(error.localizedDescription)")
                }
                cont.resume(returning: success ? idBox.get() : nil)
            }
        }
    }

    private func loadIndex() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([FCVaultItem].self, from: data) else { return }
        items = decoded
        refreshLatestThumbnail()
    }

    private func persistIndex() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    private func refreshLatestThumbnail() {
        guard let first = items.first,
              let data = try? Data(contentsOf: url(for: first.displayFileName)) else {
            latestThumbnail = nil
            return
        }
        latestThumbnail = UIImage(data: data)
    }
}
