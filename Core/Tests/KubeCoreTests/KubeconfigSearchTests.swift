import Foundation
import Testing
@testable import KubeCore

@Suite struct KubeconfigSearchTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "odf-s3-search-\(UUID().uuidString)")

    func config(_ server: String, user: String = "jdoe", login: String = "token: made-up", kind: String = "kind: Config") -> String {
        """
        \(kind)
        clusters:
        - {name: c, cluster: {server: "\(server)"}}
        contexts:
        - {name: main, context: {cluster: c, user: \(user)}}
        users:
        - {name: \(user), user: {\(login)}}
        """
    }

    func write(_ name: String, _ data: Data, age: TimeInterval = 0) throws {
        let url = folder.appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date.now - age], ofItemAtPath: url.path)
    }
    func write(_ name: String, _ text: String, age: TimeInterval = 0) throws { try write(name, Data(text.utf8), age: age) }

    func search() async throws -> (names: [String], result: KubeconfigSearch.Result) {
        let result = try await KubeconfigSearch.run(in: folder)
        let root = KubeconfigSearch.realPath(folder.path) + "/"
        return (result.found.map { $0.path.replacingOccurrences(of: root, with: "") }, result)
    }

    @Test func findsThemUnderAnyName() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try write("lab-cloud/lab-kubeconfig", config("https://a:6443"))
        try write("deep/er/still/notes.txt", config("https://b:6443", kind: ""))
        try write(".kube/config", config("https://c:6443"))
        try write("as.json", #"{"kind":"Config","clusters":[{"name":"c","cluster":{"server":"https://d:6443"}}],"contexts":[{"name":"x","context":{"cluster":"c","user":"u"}}],"users":[]}"#)
        #expect(try await search().names == [".kube/config", "as.json", "deep/er/still/notes.txt", "lab-cloud/lab-kubeconfig"])
    }

    @Test func passesOverEverythingElse() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let real = config("https://a:6443")
        try write("binary", Data(real.utf8) + [0, 1, 2])
        try write("latin1", Data(real.utf8) + [0xE9, 0x20])
        try write("empty", "")
        try write("readme.md", "Put the clusters and contexts in a kubeconfig.")
        try write("broken.yaml", real + "\n  - {oops: [")
        try write("deployment.yaml", config("https://a:6443", kind: "kind: ClusterList"))
        try write("words.yaml", "clusters: none\ncontexts: none")
        try write("no-contexts.yaml", "clusters: []\ncontexts: []\nusers: []")
        try write("no-server.yaml", config(""))
        try write("large.yaml", real + "\n#" + String(repeating: "x", count: KubeconfigSearch.largestFile))
        try write(".git/config-copy", real)
        try write("node_modules/x/kubeconfig", real)
        mkfifo(folder.appending(path: "pipe").path, 0o600)
        let (names, result) = try await search()
        #expect(names.isEmpty)
        #expect(result.duplicates == 0)
    }

    @Test func sameLoginIsListedOnce() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try write("old", config("https://a:6443"), age: 1000)
        try write("new", config("https://a:6443"), age: 10)
        try write("logged-out", config("https://a:6443", login: ""))
        try write("admin", config("https://a:6443", user: "admin"), age: 2000)
        let (names, result) = try await search()
        #expect(names == ["admin", "new"])
        #expect(result.duplicates == 2)
    }

    @Test func linksDoNotLoopOrRepeat() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try write("a/kubeconfig", config("https://a:6443"))
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "a/loop"), withDestinationURL: folder)
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "current"), withDestinationURL: folder.appending(path: "a/kubeconfig"))
        let (names, result) = try await search()
        #expect(names == ["a/kubeconfig"])
        #expect(result.duplicates == 0)
    }

    @Test func stopsWhenCancelled() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try write("kubeconfig", config("https://a:6443"))
        let folder = folder
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await KubeconfigSearch.run(in: folder)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
