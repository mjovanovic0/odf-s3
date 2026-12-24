// Milestone 0 checks. Prints results only: never a key, token or secret value.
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
    await check("Gzip-encoded object: download is refused, not corrupted") {
        let source = folder.appending(path: "source"), key = prefix + "packed.txt"
        try gzip.write(to: source)
        created.append(key)
        try await service.upload(source, bucket: testBucket, key: key, contentEncoding: "gzip")
        do {
            try await service.download(bucket: testBucket, key: key, to: folder.appending(path: "target"))
        } catch S3Failure.unsupportedEncoding { return "known limit of URLSession" }
        throw Unexpected(description: "it downloaded")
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

/// Runs a command with a time limit, because opening a file in Finder's folder waits for the extension.
func shell(_ command: String, _ arguments: [String], limit: Double = 25) throws -> (status: Int32, output: Data) {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(filePath: command)
    process.arguments = arguments
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    DispatchQueue.global().asyncAfter(deadline: .now() + limit) { [pid = process.processIdentifier] in kill(pid, SIGTERM) }
    let output = try pipe.fileHandleForReading.readToEnd() ?? Data()
    process.waitUntilExit()
    return (process.terminationStatus, output)
}

/// Reads the bucket through Finder's folder while the app is closed.
@MainActor func finder(_ path: String, _ context: String, _ app: String) async throws {
    let claim = try await BucketClaim(named: testBucket, namespace: "openshift-storage", on: load(path, context))
    guard claim.bucket == testBucket else { throw Unexpected(description: "the claim names another bucket") }
    let service = try S3Service(S3Connection(name: testBucket, endpoint: claim.endpoint, accessKey: claim.accessKey,
                                             secretKey: claim.secretKey, bucket: claim.bucket))
    let prefix = "s3dev-check/\(UUID().uuidString.lowercased())/", key = prefix + "hello.txt"
    let content = Data("read through Finder \(UUID().uuidString)\n".utf8)
    let source = FileManager.default.temporaryDirectory.appending(path: "odf-s3-\(UUID().uuidString)")
    try content.write(to: source)
    defer { try? FileManager.default.removeItem(at: source) }
    try await service.upload(source, bucket: testBucket, key: key)

    // macOS keeps a folder's listing, so the file has to be there before the location is added.
    let status = FileManager.default.temporaryDirectory.appending(path: "odf-s3-status.txt")
    func start(_ arguments: String...) async throws -> String {
        try? FileManager.default.removeItem(at: status)
        _ = try shell("/usr/bin/open", ["-n", app, "--args"] + arguments)
        for _ in 0..<60 {
            if let text = try? String(contentsOf: status, encoding: .utf8) {
                _ = try shell("/usr/bin/pkill", ["-x", "ODF S3"])
                try await Task.sleep(for: .seconds(1))
                return text
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw Unexpected(description: "the app gave no result")
    }
    await check("The app removes and adds the Finder location") {
        _ = try await start("--remove")
        let result = try await start("--connect", path, context, testBucket, "openshift-storage", "lab-cloud")
        try expect(result.contains("is in Finder"), result)
        return nil
    }
    // Shells started by tools may be barred from triggering downloads. Apps such as Finder are not.
    print("      materialize policy was \(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS))")
    setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_ON)
    let location = FileManager.default.homeDirectoryForCurrentUser.path + "/Library/CloudStorage/ODFS3-lab-cloud"
    let folder = "\(location)/\(testBucket)/\(prefix)", file = folder + "hello.txt"
    await check("The app is closed") {
        _ = try shell("/usr/bin/pkill", ["-x", "S3Finder"])
        try expect(shell("/usr/bin/pgrep", ["-x", "ODF S3"]).status == 1, "it is running")
        return "and its extension was stopped"
    }
    await check("The bucket shows in the Finder folder") {
        let listing = try shell("/bin/ls", [location])
        try expect(String(decoding: listing.output, as: UTF8.self).contains(testBucket), "ls: \(String(decoding: listing.output, as: UTF8.self))")
        return nil
    }
    await check("A folder inside it lists its file") {
        let listing = try shell("/bin/ls", [folder])
        try expect(String(decoding: listing.output, as: UTF8.self) == "hello.txt\n", "ls: \(String(decoding: listing.output, as: UTF8.self))")
        return nil
    }
    await check("Opening the file downloads the right content") {
        let copy = try shell("/bin/cat", [file])
        try expect(copy.status == 0 && copy.output == content, "cat: status \(copy.status), \(copy.output.count) bytes")
        return nil
    }
    await check("The app is still closed, the extension is running") {
        try expect(shell("/usr/bin/pgrep", ["-x", "ODF S3"]).status == 1, "the app was started")
        try expect(shell("/usr/bin/pgrep", ["-x", "S3Finder"]).status == 0, "no extension process")
        return nil
    }
    await check("Adding, changing and deleting are refused") {
        try expect(shell("/usr/bin/touch", [folder + "new.txt"]).status != 0, "a file was added")
        try expect(shell("/bin/sh", ["-c", "echo x >> \"$0\"", file]).status != 0, "the file was changed")
        try expect(shell("/bin/test", ["-e", file]).status == 0, "the file is missing")
        try expect(shell("/bin/rm", ["-f", file]).status != 0, "the file was deleted")
        let left = try await service.list(bucket: testBucket, prefix: prefix).objects
        try expect(left.map(\.key) == [key] && left[0].size == Int64(content.count), "the bucket changed")
        return "and the bucket is unchanged"
    }
    try await service.delete(bucket: testBucket, key: key)
    print("Removed the test file.")
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch (arguments.first, arguments.count) {
case ("local", 3): try await local(URL(filePath: arguments[1]), Int(arguments[2])!)
case ("cluster", 5): try await cluster(arguments[1], arguments[2], arguments[3], arguments[4])
case ("finder", 4): try await finder(arguments[1], arguments[2], arguments[3])
case ("s3", 3): try await s3(arguments[1], arguments[2])
default:
    print("usage: Checks local DIR PORT | cluster KUBECONFIG CONTEXT OC SCRIPT | s3 KUBECONFIG CONTEXT | finder KUBECONFIG CONTEXT APP")
    exit(2)
}
print(failures == 0 ? "All passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
