import Foundation
import S3Core

/// Finds what is new in a folder between two looks at it.
public struct FolderWatch: Sendable {
    /// More would take too many requests each time.
    public static let limit = 10_000
    public struct TooLarge: Error { public init() {} }

    private var known: [String: String]?

    public init() {}

    /// The folders and objects that are new or have new contents. Nothing on the first look.
    public mutating func look(folders: [String], objects: [S3Object]) -> [String] {
        var now = Dictionary(folders.map { ($0, "") }) { $1 }
        for object in objects { now[object.key] = "\(object.etag ?? "") \(object.size) \(object.modified?.timeIntervalSince1970 ?? 0)" }
        defer { known = now }
        guard let known else { return [] }
        return now.filter { known[$0.key] != $0.value }.map(\.key).sorted()
    }

    /// The contents of one folder, without what is in its subfolders.
    public static func contents(_ service: S3Service, bucket: String, prefix: String) async throws -> (folders: [String], objects: [S3Object]) {
        var folders: [String] = [], objects: [S3Object] = [], token: String?
        repeat {
            let page = try await service.list(bucket: bucket, prefix: prefix, after: token)
            folders += page.folders
            objects += page.objects.filter { $0.key != prefix }
            token = page.next
            if token != nil, folders.count + objects.count >= limit { throw TooLarge() }
        } while token != nil
        return (folders, objects)
    }
}
