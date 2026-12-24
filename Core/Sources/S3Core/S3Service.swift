import AWSS3
import AWSSDKIdentity
import Foundation
import Smithy
import SmithyIdentity

public struct S3Object: Sendable, Equatable {
    public var key: String
    public var size: Int64
    public var modified: Date?
    public var etag: String?
    public var storageClass: String?

    // Known only after `head`.
    public var contentType: String?
    public var contentEncoding: String?
    public var encryption: String?
    public var versionID: String?
    public var metadata: [String: String] = [:]

    public init(key: String, size: Int64, modified: Date? = nil, etag: String? = nil, storageClass: String? = nil) {
        self.key = key
        self.size = size
        self.modified = modified
        self.etag = etag
        self.storageClass = storageClass
    }

    /// Stored packed, with a note for the reader to unpack it. "aws-chunked" is left over from uploading.
    public var isEncoded: Bool {
        let names = (contentEncoding ?? "").lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        return !names.allSatisfy { ["", "identity", "aws-chunked"].contains($0) }
    }
}

public struct S3Page: Sendable {
    public var folders: [String]
    public var objects: [S3Object]
    public var next: String?
}

public struct S3Bucket: Sendable, Equatable {
    public var name: String
    public var created: Date?
}

/// S3 calls for one connection. They throw `S3Problem`, `CertificateProblem` or `CancellationError`.
public final class S3Service: Sendable {
    /// Multipart parts and download ranges. S3 needs at least 5 MB for every part but the last.
    public static let partSize = 8 * 1024 * 1024

    private let connection: S3Connection
    private let client: S3Client
    /// Reads objects that `URLSession` would unpack on the way.
    private let rawClient: S3Client

    public init(_ connection: S3Connection, accepted: AcceptedCertificates? = nil, log: RequestLog? = nil) throws {
        self.connection = connection
        let accepted = accepted ?? AcceptedCertificates(always: connection.acceptedCertificates)
        let identity = AWSCredentialIdentity(accessKey: connection.accessKey, secret: connection.secretKey)
        func client(_ transport: any RequestSender) throws -> S3Client {
            S3Client(config: try S3Client.S3ClientConfig(
                awsCredentialIdentityResolver: StaticAWSCredentialIdentityResolver(identity),
                maxAttempts: 3,
                // Some servers reject the checksums the SDK adds by default.
                requestChecksumCalculation: connection.isAWS ? .whenSupported : .whenRequired,
                responseChecksumValidation: connection.isAWS ? .whenSupported : .whenRequired,
                ignoreConfiguredEndpointURLs: true,
                region: connection.region,
                forcePathStyle: connection.usesPathStyle,
                endpoint: connection.isAWS ? nil : connection.endpoint.absoluteString,
                httpClientEngine: SDKHTTPClient(transport: transport, connection: connection.name,
                                                endpoint: connection.endpoint, region: connection.region, log: log)))
        }
        self.client = try client(HTTPTransport(accepted: accepted))
        rawClient = try client(RawTransport(trust: TrustCheck(accepted: accepted, authorities: [])))
    }

    private func perform<T: Sendable>(_ operation: String, _ bucket: String? = nil, _ target: String = "", options: [String] = [],
                                      _ body: () async throws -> T) async throws -> T {
        let call = S3Call(operation: operation, bucket: bucket, target: target, options: options)
        do {
            return try await S3Call.$current.withValue(call) { try await body() }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw S3Problem.sorted(error, call: call, host: connection.host, port: connection.port)
        }
    }

    // MARK: Reading

    public func buckets() async throws -> [S3Bucket] {
        var found: [S3Bucket] = [], token: String?
        repeat {
            let output = try await perform("ListBuckets") { [token] in
                try await client.listBuckets(input: ListBucketsInput(continuationToken: token))
            }
            found += (output.buckets ?? []).compactMap { bucket in bucket.name.map { S3Bucket(name: $0, created: bucket.creationDate) } }
            // Guards against a server that repeats its token.
            token = output.continuationToken == token ? nil : output.continuationToken
        } while token != nil
        return found
    }

    /// One page of a folder. Folders come from the "/" in keys.
    public func list(bucket: String, prefix: String = "", after token: String? = nil, limit: Int = 1000) async throws -> S3Page {
        var options = ["--delimiter", "/", "--max-keys", "\(limit)", "--no-paginate"]
        if !prefix.isEmpty { options += ["--prefix", prefix] }
        if let token { options += ["--continuation-token", token] }
        let output = try await perform("ListObjectsV2", bucket, prefix, options: options) {
            try await client.listObjectsV2(input: ListObjectsV2Input(
                bucket: bucket, continuationToken: token, delimiter: "/", maxKeys: limit, prefix: prefix))
        }
        return S3Page(
            folders: (output.commonPrefixes ?? []).compactMap(\.prefix),
            objects: (output.contents ?? []).compactMap { object in
                object.key.map {
                    S3Object(key: $0, size: Int64(object.size ?? 0), modified: object.lastModified, etag: object.eTag,
                             storageClass: object.storageClass?.rawValue)
                }
            },
            next: output.isTruncated == true ? output.nextContinuationToken : nil)
    }

