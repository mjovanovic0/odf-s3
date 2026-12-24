import AWSS3
import Foundation
import Smithy

/// One object that wasn't deleted.
public struct DeleteFailure: Sendable {
    public var key: String
    public var error: any Error
}

/// Calls that change objects, and the ones that prepare a change.
extension S3Service {
    // MARK: Preparing

    /// Every object under a prefix, subfolders included, page by page.
    public func listAll(bucket: String, prefix: String, onPage: @Sendable ([S3Object]) async throws -> Void) async throws {
        var token: String?
        repeat {
            var options = ["--no-paginate", "--prefix", prefix]
            if let token { options += ["--continuation-token", token] }
            let output = try await perform("ListObjectsV2", bucket, prefix, options: options) { [token] in
                try await client.listObjectsV2(input: ListObjectsV2Input(bucket: bucket, continuationToken: token, prefix: prefix))
            }
            // A server that ignores the prefix must not get other objects into the list.
            try await onPage((output.contents ?? []).compactMap { object in
                object.key.flatMap { $0.hasPrefix(prefix) ? S3Object(key: $0, size: Int64(object.size ?? 0), modified: object.lastModified, etag: object.eTag) : nil }
            })
            try Task.checkCancellation()
            let next = output.isTruncated == true ? output.nextContinuationToken : nil
            token = next == token ? nil : next
        } while token != nil
    }

    /// What is stored under a key, or nil.
    public func existing(bucket: String, key: String) async throws -> S3Object? {
        do { return try await head(bucket: bucket, key: key) } catch let problem as S3Problem where problem.kind == .notFound { return nil }
    }

    // MARK: Uploading

    /// S3 takes at most 10,000 parts.
    public static func partSize(for size: Int64) -> Int {
        let step = Int64(1 << 20)
        return max(partSize, Int((size / 9000 + step) / step * step))
    }

    /// Uploads a file, in parts when it is larger than one part. A cancelled or failed upload leaves nothing behind.
    public func upload(_ file: URL, bucket: String, key: String, contentType: String? = nil, contentEncoding: String? = nil,
                       metadata: [String: String]? = nil, progress: @Sendable (Int64) -> Void = { _ in }) async throws {
        func state() throws -> (size: Int64, modified: Date?) {
            let values = try FileManager.default.attributesOfItem(atPath: file.resolvingSymlinksInPath().path)
            return ((values[.size] as? NSNumber)?.int64Value ?? 0, values[.modificationDate] as? Date)
        }
        let before = try state(), handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        /// Parts from two states of a file would make an object that never existed.
        func checkUnchanged(_ sent: Int64) throws {
            let after = try state()
            guard sent == before.size, after == before else {
                throw S3Problem(kind: .changed, operation: "PutObject", bucket: bucket, target: key, host: connection.host, port: connection.port, message: "The file changed during the upload")
            }
        }

        let size = Self.partSize(for: before.size), first = try handle.read(upToCount: size) ?? Data()
        guard first.count == size else {
            try checkUnchanged(Int64(first.count))
            _ = try await perform("PutObject", bucket, key, options: ["--key", key, "--body", file.lastPathComponent]) {
                try await client.putObject(input: PutObjectInput(
                    body: .data(first), bucket: bucket, contentEncoding: contentEncoding, contentType: contentType, key: key, metadata: metadata))
            }
            progress(Int64(first.count))
            return
        }

        let started = try await perform("CreateMultipartUpload", bucket, key, options: ["--key", key]) {
            try await client.createMultipartUpload(input: CreateMultipartUploadInput(
                bucket: bucket, contentEncoding: contentEncoding, contentType: contentType, key: key, metadata: metadata))
        }
        guard let id = started.uploadId else { throw URLError(.badServerResponse) }
        do {
            var parts: [S3ClientTypes.CompletedPart] = [], data = first, number = 1, sent: Int64 = 0
            while !data.isEmpty {
                try Task.checkCancellation()
                let part = try await perform("UploadPart", bucket, key, options: ["--key", key, "--part-number", "\(number)", "--upload-id", id]) {
                    [data, number] in
                    try await client.uploadPart(input: UploadPartInput(
                        body: .data(data), bucket: bucket, key: key, partNumber: number, uploadId: id))
                }
                parts.append(.init(eTag: part.eTag, partNumber: number))
                sent += Int64(data.count)
                progress(sent)
                data = try handle.read(upToCount: size) ?? Data()
                number += 1
            }
            try checkUnchanged(sent)
            _ = try await perform("CompleteMultipartUpload", bucket, key, options: ["--key", key, "--upload-id", id]) { [parts] in
                try await client.completeMultipartUpload(input: CompleteMultipartUploadInput(
                    bucket: bucket, key: key, multipartUpload: .init(parts: parts), uploadId: id))
            }
        } catch {
            // Unfinished parts take up space without showing in any listing. In a task of its own, because this one may be cancelled.
            await Task.detached {
                _ = try? await self.perform("AbortMultipartUpload", bucket, key, options: ["--key", key, "--upload-id", id]) {
                    try await self.client.abortMultipartUpload(input: AbortMultipartUploadInput(bucket: bucket, key: key, uploadId: id))
                }
            }.value
            throw error
        }
    }

    /// Stores an object without contents, such as the one that stands for an empty folder.
    public func putEmpty(bucket: String, key: String) async throws {
        _ = try await perform("PutObject", bucket, key, options: ["--key", key]) {
            try await client.putObject(input: PutObjectInput(body: .data(Data()), bucket: bucket, key: key))
        }
    }

    /// The largest object that one copy request takes.
    public static let copyLimit: Int64 = 5 << 30

