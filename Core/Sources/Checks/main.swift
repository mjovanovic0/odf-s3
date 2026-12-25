// Checks against real servers. Prints results only: never a key, token or secret value.
import CryptoKit
import FinderCore
import InsightCore
import Foundation
import Synchronization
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

/// The only bucket for uploads and deletes. There is no default, because a wrong guess can change real data.
enum TestBucket {
    static let name: String = {
        if let name = ProcessInfo.processInfo.environment["ODF_S3_TEST_BUCKET"], !name.isEmpty { return name }
        print("Set ODF_S3_TEST_BUCKET to the name of a bucket made for tests.")
        exit(2)
    }()
}

@MainActor func s3(_ path: String, _ context: String) async throws {
    let connection = try await testClaim(load(path, context))
    let service = try S3Service(connection)
    let prefix = "s3dev-check/\(UUID().uuidString.lowercased())/"
    let folder = FileManager.default.temporaryDirectory.appending(path: "odf-s3-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    var created: [String] = []

    await check("List the bucket") {
        let page = try await service.list(bucket: TestBucket.name)
        return "\(page.folders.count) folders and \(page.objects.count) objects at the top level"
    }
    await check("Versioning") { try await service.versioning(bucket: TestBucket.name) ?? "off" }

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
            try await service.upload(source, bucket: TestBucket.name, key: key, contentEncoding: encoding)
            let parent = String(key[...key.lastIndex(of: "/")!])
            let listed = try await service.list(bucket: TestBucket.name, prefix: parent).objects.first { $0.key == key }
            try expect(listed?.size == Int64(data.count), "listed size \(listed?.size ?? -1), expected \(data.count)")
            try await service.download(bucket: TestBucket.name, key: key, to: target)
            let copy = try Data(contentsOf: target)
            try expect(SHA256.hash(data: copy) == SHA256.hash(data: data), "content differs: \(copy.count) of \(data.count) bytes")
            return "\(data.count) bytes"
        }
    }
    await check("Listing pages") {
        let first = try await service.list(bucket: TestBucket.name, prefix: prefix, limit: 2)
        try expect(first.next != nil, "no continuation token")
        let second = try await service.list(bucket: TestBucket.name, prefix: prefix, after: first.next)
        let total = first.folders.count + first.objects.count + second.folders.count + second.objects.count
        try expect(total == created.count, "\(total) entries")
        return "\(total) entries in 2 pages"
    }
    await changes(service, bucket: TestBucket.name, prefix: prefix + "changes/", folder: folder)
    await finder(connection, bucket: TestBucket.name, prefix: prefix + "finder/", folder: folder)
    await check("Delete what was created") {
        for key in created {
            precondition(key.hasPrefix(prefix))
            try await service.delete(bucket: TestBucket.name, key: key)
        }
        let left = try await service.list(bucket: TestBucket.name, prefix: prefix)
        try expect(left.folders.isEmpty && left.objects.isEmpty, "\(left.objects.count) objects left under \(prefix)")
        return "\(created.count) objects"
    }
}