    public func head(bucket: String, key: String) async throws -> S3Object {
        let output = try await perform("HeadObject", bucket, key, options: ["--key", key]) {
            try await client.headObject(input: HeadObjectInput(bucket: bucket, key: key))
        }
        // S3 leaves the storage class out when it is STANDARD.
        var object = S3Object(key: key, size: Int64(output.contentLength ?? 0), modified: output.lastModified, etag: output.eTag,
                              storageClass: output.storageClass?.rawValue ?? "STANDARD")
        object.contentType = output.contentType
        object.contentEncoding = output.contentEncoding
        object.encryption = output.serverSideEncryption?.rawValue
        object.versionID = output.versionId
        object.metadata = output.metadata ?? [:]
        return object
    }

    /// Reads part of an object, as stored. Pass what `head` returned: `If-Match` then stops the read when the
    /// object has changed since.
    public func read(bucket: String, _ object: S3Object, from start: Int64 = 0, count: Int) async throws -> Data {
        let end = min(start + Int64(count), object.size) - 1
        guard end >= start else { return Data() }
        let range = "bytes=\(start)-\(end)"
        return try await perform("GetObject", bucket, object.key, options: ["--key", object.key, "--range", range, "/dev/stdout"]) {
            let output = try await (object.isEncoded ? rawClient : client).getObject(input: GetObjectInput(
                bucket: bucket, ifMatch: object.etag, key: object.key, range: range))
            let data = try await output.body?.readData() ?? Data()
            guard data.count == Int(end - start + 1) else { throw URLError(.networkConnectionLost) }
            return data
        }
    }

    /// Downloads in ranges, so memory use doesn't grow with the object. Writes the stored bytes, unchanged.
    @discardableResult
    public func download(bucket: String, key: String, to file: URL,
                         progress: @Sendable (Int64) -> Void = { _ in }) async throws -> S3Object {
        let object = try await head(bucket: bucket, key: key)
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var offset: Int64 = 0
        while offset < object.size {
            try Task.checkCancellation()
            let data = try await read(bucket: bucket, object, from: offset, count: Self.partSize)
            try handle.write(contentsOf: data)
            offset += Int64(data.count)
            progress(offset)
        }
        return object
    }

    /// "Enabled", "Suspended", or nil when the bucket was never versioned.
    public func versioning(bucket: String) async throws -> String? {
        try await perform("GetBucketVersioning", bucket) {
            try await client.getBucketVersioning(input: GetBucketVersioningInput(bucket: bucket)).status?.rawValue
        }
    }

    // MARK: Changing

    /// Uploads a file, in parts when it is larger than one part.
    public func upload(_ file: URL, bucket: String, key: String, contentType: String? = nil,
                       contentEncoding: String? = nil) async throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let first = try handle.read(upToCount: Self.partSize) ?? Data()
        guard first.count == Self.partSize else {
            _ = try await perform("PutObject", bucket, key, options: ["--key", key, "--body", file.lastPathComponent]) {
                try await client.putObject(input: PutObjectInput(
                    body: .data(first), bucket: bucket, contentEncoding: contentEncoding, contentType: contentType, key: key))
            }
            return
        }

        let started = try await perform("CreateMultipartUpload", bucket, key, options: ["--key", key]) {
            try await client.createMultipartUpload(input: CreateMultipartUploadInput(
                bucket: bucket, contentEncoding: contentEncoding, contentType: contentType, key: key))
        }
        guard let id = started.uploadId else { throw URLError(.badServerResponse) }
        do {
            var parts: [S3ClientTypes.CompletedPart] = [], data = first, number = 1
            while !data.isEmpty {
                let part = try await perform("UploadPart", bucket, key, options: ["--key", key, "--part-number", "\(number)", "--upload-id", id]) {
                    [data, number] in
                    try await client.uploadPart(input: UploadPartInput(
                        body: .data(data), bucket: bucket, key: key, partNumber: number, uploadId: id))
                }
                parts.append(.init(eTag: part.eTag, partNumber: number))
                data = try handle.read(upToCount: Self.partSize) ?? Data()
                number += 1
            }
            _ = try await perform("CompleteMultipartUpload", bucket, key, options: ["--key", key, "--upload-id", id]) { [parts] in
                try await client.completeMultipartUpload(input: CompleteMultipartUploadInput(
                    bucket: bucket, key: key, multipartUpload: .init(parts: parts), uploadId: id))
            }
        } catch {
            // Unfinished parts take up space without showing in any listing.
            _ = try? await perform("AbortMultipartUpload", bucket, key, options: ["--key", key, "--upload-id", id]) {
                try await client.abortMultipartUpload(input: AbortMultipartUploadInput(bucket: bucket, key: key, uploadId: id))
            }
            throw error
        }
    }

    public func delete(bucket: String, key: String) async throws {
        _ = try await perform("DeleteObject", bucket, key, options: ["--key", key]) {
            try await client.deleteObject(input: DeleteObjectInput(bucket: bucket, key: key))
        }
    }
}
