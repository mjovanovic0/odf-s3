import AWSS3
import AWSSDKIdentity
import ClientRuntime
import Foundation
import Smithy
import SmithyIdentity

public struct S3Object: Sendable, Equatable {
    public var key: String
    public var size: Int64
    public var modified: Date?
    public var etag: String?
    /// Known only after `head`.
    public var contentEncoding: String?
}

public struct S3Page: Sendable {
    public var folders: [String]
    public var objects: [S3Object]
    public var next: String?
}

/// S3 calls for one connection.
public final class S3Service: Sendable {
    /// Multipart parts and download ranges. S3 needs at least 5 MB for every part but the last.
    public static let partSize = 8 * 1024 * 1024

    private let client: S3Client

    public init(_ connection: S3Connection, accepted: AcceptedCertificates? = nil) throws {
        let transport = HTTPTransport(accepted: accepted ?? AcceptedCertificates(always: connection.acceptedCertificates))
        let identity = AWSCredentialIdentity(accessKey: connection.accessKey, secret: connection.secretKey)
        client = S3Client(config: try S3Client.S3ClientConfig(
            awsCredentialIdentityResolver: StaticAWSCredentialIdentityResolver(identity),
            maxAttempts: 3,
            // Some servers reject the checksums the SDK adds by default.
            requestChecksumCalculation: connection.isAWS ? .whenSupported : .whenRequired,
            responseChecksumValidation: connection.isAWS ? .whenSupported : .whenRequired,
            ignoreConfiguredEndpointURLs: true,
            region: connection.region,
            forcePathStyle: connection.usesPathStyle,
            endpoint: connection.isAWS ? nil : connection.endpoint.absoluteString,
            httpClientEngine: SDKHTTPClient(transport: transport)
        ))
    }

    /// One page of a folder. Folders come from the "/" in keys.
    public func list(bucket: String, prefix: String = "", after token: String? = nil, limit: Int = 1000) async throws -> S3Page {
        let output = try await Self.translated { try await self.client.listObjectsV2(input: ListObjectsV2Input(
            bucket: bucket, continuationToken: token, delimiter: "/", maxKeys: limit, prefix: prefix)) }
        return S3Page(
            folders: (output.commonPrefixes ?? []).compactMap(\.prefix),
            objects: (output.contents ?? []).compactMap { object in
                object.key.map { S3Object(key: $0, size: Int64(object.size ?? 0), modified: object.lastModified, etag: object.eTag) }
            },
            next: output.isTruncated == true ? output.nextContinuationToken : nil)
    }

    public func head(bucket: String, key: String) async throws -> S3Object {
        let output = try await Self.translated { try await self.client.headObject(input: HeadObjectInput(bucket: bucket, key: key)) }
        return S3Object(key: key, size: Int64(output.contentLength ?? 0), modified: output.lastModified, etag: output.eTag,
                        contentEncoding: output.contentEncoding)
    }

    /// Downloads in ranges, so memory use doesn't grow with the object. `If-Match` stops the download
    /// if the object changes halfway.
    @discardableResult
    public func download(bucket: String, key: String, to file: URL,
                         progress: @Sendable (Int64) -> Void = { _ in }) async throws -> S3Object {
        let object = try await head(bucket: bucket, key: key)
        // URLSession unpacks these bodies and has no way to turn that off, which breaks ranges and sizes.
        // Stop here rather than write the wrong bytes.
        if let encoding = object.contentEncoding?.lowercased(), !["", "identity", "aws-chunked"].contains(encoding) {
            throw S3Failure.unsupportedEncoding(encoding)
        }
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var offset: Int64 = 0
        while offset < object.size {
            let end = min(offset + Int64(Self.partSize), object.size) - 1
            let output = try await client.getObject(input: GetObjectInput(
                bucket: bucket, ifMatch: object.etag, key: key, range: "bytes=\(offset)-\(end)"))
            let data = try await output.body?.readData() ?? Data()
            guard data.count == Int(end - offset + 1) else { throw S3Failure.wrongLength(expected: Int(end - offset + 1), received: data.count) }
            try handle.write(contentsOf: data)
            offset = end + 1
            progress(offset)
        }
        return object
    }

    /// Uploads a file, in parts when it is larger than one part.
    public func upload(_ file: URL, bucket: String, key: String, contentType: String? = nil,
                       contentEncoding: String? = nil) async throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let first = try handle.read(upToCount: Self.partSize) ?? Data()
        guard first.count == Self.partSize else {
            _ = try await client.putObject(input: PutObjectInput(
                body: .data(first), bucket: bucket, contentEncoding: contentEncoding, contentType: contentType, key: key))
            return
        }

        let started = try await client.createMultipartUpload(input: CreateMultipartUploadInput(
            bucket: bucket, contentEncoding: contentEncoding, contentType: contentType, key: key))
        guard let id = started.uploadId else { throw S3Failure.noUploadID }
        do {
            var parts: [S3ClientTypes.CompletedPart] = [], data = first, number = 1
            while !data.isEmpty {
                let part = try await client.uploadPart(input: UploadPartInput(
                    body: .data(data), bucket: bucket, key: key, partNumber: number, uploadId: id))
                parts.append(.init(eTag: part.eTag, partNumber: number))
                data = try handle.read(upToCount: Self.partSize) ?? Data()
                number += 1
            }
            _ = try await client.completeMultipartUpload(input: CompleteMultipartUploadInput(
                bucket: bucket, key: key, multipartUpload: .init(parts: parts), uploadId: id))
        } catch {
            // Unfinished parts take up space without showing in any listing.
            _ = try? await client.abortMultipartUpload(input: AbortMultipartUploadInput(bucket: bucket, key: key, uploadId: id))
            throw error
        }
    }

    public func delete(bucket: String, key: String) async throws {
        _ = try await client.deleteObject(input: DeleteObjectInput(bucket: bucket, key: key))
    }

    /// Names the two failures callers act on. Everything else passes through.
    private static func translated<T>(_ call: () async throws -> T) async throws -> T {
        do { return try await call() } catch {
            switch (error as? HTTPError)?.httpResponse.statusCode.rawValue {
            case 404: throw S3Failure.notFound
            case 401, 403: throw S3Failure.denied
            default: throw error
            }
        }
    }

    /// "Enabled", "Suspended", or nil when the bucket was never versioned.
    public func versioning(bucket: String) async throws -> String? {
        try await client.getBucketVersioning(input: GetBucketVersioningInput(bucket: bucket)).status?.rawValue
    }
}

public enum S3Failure: Error, Equatable {
    case wrongLength(expected: Int, received: Int)
    case noUploadID
    case unsupportedEncoding(String)
    case notFound
    case denied
}