    /// Copies an object on the server, with its metadata and tags.
    public func copy(bucket: String, key: String, toBucket: String, toKey: String) async throws {
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~/")
        let source = "\(bucket)/\(key)".addingPercentEncoding(withAllowedCharacters: plain) ?? ""
        _ = try await perform("CopyObject", toBucket, toKey, options: ["--key", toKey, "--copy-source", source]) {
            try await client.copyObject(input: CopyObjectInput(bucket: toBucket, copySource: source, key: toKey))
        }
    }

    /// Uploads that were started and neither finished nor aborted. For the checks.
    package func unfinishedUploads(bucket: String, prefix: String = "") async throws -> Int {
        try await perform("ListMultipartUploads", bucket, prefix) {
            try await client.listMultipartUploads(input: ListMultipartUploadsInput(bucket: bucket, prefix: prefix)).uploads?.count ?? 0
        }
    }

    // MARK: Deleting

    /// S3 takes at most this many keys in one request.
    public static let deleteLimit = 1000

    public func delete(bucket: String, key: String) async throws {
        _ = try await perform("DeleteObject", bucket, key, options: ["--key", key]) {
            try await client.deleteObject(input: DeleteObjectInput(bucket: bucket, key: key))
        }
    }

    /// Deletes up to `deleteLimit` objects, and returns the ones that are still there. Throws when none were deleted.
    public func delete(bucket: String, keys: [String]) async throws -> [DeleteFailure] {
        precondition(keys.count <= Self.deleteLimit)
        // XML can't hold control characters, so such keys go one by one.
        let isPlain = { (key: String) in !key.unicodeScalars.contains { $0.value < 32 || $0.value == 0xFFFE || $0.value == 0xFFFF } }
        let plain = keys.filter(isPlain), odd = keys.filter { !isPlain($0) }
        var failures = await deleteOneByOne(bucket, odd)
        guard !plain.isEmpty else { return failures }
        do {
            let output = try await perform("DeleteObjects", bucket, "\(plain.count) objects", options: ["--delete", "file://keys.json"]) {
                try await client.deleteObjects(input: DeleteObjectsInput(
                    bucket: bucket, delete: .init(objects: plain.map { .init(key: $0) }, quiet: true)))
            }
            failures += (output.errors ?? []).map { error in
                var problem = S3Problem(kind: S3Problem.kind(status: nil, code: error.code, operation: "DeleteObject"), operation: "DeleteObject",
                                        bucket: bucket, target: error.key ?? "", host: connection.host, port: connection.port)
                problem.code = error.code
                problem.message = error.message
                return DeleteFailure(key: error.key ?? "", error: problem)
            }
        } catch let problem as S3Problem where problem.kind == .notSupported || problem.status == 400 && problem.kind == .other {
            // Some servers don't know this request, or want a checksum the SDK doesn't send.
            failures += await deleteOneByOne(bucket, plain)
            try Task.checkCancellation()
        }
        return failures
    }

    private func deleteOneByOne(_ bucket: String, _ keys: [String]) async -> [DeleteFailure] {
        await withTaskGroup(of: DeleteFailure?.self) { tasks in
            var failures: [DeleteFailure] = []
            for (index, key) in keys.enumerated() {
                if index >= 8, let done = await tasks.next(), let failure = done { failures.append(failure) }
                tasks.addTask {
                    do { try await self.delete(bucket: bucket, key: key) } catch { return DeleteFailure(key: key, error: error) }
                    return nil
                }
            }
            for await failure in tasks { if let failure { failures.append(failure) } }
            return failures
        }
    }

    // MARK: Tags

    public func tags(bucket: String, key: String) async throws -> [String: String] {
        let output: GetObjectTaggingOutput
        do {
            output = try await perform("GetObjectTagging", bucket, key, options: ["--key", key]) {
                try await client.getObjectTagging(input: GetObjectTaggingInput(bucket: bucket, key: key))
            }
        } catch let problem as S3Problem where problem.code == "NoSuchTagSet" { return [:] }  // Some servers say this for "no tags".
        return Dictionary((output.tagSet ?? []).compactMap { tag in tag.key.map { ($0, tag.value ?? "") } }) { $1 }
    }

    /// Replaces all tags of an object.
    public func setTags(_ tags: [String: String], bucket: String, key: String) async throws {
        guard !tags.isEmpty else {
            _ = try await perform("DeleteObjectTagging", bucket, key, options: ["--key", key]) {
                try await client.deleteObjectTagging(input: DeleteObjectTaggingInput(bucket: bucket, key: key))
            }
            return
        }
        let set = tags.sorted { $0.key < $1.key }
        let text = (try? String(data: JSONEncoder().encode(["TagSet": set.map { ["Key": $0.key, "Value": $0.value] }]), encoding: .utf8)) ?? "{}"
        _ = try await perform("PutObjectTagging", bucket, key, options: ["--key", key, "--tagging", text]) {
            try await client.putObjectTagging(input: PutObjectTaggingInput(
                bucket: bucket, key: key, tagging: .init(tagSet: set.map { .init(key: $0.key, value: $0.value) })))
        }
    }

    /// What S3 refuses, checked before anything is sent.
    public static func tagProblem(_ tags: [(key: String, value: String)]) -> String? {
        if tags.count > 10 { return "S3 lets an object have 10 tags or fewer." }
        if tags.contains(where: { $0.key.isEmpty }) { return "Each tag must have a key." }
        if Set(tags.map(\.key)).count < tags.count { return "Two tags have the same key." }
        if tags.contains(where: { $0.key.lowercased().hasPrefix("aws:") }) { return "A key cannot start with aws:." }
        if tags.contains(where: { $0.key.unicodeScalars.count > 128 }) { return "A key can have 128 characters or fewer." }
        if tags.contains(where: { $0.value.unicodeScalars.count > 256 }) { return "A value can have 256 characters or fewer." }
        return nil
    }
}
