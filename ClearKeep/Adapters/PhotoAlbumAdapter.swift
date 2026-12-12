import Foundation
@preconcurrency import Photos

enum PhotoAlbumAdapter {
    /// Full access is required to prove arbitrary protected-album membership.
    static func snapshot() -> AlbumSnapshot {
        #if DEBUG
        if let isolated = readOnlyQASnapshot(bundleID: Bundle.main.bundleIdentifier) { return isolated }
        #endif
        return snapshot(access: PHPhotoLibrary.authorizationStatus(for: .readWrite), fullSnapshot: fetchFullSnapshot)
    }
    #if DEBUG
    static func readOnlyQASnapshot(bundleID: String?) -> AlbumSnapshot? {
        bundleID == "com.upupdays.stillmint.deviceqap0" ? .init(fullAccess: true) : nil
    }
    #endif
    static func snapshot(access: PHAuthorizationStatus, fullSnapshot: () -> AlbumSnapshot) -> AlbumSnapshot {
        guard access == .authorized else { return .init(fullAccess: false) }
        return fullSnapshot()
    }
    private static func fetchFullSnapshot() -> AlbumSnapshot {
        var members: [String: Set<String>] = [:], titles: [String: String] = [:]
        let collections = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        collections.enumerateObjects { collection, _, _ in
            var ids = Set<String>()
            PHAsset.fetchAssets(in: collection, options: nil).enumerateObjects { asset, _, _ in ids.insert(asset.localIdentifier) }
            members[collection.localIdentifier] = ids
            titles[collection.localIdentifier] = collection.localizedTitle ?? L10n.text("Untitled album")
        }
        return .init(fullAccess: true, membersByAlbumID: members, titlesByAlbumID: titles)
    }
}
