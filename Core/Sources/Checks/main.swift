// Checks against real servers. Prints results only: never a key, token or secret value.
import CryptoKit
import Foundation
import KubeCore
import S3Core

nonisolated(unsafe) var failures = 0

@MainActor func check(_ name: String, _ body: () async throws -> String?) async {
    do {
        let note = try await body()
        print("PASS  \(name)\(note.map { " (\($0))" } ?? "")")
    } catch {
        failures += 1
        print("FAIL  \(name): \(error)")
    }
}

struct Unexpected: Error, CustomStringConvertible { var description: String }
func expect(_ condition: Bool, _ message: String) throws { if !condition { throw Unexpected(description: message) } }

struct WhoAmI: Decodable { var user: String }

func kubeconfig(server: String, authority: Data?, user: String) throws -> Kubeconfig {
    let ca = authority.map { "certificate-authority-data: \($0.base64EncodedString())" } ?? ""
    return try Kubeconfig(yaml: """
    clusters:
    - name: c
      cluster:
        server: \(server)
        \(ca)
    contexts: [{name: x, context: {cluster: c, user: u}}]
    users: [{name: u, user: {\(user)}}]
    """, path: "/tmp/none")
}

@MainActor func local(_ directory: URL, _ port: Int) async throws {
    func file(_ name: String) throws -> Data { try Data(contentsOf: directory.appending(path: name)) }
    func count(_ name: String) -> Int { (try? String(decoding: file(name), as: UTF8.self)).flatMap(Int.init) ?? 0 }
    let base = "https://localhost:\(port)"

    let accepted = AcceptedCertificates()
    let transport = HTTPTransport(accepted: accepted)
    var fingerprint = ""
    await check("Untrusted certificate is refused before any request is sent") {
        do {
            _ = try await transport.send(URLRequest(url: URL(string: base + "/version")!))
            throw Unexpected(description: "it connected")
        } catch let problem as CertificateProblem {
            try expect(problem.issues == [.untrusted], "issues \(problem.issues)")
            try expect(problem.certificate.isSelfSigned, "not seen as self-signed")
            try expect(count("self.count") == 0, "the server got a request")
            fingerprint = problem.certificate.sha256
            return "issuer \(problem.certificate.issuer)"
        }
    }
    await check("Works once its fingerprint is accepted") {
        accepted.acceptUntilQuit(fingerprint, host: "localhost", port: port)
        let (_, response) = try await transport.send(URLRequest(url: URL(string: base + "/version")!))
        try expect(response.statusCode == 401 && count("self.count") == 1, "status \(response.statusCode)")
        return nil
    }
    await check("A different accepted fingerprint is reported as changed") {
        let other = HTTPTransport(accepted: AcceptedCertificates(always: ["localhost:\(port)": "AA"]))
        do {
            _ = try await other.send(URLRequest(url: URL(string: base + "/version")!))
            throw Unexpected(description: "it connected")
        } catch let problem as CertificateProblem {
            try expect(problem.issues.first == .changed(accepted: "AA"), "issues \(problem.issues)")
            return nil
        }
    }
    await check("Redirects are not followed") {
        let (_, response) = try await transport.send(URLRequest(url: URL(string: base + "/redirect")!))
        try expect(response.statusCode == 307, "status \(response.statusCode)")
        return nil
    }

    let ca = try file("ca.crt")
    for (name, label) in [("rsa8", "RSA, PKCS#8"), ("rsa1", "RSA, PKCS#1"), ("ec1", "EC, SEC 1"), ("ec8", "EC, PKCS#8")] {
        await check("Client certificate, \(label)") {
            let user = "client-certificate-data: \(try file(name + ".crt").base64EncodedString()), client-key-data: \(try file(name + ".key").base64EncodedString())"
            let config = try kubeconfig(server: "https://localhost:\(port + 1)", authority: ca, user: user)
            let who: WhoAmI = try await KubeClient(config, context: "x", allowCommand: { _ in false }).get("version")
            try expect(who.user == name, "server saw \(who.user)")
            return nil
        }
    }
    let tokenServer = "https://localhost:\(port + 2)"
    await check("Token") {
        let config = try kubeconfig(server: tokenServer, authority: ca, user: "token: local-test-token")
        let who: WhoAmI = try await KubeClient(config, context: "x", allowCommand: { _ in false }).get("version")
        try expect(who.user == "token", "server saw \(who.user)")
        return nil
    }
    await check("Rejected token gives a 401") {
        let config = try kubeconfig(server: tokenServer, authority: ca, user: "token: wrong")
        do {
            let _: WhoAmI = try await KubeClient(config, context: "x", allowCommand: { _ in false }).get("version")
            throw Unexpected(description: "it was accepted")
        } catch let error as KubeClient.StatusError {
            try expect(error.code == 401, "status \(error.code)")
            return nil
        }
    }
    await check("Kubeconfig without the authority is refused") {
        let config = try kubeconfig(server: tokenServer, authority: nil, user: "token: local-test-token")
        let before = count("token.count")
        do {
            let _: WhoAmI = try await KubeClient(config, context: "x", allowCommand: { _ in false }).get("version")
            throw Unexpected(description: "it connected")
        } catch let problem as CertificateProblem {
            try expect(problem.issues == [.untrusted] && count("token.count") == before, "issues \(problem.issues)")
            return "token not sent"
        }
    }
}