/// Changes objects under `prefix` only, which must be new, and removes them again.
@MainActor func changes(_ service: S3Service, bucket: String, prefix: String, folder: URL) async {
    precondition(prefix.hasSuffix("/") && prefix.count > 1)
    func keys() async throws -> [String] {
        let found = FoundKeys()
        try await service.listAll(bucket: bucket, prefix: prefix) { page in found.add(page.map(\.key)) }
        return found.all
    }
    let set = folder.appending(path: "set")
    await check("Upload a folder of 12 files, with a content type") {
        for index in 0..<12 {
            let file = set.appending(path: index < 6 ? "file \(index).json" : "sub/š & <\(index)>.txt")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{\"n\": \(index)}".utf8).write(to: file)
        }
        let plan = UploadPlan.items(for: [set], into: prefix)
        for item in plan.items { try await service.upload(item.file, bucket: bucket, key: item.key, contentType: "application/json") }
        let stored = try await keys()
        try expect(Set(stored) == Set(plan.items.map(\.key)) && stored.count == 12, "\(stored.count) stored")
        let object = try await service.existing(bucket: bucket, key: prefix + "set/file 0.json")
        try expect(object?.contentType == "application/json", object?.contentType ?? "no type")
        try expect(try await service.existing(bucket: bucket, key: prefix + "set/nothing") == nil, "a missing key exists")
        return nil
    }
    await check("A key that ends in / is another object") {
        try await service.putEmpty(bucket: bucket, key: prefix + "slash/")
        let file = folder.appending(path: "slash")
        try Data("file".utf8).write(to: file)
        try await service.upload(file, bucket: bucket, key: prefix + "slash")
        let sizes = [try await service.head(bucket: bucket, key: prefix + "slash/").size, try await service.head(bucket: bucket, key: prefix + "slash").size]
        try expect(sizes == [0, 4], "\(sizes)")
        try await service.delete(bucket: bucket, key: prefix + "slash/")
        try expect(try await service.existing(bucket: bucket, key: prefix + "slash/") == nil, "it is still there")
        try expect(try await service.existing(bucket: bucket, key: prefix + "slash") != nil, "the wrong object was deleted")
        try await service.delete(bucket: bucket, key: prefix + "slash")
        return nil
    }
    await check("Tags: write, read, remove") {
        let key = prefix + "set/file 0.json", tags = ["team": "platform", "note": "a & b <c> = š"]
        try await service.setTags(tags, bucket: bucket, key: key)
        let read = try await service.tags(bucket: bucket, key: key)
        try expect(read == tags, "\(read)")
        try await service.setTags([:], bucket: bucket, key: key)
        try expect(try await service.tags(bucket: bucket, key: key).isEmpty, "tags are left")
        return nil
    }
    await check("A cancelled upload leaves nothing behind") {
        let file = folder.appending(path: "large"), before = try await service.unfinishedUploads(bucket: bucket, prefix: prefix)
        try Data(count: 40 << 20).write(to: file)
        let task = Task {
            try await service.upload(file, bucket: bucket, key: prefix + "cancelled") { sent in
                if sent >= 8 << 20 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do { try await task.value } catch is CancellationError {}
        let after = try await service.unfinishedUploads(bucket: bucket, prefix: prefix)
        try expect(after == before, "\(after) unfinished uploads, before \(before)")
        try expect(try await service.existing(bucket: bucket, key: prefix + "cancelled") == nil, "the object exists")
        return nil
    }
    await check("Delete in one request") {
        let found = try await keys()
        precondition(found.allSatisfy { $0.hasPrefix(prefix) } && found.count <= S3Service.deleteLimit)
        let failures = try await service.delete(bucket: bucket, keys: found)
        try expect(failures.isEmpty, "\(failures.map(\.error))")
        let left = try await keys()
        try expect(left.isEmpty, "\(left.count) left")
        return "\(found.count) objects"
    }
}

/// What Finder does with a location, without Finder. Works under `prefix` only, which must be new.
@MainActor func finder(_ base: S3Connection, bucket: String, prefix: String, folder: URL) async {
    precondition(prefix.hasSuffix("/") && prefix.count > 1)
    let saved = Mutex(base)
    saved.withLock { ($0.bucket, $0.cluster) = (bucket, "check") }
    func file(_ name: String, _ text: String) throws -> URL {
        let url = folder.appending(path: name)
        try Data(text.utf8).write(to: url)
        return url
    }
    do {
        let service = try S3Service(base), top = String(prefix.dropLast())
        let sync = FinderSync(store: try FinderStore(folder.appending(path: "finder-\(UUID().uuidString).sqlite"))) { [saved.withLock { $0 }] }
        func text(_ key: String) async throws -> String? {
            guard try await service.existing(bucket: bucket, key: prefix + key) != nil else { return nil }
            let copy = folder.appending(path: "copy")
            try await service.download(bucket: bucket, key: prefix + key, to: copy)
            return try String(contentsOf: copy, encoding: .utf8)
        }
        func isKept(_ body: () async throws -> Void) async throws -> Bool { do { try await body() } catch FinderProblem.kept { return true }; return false }
        func names(_ id: Int64) async throws -> [String] { try await sync.page(id).entries.map(\.shown).sorted() }

        // Walks down to the prefix, and creates its folders on the way.
        try await service.putEmpty(bucket: bucket, key: prefix)
        let cluster = try await sync.page(0).entries[0]
        var parent = try await sync.page(cluster.id).entries[0].id
        for part in top.split(separator: "/") {
            var page: String?, found: Entry?
            repeat {
                let (entries, next) = try await sync.page(parent, after: page)
                found = found ?? entries.first { $0.name == part && $0.isFolder }
                page = next
            } while page != nil
            guard let found else { throw Unexpected(description: "\(part) is not listed") }
            parent = found.id
        }
        let root = parent
        func create(_ name: String, _ content: String, in parent: Int64) async throws -> Entry {
            guard let entry = try await sync.create(name, in: parent, isFolder: false, file: try file("new", content)) else { throw Unexpected(description: "nothing was stored") }
            return entry
        }

        await check("Finder: create, and never replace an object") {
            let made = try await create("a.txt", "one", in: root)
            try expect(try await text("a.txt") == "one", "not stored")
            let again = try await create("a.txt", "one", in: root)
            try expect(again.id == made.id, "a repeated create made another item")
            do { _ = try await create("a.txt", "two", in: root) } catch FinderProblem.collision(let entry) {
                try expect(entry.id == made.id, "another item")
                try expect(try await text("a.txt") == "one", "it was replaced")
                return nil
            }
            throw Unexpected(description: "it was replaced")
        }
        await check("Finder: a new version keeps type, metadata and tags") {
            let key = prefix + "typed.json", start = try file("typed", "{}")
            try await service.upload(start, bucket: bucket, key: key, contentType: "application/x-special", metadata: ["owner": "team-a"])
            try await service.setTags(["keep": "yes"], bucket: bucket, key: key)
            try expect(try await sync.refresh(root), "the new object was not seen")
            guard let entry = try await sync.page(root).entries.first(where: { $0.name == "typed.json" }) else { throw Unexpected(description: "not listed") }
            let result = try await sync.modify(entry.id, base: entry.version, name: nil, parent: nil, contents: try file("new", "{\"n\": 1}"))
            let object = try await service.head(bucket: bucket, key: key)
            try expect(result.entry.id == entry.id && !result.fetch && result.entry.version != entry.version, "\(result)")
            try expect(object.contentType == "application/x-special" && object.metadata["owner"] == "team-a", "\(object)")
            try expect(try await service.tags(bucket: bucket, key: key) == ["keep": "yes"], "tags are lost")
            return nil
        }
        await check("Finder: rename keeps contents, number, metadata and tags") {
            guard let entry = try await sync.page(root).entries.first(where: { $0.name == "typed.json" }) else { throw Unexpected(description: "not listed") }
            let moved = try await sync.modify(entry.id, base: entry.version, name: "š & <new>+1.json", parent: nil, contents: nil).entry
            try expect(moved.id == entry.id && moved.name == "š & <new>+1.json", "\(moved)")
            let object = try await service.head(bucket: bucket, key: prefix + moved.name)
            try expect(object.metadata["owner"] == "team-a" && object.contentType == "application/x-special", "\(object)")
            try expect(try await service.tags(bucket: bucket, key: prefix + moved.name) == ["keep": "yes"], "tags are lost")
            try expect(try await text("typed.json") == nil, "the old object is there")
            return nil
        }
        await check("Finder: two people change a file, and both versions stay") {
            let entry = try await create("shared.txt", "start", in: root)
            try await service.upload(try file("other", "theirs"), bucket: bucket, key: prefix + "shared.txt")
            let result = try await sync.modify(entry.id, base: entry.version, name: nil, parent: nil, contents: try file("new", "mine"))
            let both = [try await text("shared.txt"), try await text("shared (conflict).txt")]
            try expect(result.fetch && both == ["theirs", "mine"], "\(both)")
            return nil
        }
        await check("Finder: a delete spares a version the user did not see") {
            let entry = try await create("seen.txt", "start", in: root)
            try await service.upload(try file("other", "newer"), bucket: bucket, key: prefix + "seen.txt")
            try expect(try await isKept { try await sync.delete(entry.id, base: entry.version, isRecursive: false) }, "it was deleted")
            guard let now = try sync.store.entry(entry.id) else { throw Unexpected(description: "Finder lost it") }
            try await sync.delete(entry.id, base: now.version, isRecursive: false)
            try expect(try await text("seen.txt") == nil, "it is still there")
            return nil
        }
        await check("Finder: rename and delete a folder") {
            guard let one = try await sync.create("one", in: root, isFolder: true, file: nil) else { throw Unexpected(description: "no folder") }
            guard let sub = try await sync.create("sub", in: one.id, isFolder: true, file: nil) else { throw Unexpected(description: "no folder") }
            let inside = try await create("f.txt", "inside", in: sub.id)
            _ = try await sync.modify(one.id, base: nil, name: "two", parent: nil, contents: nil)
            try expect(try await text("two/sub/f.txt") == "inside", "not moved")
            try expect(try await service.list(bucket: bucket, prefix: prefix + "one/").objects.isEmpty, "the old folder is there")
            try expect(try sync.place(inside.id).key == prefix + "two/sub/f.txt", "the number points elsewhere")
            do { try await sync.delete(one.id, base: nil, isRecursive: false); throw Unexpected(description: "a full folder was deleted") } catch FinderProblem.notEmpty {}
            try await sync.delete(one.id, base: nil, isRecursive: true)
            try expect(try await !names(root).contains("two"), "it is still there")
            return nil
        }
        await check("Finder: changes on the server are found, also deletes") {
            let entry = try await create("gone.txt", "x", in: root), start = try sync.store.change()
            try expect(try await !sync.refresh(root), "a change without a change")
            try await service.delete(bucket: bucket, key: prefix + "gone.txt")
            try await service.upload(try file("other", "x"), bucket: bucket, key: prefix + "came.txt")
            try expect(try await sync.refresh(root), "no change was found")
            let changes = try sync.store.changes(after: start, limit: 100).changes
            try expect(changes.contains { $0.id == entry.id && $0.entry == nil } && changes.contains { $0.entry?.name == "came.txt" }, "\(changes)")
            return nil
        }
        await check("Finder: clusters and buckets cannot change, and nothing goes beside them") {
            for id in [0, cluster.id] { do { _ = try await create("no.txt", "x", in: id); throw Unexpected(description: "created") } catch FinderProblem.readOnly {} }
            for id in [cluster.id, try await sync.page(cluster.id).entries[0].id] {
                try expect(try await isKept { try await sync.delete(id, base: nil, isRecursive: true) }, "it was deleted")
                do { _ = try await sync.modify(id, base: nil, name: "no", parent: nil, contents: nil); throw Unexpected(description: "renamed") } catch FinderProblem.readOnly {}
            }
            return nil
        }
        await check("Finder: the same bucket name on two clusters") {
            var other = saved.withLock { $0 }
            (other.id, other.cluster) = ("other", "check-2")
            let both = Mutex([saved.withLock { $0 }, other])
            let sync = FinderSync(store: try FinderStore(folder.appending(path: "finder-\(UUID().uuidString).sqlite"))) { both.withLock { $0 } }
            let clusters = try await sync.page(0).entries
            try expect(clusters.map(\.shown) == ["check", "check-2"], "\(clusters)")
            for cluster in clusters { try expect(try await sync.page(cluster.id).entries.map(\.shown) == [bucket], "not in \(cluster.shown)") }
            // Removing the last connection of a cluster removes its folder.
            both.withLock { _ = $0.removeLast() }
            try expect(try await sync.refresh(0), "the removed cluster was not seen")
            try expect(try await sync.page(0).entries.map(\.shown) == ["check"], "the removed cluster is there")
            // A new bucket in a known cluster arrives without opening the cluster.
            other.cluster = "check"; other.bucket = "another"
            both.withLock { $0.append(other) }
            try expect(try await sync.refresh(0), "the new bucket was not seen")
            return nil
        }
    } catch { await check("Finder: start") { throw error } }
    await check("Finder: remove what was created") {
        let service = try S3Service(base), found = FoundKeys()
        try await service.listAll(bucket: bucket, prefix: prefix) { found.add($0.map(\.key)) }
        precondition(found.all.allSatisfy { $0.hasPrefix(prefix) } && found.all.count < 100)
        let failures = found.all.isEmpty ? [] : try await service.delete(bucket: bucket, keys: found.all)
        try expect(failures.isEmpty, "\(failures.count) left")
        return "\(found.all.count) objects"
    }
}

/// Collects keys from a sendable closure.
final class FoundKeys: Sendable {
    private let keys = Mutex<[String]>([])
    var all: [String] { keys.withLock { $0 } }
    func add(_ new: [String]) { keys.withLock { $0 += new } }
}

/// Removes what a failed run of the checks left in the test bucket, by the ID of the run.
@MainActor func clean(_ path: String, _ context: String, _ run: String) async throws {
    guard let id = UUID(uuidString: run) else { throw Unexpected(description: "not the ID of a run") }
    let service = try await S3Service(testClaim(load(path, context))), prefix = "s3dev-check/\(id.uuidString.lowercased())/", found = FoundKeys()
    await check("Remove what run \(id) left") {
        try await service.listAll(bucket: TestBucket.name, prefix: prefix) { found.add($0.map(\.key)) }
        for key in found.all { print("      \(key)") }
        for key in found.all { try await service.delete(bucket: TestBucket.name, key: key) }
        return "\(found.all.count) objects"
    }
}

/// Finds the allowed claim by discovery, and reads only its Secret.
@MainActor func testClaim(_ client: KubeClient) async throws -> S3Connection {
    let report = try await Discovery(client).run()
    guard let found = report.connections.first(where: { $0.id == "claim/openshift-storage/\(TestBucket.name)" }), found.bucket == TestBucket.name,
          let host = found.host, case .known(let endpoint) = report.endpoints[host] else { throw Unexpected(description: "the test claim wasn't found") }
    let keys = try await Discovery.keys(secret: found.secret, namespace: found.namespace, on: client)
    return S3Connection(name: TestBucket.name, endpoint: endpoint, accessKey: keys.access, secretKey: keys.secret, bucket: TestBucket.name)
}

/// Discovery on a real cluster. Reads no Secret except the allowed one.
@MainActor func discover(_ path: String, _ context: String) async throws {
    let client = try await load(path, context)
    await check("Discovery") {
        let start = ContinuousClock.now, report = try await Discovery(client).run()
        for found in report.connections { print("      \(found.id) \(found.bucket == nil ? "all buckets" : "one bucket") \(found.isRGW ? "RGW" : "MCG") \(found.state)") }
        for (host, endpoint) in report.endpoints { print("      \(host) -> \(endpoint)") }
        try expect(!report.connections.contains { $0.name.contains("noobaa-ceph") }, "a system user is listed")
        return "as \(report.user), ODF \(report.version ?? "?"), \(report.connections.count) found in \(start.duration(to: .now))"
    }
    await check("Keys of the test claim open its bucket through the Route") {
        let connection = try await testClaim(client)
        let page = try await S3Service(connection).list(bucket: TestBucket.name)
        return "\(page.folders.count) folders at \(connection.endpoint.host() ?? "")"
    }
}

@MainActor func discoverLocal(_ port: Int, _ requests: String) async throws {
    func client(_ token: String) async throws -> KubeClient {
        try await KubeClient(kubeconfig(server: "http://localhost:\(port)", authority: nil, user: "token: \(token)"), context: "x", allowCommand: { _ in false })
    }
    func states(_ report: ClusterReport) -> [String: FoundConnection.State] { Dictionary(report.connections.map { ($0.name, $0.state) }) { $1 } }
    let mcg = BucketHost.service(name: "s3", namespace: "openshift-storage"), domain = "apps.cluster-a.example.com"

    await check("Administrator: everything, without system users, across pages") {
        let report = try await Discovery(client("admin")).run(), found = states(report)
        try expect(Set(found.keys) == ["MCG, all buckets", "model-registry", "reports", "build-artifacts", "backups", "invoices", "payments", "analytics"], "\(found.keys)")
        try expect(found["invoices"] == .notBound("Pending") && found.filter { $0.value == .ready }.count == 7, "\(found)")
        try expect(report.endpoints[mcg] == .known(URL(string: "https://s3-openshift-storage.\(domain)")!), "\(report.endpoints)")
        let rgw = report.connections.first { $0.name == "backups" }
        try expect(rgw?.isRGW == true && report.endpoints[rgw!.host!] == .known(URL(string: "https://ocs-storagecluster-cephobjectstore-secure-openshift-storage.\(domain)")!), "RGW endpoint")
        try expect(report.version == "4.22.6" && report.user == "admin" && report.allMissing.isEmpty, "\(report.allMissing)")
        return "\(found.count) found"
    }
    await check("Searching reads no Secret") {
        let log = try String(contentsOfFile: requests, encoding: .utf8)
        try expect(log.contains("configmaps") && !log.contains("/secrets"), "a Secret was read")
        return nil
    }
    await check("Developer: own projects, with the missing permissions named") {
        let report = try await Discovery(client("jdoe")).run(), found = states(report)
        try expect(found["reports"] == .ready && found["invoices"] == .notBound("Pending"), "\(found)")
        try expect(found["payments"] == .denied(Permission("get", "secrets", namespace: "team-d", name: "payments")), "\(found)")
        try expect(found["MCG, all buckets"] == .denied(Permission("get", "secrets", namespace: "openshift-storage", name: "noobaa-admin")), "\(found)")
        try expect(report.missing.contains(Permission("list", "objectbucketclaims", group: "objectbucket.io", namespace: "team-b")), "\(report.missing)")
        guard case .suggested(let url?, _) = report.endpoints[mcg] else { throw Unexpected(description: "no suggested endpoint") }
        try expect(url.absoluteString == "https://s3-openshift-storage.\(domain)", "\(url)")
        return "\(report.allMissing.count) permissions missing"
    }
    await check("No projects: one more can be named") {
        let discovery = Discovery(try await client("nobody")), report = try await discovery.run()
        try expect(report.allMissing.contains(Permission("list", "objectbucketclaims", group: "objectbucket.io")), "\(report.allMissing)")
        try expect(try await !discovery.look(in: "team-a"), "it was allowed")
        return nil
    }
    await check("No S3 Route: buckets are listed, endpoint reported as not exposed") {
        let report = try await Discovery(client("noroute")).run()
        try expect(report.endpoints[mcg] == .notExposed && states(report)["reports"] == .ready, "\(report.endpoints)")
        return nil
    }
    await check("No ODF") {
        do { try await Discovery(client("noodf")).run() } catch Discovery.Failure.noDataFoundation { return nil }
        throw Unexpected(description: "it was found")
    }
    await check("Expired login") {
        do { try await Discovery(client("expired")).run() } catch let error as KubeClient.StatusError where error.code == 401 { return nil }
        throw Unexpected(description: "it was accepted")
    }
    await check("Keys of a claim and of an RGW user") {
        let admin = try await client("admin")
        for secret in ["reports", "rook-user-analytics"] {
            let keys = try await Discovery.keys(secret: secret, namespace: secret == "reports" ? "team-a" : "openshift-storage", on: admin)
            try expect(keys.access == "demo" && keys.secret == "demo-secret", secret)
        }
        return nil
    }
}

/// Collects the request log.
final class Entries: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [RequestLogEntry] = []
    func add(_ entry: RequestLogEntry) { lock.withLock { list.append(entry) } }
    var all: [RequestLogEntry] { lock.withLock { list } }
}

/// Scan, search, compare, versions and new objects.
@MainActor func insights(_ demo: S3Service) async {
    final class Box<Value: Sendable>: Sendable {
        private let value: Mutex<Value>
        init(_ value: Value) { self.value = Mutex(value) }
        func change(_ body: (inout Value) -> Void) { value.withLock { body(&$0) } }
        var now: Value { value.withLock { $0 } }
    }
    func all(_ bucket: String, _ prefix: String = "") async throws -> [S3Object] {
        let found = Box<[S3Object]>([])
        try await demo.listAll(bucket: bucket, prefix: prefix) { page in found.change { $0 += page } }
        return found.now
    }
    await check("Scan of a bucket") {
        let scan = Box(BucketScan())
        try await demo.listAll(bucket: "backups", prefix: "") { page in scan.change { $0.add(page) } }
        let result = scan.now
        try expect(result.count == 155 && result.silentDays() == 9, "\(result.count) objects, silent \(String(describing: result.silentDays()))")
        try expect(result.children(at: []).first?.name == "database" && result.children(at: ["database"]).count == 2, "wrong folders")
        try expect(try await demo.unfinishedUploads(bucket: "backups") == 0, "unfinished uploads")
        return nil
    }
    await check("Search in text and gzip") {
        let objects = try await all("build-artifacts", "previews/"), pattern = try TextPattern("REQUEST 39999 ")
        var found: [String: Int] = [:], skipped: Set<String> = []
        for object in objects where object.size > 0 {
            if let matches = try await pattern.matches(in: object, bucket: "build-artifacts", demo, limit: 10) {
                if let first = matches.first { found[object.key] = first.line }
            } else { skipped.insert(object.key) }
        }
        try expect(found["previews/server.log"] == 40000 && found["previews/server.log.gz"] == 40000 && found["previews/packed-large.log"] == 40000 && found.count == 3, "\(found)")
        try expect(skipped.contains("previews/firmware.bin") && !skipped.contains("previews/people.csv"), "\(skipped)")
        return nil
    }
    await check("Compare two buckets") {
        let folder = "releases/2026/"
        let result = Comparison(try await all("build-artifacts", folder), prefix: folder, try await all("artifacts-copy", folder), prefix: folder)
        let states = Dictionary(uniqueKeysWithValues: result.items.map { ($0.id, $0.state) })
        try expect(states["checksums.txt"] == .onlyLeft && states["old.txt"] == .onlyRight && states["manifest.json"] == .different && states["release-notes.md"] == .same, "\(states)")
        return nil
    }
    await check("Old versions, and a restore") {
        func history() async throws -> VersionHistory {
            let found = Box<[S3Version]>([])
            try await demo.listVersions(bucket: "versioned", prefix: "docs/") { page in found.change { $0 += page } }
            return VersionHistory(found.now)
        }
        let before = try await history(), then = before.objects(at: .now.addingTimeInterval(-4 * 86400))
        try expect(then.map(\.id) == ["docs/a.txt", "docs/b.txt", "docs/users.csv"] && then.map(\.change) == [.changed, .none, .deleted], "\(then)")
        try expect(before.objects(at: .now).map(\.id) == ["docs/a.txt", "docs/b.txt"], "now")
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try await demo.download(bucket: "versioned", key: "docs/a.txt", versionID: then[0].version.versionID, to: file)
        try expect(try String(contentsOf: file, encoding: .utf8) == "a, second\n", "wrong version")
        try await demo.restore(bucket: "versioned", key: "docs/users.csv", versionID: then[2].version.versionID)
        try expect(try await demo.head(bucket: "versioned", key: "docs/users.csv").size == 21, "not restored")
        try expect(try await history().objects(at: .now).count == 3, "not in the history")
        try await demo.delete(bucket: "versioned", key: "docs/users.csv")
        return nil
    }
    await check("New objects in a folder") {
        var watch = FolderWatch()
        func look() async throws -> [String] {
            let (folders, objects) = try await FolderWatch.contents(demo, bucket: "empty", prefix: "")
            return watch.look(folders: folders, objects: objects)
        }
        try expect(try await look().isEmpty, "first look")
        try await demo.putEmpty(bucket: "empty", key: "new.txt")
        try await demo.putEmpty(bucket: "empty", key: "sub/new.txt")
        let found = try await look(), after = try await look()
        try await demo.delete(bucket: "empty", key: "new.txt")
        try await demo.delete(bucket: "empty", key: "sub/new.txt")
        try expect(found == ["new.txt", "sub/"] && after.isEmpty, "\(found) \(after)")
        do { _ = try await FolderWatch.contents(demo, bucket: "many-objects", prefix: "events/") } catch is FolderWatch.TooLarge { return nil }
        throw Unexpected(description: "no limit")
    }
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

    // First, because later checks change the same buckets.
    await insights(try service())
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
    let folder = FileManager.default.temporaryDirectory.appending(path: "odf-s3-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    await changes(demo, bucket: "empty", prefix: "check/", folder: folder)
    await finder(S3Connection(name: "finder", endpoint: URL(string: "http://localhost:\(port)")!, accessKey: "demo", secretKey: "not-a-real-secret"),
                 bucket: "empty", prefix: "finder/", folder: folder)
    let batches = entries.all.filter { $0.call.operation == "DeleteObjects" }
    await check("Delete in one request really is one") {
        try expect(batches.map(\.status) == [200], "\(batches.map(\.status))")
        try expect(batches[0].awsCLI.contains("delete-objects"), batches[0].awsCLI)
        return nil
    }
    await check("Objects that can't be deleted are named, the others are deleted") {
        let failures = try await demo.delete(bucket: "versioned", keys: ["docs/a.txt", "locked/keep.txt", "docs/b.txt"])
        try expect(failures.map(\.key) == ["locked/keep.txt"] && (failures[0].error as? S3Problem)?.kind == .denied, "\(failures)")
        try expect(try await demo.list(bucket: "versioned").folders == ["locked/"], "docs/ is still there")
        return nil
    }
    await check("Upload denied") {
        let file = folder.appending(path: "small")
        try Data("x".utf8).write(to: file)
        return try await problem(.denied) { try await demo.upload(file, bucket: "versioned", key: "locked/new.txt") }
    }
    await check("A file that changes during the upload is not stored") {
        let file = folder.appending(path: "growing")
        try Data(count: 20 << 20).write(to: file)
        _ = try await problem(.changed) {
            try await demo.upload(file, bucket: "empty", key: "growing") { sent in
                guard sent == 8 << 20, let handle = try? FileHandle(forWritingTo: file) else { return }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data("more".utf8))
                try? handle.close()
            }
        }
        try expect(try await demo.existing(bucket: "empty", key: "growing") == nil, "it was stored")
        try expect(try await demo.unfinishedUploads(bucket: "empty") == 0, "an upload is left")
        return nil
    }
    await check("Versioning") {
        let states = [try await demo.versioning(bucket: "versioned"), try await demo.versioning(bucket: "empty")]
        try expect(states == ["Enabled", nil], "\(states)")
        return nil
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
case ("find", 2):
    // Counts and time only.
    let start = ContinuousClock.now, result = try await KubeconfigSearch.run(in: URL(filePath: arguments[1]))
    print("\(result.progress.checked) files checked, \(result.progress.kubeconfigs) kubeconfigs, \(start.duration(to: .now))")
case ("discover", 3): try await discover(arguments[1], arguments[2])
case ("discover-local", 3): try await discoverLocal(Int(arguments[1])!, arguments[2])
case ("browse", 2): try await browse(Int(arguments[1])!)
case ("s3-clean", 4): try await clean(arguments[1], arguments[2], arguments[3])
case ("s3", 3): try await s3(arguments[1], arguments[2])
default:
    print("usage: Checks local DIR PORT | cluster KUBECONFIG CONTEXT OC SCRIPT | s3 KUBECONFIG CONTEXT | s3-clean KUBECONFIG CONTEXT RUN | browse PORT | discover KUBECONFIG CONTEXT | discover-local PORT REQUESTS | find FOLDER")
    exit(2)
}
print(failures == 0 ? "All passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
