import Foundation
import ImageIO
import Photos
import UIKit
import UniformTypeIdentifiers

/// iPhone の写真ライブラリの読み書き
final class PhotoLibraryService {
    private let imageManager = PHCachingImageManager()

    // MARK: - Authorization

    func requestReadWrite() async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        return status == .authorized || status == .limited
    }

    func requestAddOnly() async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        return status == .authorized || status == .limited
    }

    // MARK: - Save

    /// 画像データを写真ライブラリに保存し、作成されたアセットの localIdentifier を返す
    @discardableResult
    func save(_ data: Data, filename: String?) async throws -> String? {
        var createdId: String?
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = filename
            request.addResource(with: .photo, data: data, options: options)
            createdId = request.placeholderForCreatedAsset?.localIdentifier
        }
        return createdId
    }

    /// Live Photo（静止画 + 動画）として保存する。動画のファイルは保存時に移動される
    func saveLivePhoto(_ data: Data, movie: URL, filename: String?) async throws -> String? {
        var createdId: String?
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = filename
            request.addResource(with: .photo, data: data, options: options)
            let movieOptions = PHAssetResourceCreationOptions()
            movieOptions.shouldMoveFile = true
            request.addResource(with: .pairedVideo, fileURL: movie, options: movieOptions)
            createdId = request.placeholderForCreatedAsset?.localIdentifier
        }
        return createdId
    }

    // MARK: - Query

    func recentImages(limit: Int, before: Date? = nil, after: Date? = nil) -> [PHAsset] {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = limit
        var predicates = [NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)]
        if let before { predicates.append(NSPredicate(format: "creationDate < %@", before as NSDate)) }
        if let after { predicates.append(NSPredicate(format: "creationDate > %@", after as NSDate)) }
        options.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
        let result = PHAsset.fetchAssets(with: options)
        var assets: [PHAsset] = []
        result.enumerateObjects { asset, _, _ in assets.append(asset) }
        return assets
    }

    func asset(id: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
    }

    /// 一覧表示用の小さい JPEG。fit が true なら切り抜かず、長辺を side に収める（全画面表示用）
    func thumbnailJPEG(for asset: PHAsset, side: CGFloat = 300, fit: Bool = false) async -> Data? {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        let target = CGSize(width: side, height: side)
        let image: UIImage? = await withCheckedContinuation { cont in
            var resumed = false
            imageManager.requestImage(for: asset, targetSize: target, contentMode: fit ? .aspectFit : .aspectFill, options: options) { image, info in
                // 低画質の仮画像が先に来る場合は無視して本番を待つ
                if (info?[PHImageResultIsDegradedKey] as? Bool) == true { return }
                guard !resumed else { return }
                resumed = true
                cont.resume(returning: image)
            }
        }
        return image?.jpegData(compressionQuality: fit ? 0.8 : 0.7)
    }

    /// 元画像データ。convertHEIC が true なら HEIC を JPEG に変換（メタデータは保持）
    func fullImage(for asset: PHAsset, convertHEIC: Bool) async -> (data: Data, filename: String, mime: String)? {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        options.version = .current

        let result: (Data, String?)? = await withCheckedContinuation { cont in
            imageManager.requestImageDataAndOrientation(for: asset, options: options) { data, uti, _, _ in
                if let data { cont.resume(returning: (data, uti)) } else { cont.resume(returning: nil) }
            }
        }
        guard let (data, uti) = result else { return nil }

        var filename = PHAssetResource.assetResources(for: asset).first?.originalFilename ?? "IMG_\(Int(Date().timeIntervalSince1970)).jpg"
        let type = uti.flatMap { UTType($0) } ?? .jpeg

        if convertHEIC, type.conforms(to: .heic) || type.conforms(to: .heif),
           let jpeg = Self.convertToJPEG(data) {
            filename = (filename as NSString).deletingPathExtension + ".jpg"
            return (jpeg, filename, "image/jpeg")
        }
        return (data, filename, type.preferredMIMEType ?? "image/jpeg")
    }

    static func convertToJPEG(_ data: Data, quality: CGFloat = 0.92) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        let props = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImageFromSource(dest, src, 0, props)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}