struct Version: Decodable { var gitVersion: String }
struct Items: Decodable { struct Item: Decodable {}; var items: [Item] }

func load(_ path: String, _ context: String) async throws -> KubeClient {
    try await KubeClient(Kubeconfig(contentsOf: URL(filePath: path)), context: context, allowCommand: { _ in true })
}

@MainActor func cluster(_ path: String, _ context: String, _ oc: String, _ script: String) async throws {
    let claims = "apis/objectbucket.io/v1alpha1/objectbucketclaims"
    await check("Cluster API with a client certificate") {
        let client = try await load(path, context)
        let version: Version = try await client.get("version")
        let found: Items = try await client.get(claims)
        return "Kubernetes \(version.gitVersion), \(found.items.count) claims"
    }
    let original = try Kubeconfig(contentsOf: URL(filePath: path))
    let source = try original.cluster(for: original.context(named: context))
    let exec = "exec: {apiVersion: client.authentication.k8s.io/v1, command: python3, args: [\"-I\", \"\(script)\", \"\(oc)\", \"\(path)\", \"\(context)\"]}"
    let config = try kubeconfig(server: source.server.absoluteString, authority: source.authority, user: exec)
    await check("Credential command doesn't run without permission") {
        do {
            _ = try await KubeClient(config, context: "x", allowCommand: { _ in false })
        } catch { return nil }
        throw Unexpected(description: "it ran")
    }
    await check("Cluster API with a credential command") {
        let found: Items = try await KubeClient(config, context: "x", allowCommand: { _ in true }).get(claims)
        return "\(found.items.count) claims"
    }
}

/// The only bucket the user has allowed for uploads and deletes.
let testBucket = "odf-s3-test"

@MainActor func s3(_ path: String, _ context: String) async throws {
    let claim = try await BucketClaim(named: testBucket, namespace: "openshift-storage", on: load(path, context))
    guard claim.bucket == testBucket else { throw Unexpected(description: "the claim names another bucket") }
    let connection = S3Connection(name: testBucket, endpoint: claim.endpoint, accessKey: claim.accessKey,
                                  secretKey: claim.secretKey, bucket: claim.bucket)
    let service = try S3Service(connection)
    let prefix = "s3dev-check/\(UUID().uuidString.lowercased())/"
    let folder = FileManager.default.temporaryDirectory.appending(path: "odf-s3-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    var created: [String] = []

    await check("List the bucket") {
        let page = try await service.list(bucket: testBucket)
        return "\(page.folders.count) folders and \(page.objects.count) objects at the top level"
    }
    await check("Versioning") { try await service.versioning(bucket: testBucket) ?? "off" }

    var random = SystemRandomNumberGenerator()
    func bytes(_ count: Int) -> Data {
        var data = Data(capacity: count + 8)
        while data.count < count { withUnsafeBytes(of: random.next()) { data.append(contentsOf: $0) } }
        return data.prefix(count)
    }
    let gzip = Data(base64Encoded: "H4sIAAAAAAAAA8tIzcnJVyjPL8pJAQCFEUoNCwAAAA==")!
    let samples: [(String, String, Data, String?)] = [
        ("Small file", "small.txt", Data("hello from ODF S3\n".utf8), nil),
        ("Empty file", "empty", Data(), nil),
        ("Spaces and non-ASCII key", "Žuta mapa/čšž + 100% & a=b?.txt", bytes(1000), nil),
        ("Multipart file, 20 MB", "large.bin", bytes(20 * 1024 * 1024 + 123), nil),
        ("Gzip-encoded object", "packed.txt", gzip, "gzip"),
    ]
    for (label, name, data, encoding) in samples {
        await check("\(label): upload, list, download, compare") {
            let source = folder.appending(path: "source"), target = folder.appending(path: "target"), key = prefix + name
            try data.write(to: source)
            created.append(key)
            try await service.upload(source, bucket: testBucket, key: key, contentEncoding: encoding)
            let parent = String(key[...key.lastIndex(of: "/")!])
            let listed = try await service.list(bucket: testBucket, prefix: parent).objects.first { $0.key == key }
            try expect(listed?.size == Int64(data.count), "listed size \(listed?.size ?? -1), expected \(data.count)")
            try await service.download(bucket: testBucket, key: key, to: target)
            let copy = try Data(contentsOf: target)
            try expect(SHA256.hash(data: copy) == SHA256.hash(data: data), "content differs: \(copy.count) of \(data.count) bytes")
            return "\(data.count) bytes"
        }
    }
    await check("Listing pages") {
        let first = try await service.list(bucket: testBucket, prefix: prefix, limit: 2)
        try expect(first.next != nil, "no continuation token")
        let second = try await service.list(bucket: testBucket, prefix: prefix, after: first.next)
        let total = first.folders.count + first.objects.count + second.folders.count + second.objects.count
        try expect(total == created.count, "\(total) entries")
        return "\(total) entries in 2 pages"
    }
    await check("Delete what was created") {
        for key in created {
            precondition(key.hasPrefix(prefix))
            try await service.delete(bucket: testBucket, key: key)
        }
        let left = try await service.list(bucket: testBucket, prefix: prefix)
        try expect(left.folders.isEmpty && left.objects.isEmpty, "\(left.objects.count) objects left under \(prefix)")
        return "\(created.count) objects"
    }
}

/// Collects the request log.
final class Entries: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [RequestLogEntry] = []
    func add(_ entry: RequestLogEntry) { lock.withLock { list.append(entry) } }
    var all: [RequestLogEntry] { lock.withLock { list } }
}

