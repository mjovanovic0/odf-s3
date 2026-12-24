import Foundation
import Testing
@testable import S3Core

@Suite struct S3ProblemTests {
    @Test(arguments: [
        (403, "InvalidAccessKeyId", "ListBuckets", S3Problem.Kind.keysRejected), (403, "SignatureDoesNotMatch", "GetObject", .keysRejected),
        (403, "AccessDenied", "ListObjectsV2", .denied), (403, nil, "HeadObject", .denied), (404, nil, "HeadObject", .notFound),
        (404, "NoSuchBucket", "ListObjectsV2", .noSuchBucket), (404, "NoSuchKey", "GetObject", .notFound),
        (403, "RequestTimeTooSkewed", "ListBuckets", .clockDiffers), (412, "PreconditionFailed", "GetObject", .changed),
        (301, "PermanentRedirect", "ListObjectsV2", .wrongRegion(nil)), (503, "SlowDown", "ListObjectsV2", .busy), (500, "InternalError", "GetObject", .other),
    ] as [(Int, String?, String, S3Problem.Kind)]) func kinds(status: Int, code: String?, operation: String, kind: S3Problem.Kind) {
        #expect(S3Problem.kind(status: status, code: code, operation: operation) == kind)
    }

    @Test func summaries() {
        let denied = S3Problem(kind: .denied, operation: "ListObjectsV2", host: "h", port: 443, status: 403, code: "AccessDenied")
        #expect(denied.summary == "403 AccessDenied on ListObjectsV2")
        let silent = S3Problem(kind: .unreachable(.timedOut), operation: "ListObjectsV2", host: "minio.lab.example.com", port: 9000)
        #expect(silent.summary == "Timed out: minio.lab.example.com, port 9000")
    }

    @Test func commandLine() {
        let call = S3Call(operation: "ListObjectsV2", bucket: "b", target: "it's/", options: ["--prefix", "it's/"])
        let entry = RequestLogEntry(date: .now, duration: .zero, connection: "c", endpoint: URL(string: "https://h:9000")!, region: "r", call: call)
        #expect(entry.awsCLI == #"aws s3api list-objects-v2 --bucket b --prefix 'it'\''s/' --endpoint-url https://h:9000 --region r"#)
    }

    @Test func endpoints() {
        #expect(S3Connection.endpoint(from: " minio.lab:9000/ ")?.absoluteString == "https://minio.lab:9000")
        #expect(S3Connection.endpoint(from: "http://10.0.0.1")?.absoluteString == "http://10.0.0.1")
        for bad in ["", "ftp://x", "https://", "https://u:p@x", "https://x/bucket"] { #expect(S3Connection.endpoint(from: bad) == nil) }
    }

    @Test func unchunking() throws {
        #expect(try RawTransport.unchunked(Data("3\r\nabc\r\n2;x=1\r\nde\r\n0\r\n\r\n".utf8)) == Data("abcde".utf8))
        #expect(try RawTransport.unchunked(Data("3\r\nab".utf8)) == nil)
    }

    @Test func savedConnectionsFromEarlierVersionsOpen() throws {
        let old = #"{"id":"1","name":"n","endpoint":"https:\/\/h","region":"r","accessKey":"a","secretKey":"s","usesPathStyle":true,"acceptedCertificates":{}}"#
        #expect(try JSONDecoder().decode(S3Connection.self, from: Data(old.utf8)).openedBuckets == nil)
    }
}