@MainActor func browse(_ port: Int) async throws {
    let entries = Entries(), log: RequestLog = { entries.add($0) }
    func service(_ key: String = "demo", _ address: String? = nil, accepted: AcceptedCertificates? = nil) throws -> S3Service {
        try S3Service(S3Connection(name: "check", endpoint: URL(string: address ?? "http://localhost:\(port)")!, accessKey: key,
                                   secretKey: "not-a-real-secret"), accepted: accepted, log: log)
    }
    func problem(_ kind: S3Problem.Kind, _ body: () async throws -> Void) async throws -> String {
        do { try await body() } catch let problem as S3Problem {
            try expect(problem.kind == kind, "\(problem.kind)")
            return problem.summary
        }
        throw Unexpected(description: "it worked")
    }
    let demo = try service(), bucket = "build-artifacts"
    let file = FileManager.default.temporaryDirectory.appending(path: "odf-s3-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: file) }

    await check("Buckets") {
        let names = try await demo.buckets().map(\.name)
        try expect(names.contains(bucket), "\(names)")
        return "\(names.count)"
    }
    await check("25,000 objects in pages, none lost or doubled") {
        var keys: Set<String> = [], count = 0, token: String?, pages = 0
        repeat {
            let page = try await demo.list(bucket: "many-objects", prefix: "events/", after: token)
            keys.formUnion(page.objects.map(\.key))
            count += page.objects.count
            token = page.next
            pages += 1
        } while token != nil
        try expect(keys.count == 25_000 && count == 25_000, "\(keys.count) keys, \(count) rows")
        return "\(pages) pages"
    }
    await check("Gzip-encoded objects download as stored") {
        for key in ["previews/packed.json", "previews/packed-large.log"] {
            let object = try await demo.download(bucket: bucket, key: key, to: file)
            let copy = try Data(contentsOf: file)
            let md5 = "\"" + Insecure.MD5.hash(data: copy).map { String(format: "%02x", $0) }.joined() + "\""
            try expect(object.isEncoded && Int64(copy.count) == object.size && md5 == object.etag, "\(key): \(copy.count) of \(object.size) bytes")
        }
        return "sizes and MD5 match"
    }
    await check("Part of an object") {
        let object = try await demo.head(bucket: bucket, key: "previews/server.log")
        let part = try await demo.read(bucket: bucket, object, from: 10, count: 5)
        try expect(object.contentType == "text/plain" && object.metadata["team"] == "platform", "metadata")
        try expect(part == Data("T16:0".utf8), String(decoding: part, as: UTF8.self))
        return nil
    }
    await check("An object that changed is not mixed with its old version") {
        var object = try await demo.head(bucket: bucket, key: "previews/server.log")
        object.etag = "\"old\""
        let stale = object
        return try await problem(.changed) { _ = try await demo.read(bucket: bucket, stale, count: 5) }
    }
    await check("Rejected keys") { try await problem(.keysRejected) { _ = try await service("wrong").buckets() } }
    await check("Clock") { try await problem(.clockDiffers) { _ = try await service("clock").buckets() } }
    await check("Listing buckets denied") { try await problem(.denied) { _ = try await service("nolist").buckets() } }
    await check("Listing objects denied") { try await problem(.denied) { _ = try await demo.list(bucket: "reports") } }
    await check("Unknown bucket") { try await problem(.noSuchBucket) { _ = try await demo.list(bucket: "nope") } }
    await check("Unknown key") { try await problem(.notFound) { _ = try await demo.head(bucket: bucket, key: "nope") } }
    await check("Refused, answered at once") {
        let start = ContinuousClock.now
        let text = try await problem(.unreachable(.refused)) { _ = try await service("demo", "http://localhost:1").buckets() }
        try expect(start.duration(to: .now) < .seconds(3), "took \(start.duration(to: .now))")
        return text
    }
    await check("Unknown host") { try await problem(.unreachable(.unknownHost)) { _ = try await service("demo", "https://nothing.invalid").buckets() } }
    await check("A busy server is tried again") {
        let page = try await demo.list(bucket: "busy")
        let statuses = entries.all.filter { $0.call.bucket == "busy" }.map(\.status)
        try expect(page.objects.count == 1 && statuses == [503, 200], "\(statuses)")
        return "both requests are in the log"
    }
    await check("Cancelling") {
        let task = Task { try await demo.list(bucket: "slow") }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        let start = ContinuousClock.now
        do { _ = try await task.value } catch is CancellationError {
            try expect(start.duration(to: .now) < .seconds(1), "took \(start.duration(to: .now))")
            return nil
        }
        throw Unexpected(description: "it went on")
    }
    let secure = "https://localhost:\(port + 1)"
    await check("Both ways of reading obey the certificate rules") {
        let accepted = AcceptedCertificates(), service = try service("demo", secure, accepted: accepted)
        var packed = S3Object(key: "previews/packed.json", size: 100)
        packed.contentEncoding = "gzip"
        var fingerprints: Set<String> = []
        for encoded in [false, true] {
            do {
                if encoded { _ = try await service.read(bucket: bucket, packed, count: 10) } else { _ = try await service.buckets() }
                throw Unexpected(description: "it connected")
            } catch let problem as CertificateProblem {
                try expect(problem.choices == [.connectOnce, .alwaysTrust], "\(problem.issues)")
                fingerprints.insert(problem.certificate.sha256)
            }
        }
        try expect(fingerprints.count == 1 && accepted.state(host: "localhost", port: port + 1) == nil, "fingerprints")
        accepted.acceptUntilQuit(fingerprints.first!, host: "localhost", port: port + 1)
        _ = try await service.buckets()
        try await service.download(bucket: bucket, key: "previews/packed-large.log", to: file)
        try expect(accepted.state(host: "localhost", port: port + 1) == .accepted(fingerprints.first!), "state")
        return nil
    }
    for (label, address, issues) in [("Expired certificate", "https://localhost:\(port + 2)", [.untrusted, .expired]),
                                     ("Certificate for another host", "https://127.0.0.1:\(port + 1)", [.untrusted, .wrongHost])] as [(String, String, [CertificateIssue])] {
        await check(label) {
            do { _ = try await service("demo", address).buckets() } catch let problem as CertificateProblem {
                try expect(problem.issues == issues && problem.choices == [.connectAnyway], "\(problem.issues)")
                return "can be accepted until the app quits, never saved"
            }
            throw Unexpected(description: "it connected")
        }
    }
    await check("The request log holds no keys or signatures") {
        let text = entries.all.map { "\($0) \($0.awsCLI)" }.joined()
        try expect(!text.contains("not-a-real-secret") && !text.contains("Signature") && !text.contains("Credential"), "found one")
        try expect(entries.all.allSatisfy { $0.status != nil || $0.failure != nil }, "an entry has no result")
        return "\(entries.all.count) entries"
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch (arguments.first, arguments.count) {
case ("local", 3): try await local(URL(filePath: arguments[1]), Int(arguments[2])!)
case ("cluster", 5): try await cluster(arguments[1], arguments[2], arguments[3], arguments[4])
case ("browse", 2): try await browse(Int(arguments[1])!)
case ("s3", 3): try await s3(arguments[1], arguments[2])
default:
    print("usage: Checks local DIR PORT | cluster KUBECONFIG CONTEXT OC SCRIPT | s3 KUBECONFIG CONTEXT | browse PORT")
    exit(2)
}
print(failures == 0 ? "All passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
