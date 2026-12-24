import Foundation
import Synchronization
import Yams

/// Finds kubeconfigs in a folder and its subfolders by what is in them, since they can have any name.
/// Only reads files. Credential commands in them are not run.
public struct KubeconfigSearch: Sendable {
    /// A cluster that can be added, and the file it comes from.
    public struct Found: Sendable, Equatable, Identifiable {
        public var path: String
        public var choice: Kubeconfig.ClusterChoice
        public var id: String { "\(path)\n\(choice.context)" }

        public init(path: String, choice: Kubeconfig.ClusterChoice) {
            self.path = path
            self.choice = choice
        }
    }

    public struct Progress: Sendable, Equatable {
        public var checked = 0
        public var kubeconfigs = 0
        public init() {}
    }

    public struct Result: Sendable {
        public var found: [Found] = []
        public var progress = Progress()
        /// Logins left out because another file has the same server and user.
        public var duplicates = 0
    }

    /// Far more than a kubeconfig with hundreds of contexts needs.
    static let largestFile = 4 << 20

    /// Runs off the main thread. Cancelling the task stops it.
    public static func run(in folder: URL, onProgress: @escaping @Sendable (Progress) -> Void = { _ in }) async throws -> Result {
        let result = search(folder, onProgress)
        try Task.checkCancellation()
        return result
    }

    private static func search(_ folder: URL, _ onProgress: (Progress) -> Void) -> Result {
        struct File: Sendable { var path: String, config: Kubeconfig, changed: Date }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        // Hidden folders are included, because .kube is one. Links to folders are not followed, so loops can't happen.
        let files = FileManager.default.enumerator(at: URL(filePath: realPath(folder.path)), includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true })
        let library = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library").path
        var progress = Progress(), seen: Set<String> = [], configs: [File] = [], reported = ContinuousClock.now

        // Nearly all the time goes into waiting for files to open, so eight are opened at once.
        var batch: [URL] = []
        func checkBatch() {
            let files = batch, found = Mutex<[File]>([])
            batch = []
            DispatchQueue.concurrentPerform(iterations: min(8, files.count)) { worker in
                for index in stride(from: worker, to: files.count, by: 8) {
                    autoreleasepool {
                        guard let config = kubeconfig(at: files[index]) else { return }
                        let path = files[index].path, changed = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date
                        found.withLock { $0.append(File(path: path, config: config, changed: changed ?? .distantPast)) }
                    }
                }
            }
            configs += found.withLock { $0 }
            progress.checked += files.count
            progress.kubeconfigs = configs.count
            if reported.duration(to: .now) > .milliseconds(100) {
                onProgress(progress)
                reported = .now
            }
        }

        while let url = files?.nextObject() as? URL {
            if Task.isCancelled { break }
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true {
                if [".git", "node_modules"].contains(url.lastPathComponent) || url.path == library || isOnlyInCloud(url.path) { files?.skipDescendants() }
                continue
            }
            let file = values?.isSymbolicLink == true ? URL(filePath: realPath(url.path)) : url
            guard seen.insert(file.path).inserted else { continue }
            batch.append(file)
            if batch.count == 256 { checkBatch() }
        }
        checkBatch()

        // The same login often lies around in several files. One that holds credentials wins, then the newest.
        var result = Result(progress: progress), logins: Set<[String]> = []
        let all = configs.flatMap { file in
            file.config.clusterChoices.filter { URL(string: $0.server)?.host() != nil }.map { choice in
                (found: Found(path: file.path, choice: choice), hasLogin: file.config.hasLogin(choice.context), changed: file.changed)
            }
        }
        for item in all.sorted(by: { $0.hasLogin == $1.hasLogin ? ($0.changed, $1.found.path) > ($1.changed, $0.found.path) : $0.hasLogin }) {
            if logins.insert([item.found.choice.server, item.found.choice.user]).inserted { result.found.append(item.found) } else { result.duplicates += 1 }
        }
        result.found.sort { ($0.path, $0.choice.context) < ($1.path, $1.choice.context) }
        return result
    }

    /// The cheap questions come first: is it text, is it YAML, is it a kubeconfig. JSON is YAML too.
    static func kubeconfig(at url: URL) -> Kubeconfig? {
        var info = stat()
        // Pipes and devices could block for ever.
        guard stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, info.st_size <= largestFile,
              info.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        let file = open(url.path, O_RDONLY | O_NONBLOCK)
        guard file >= 0 else { return nil }
        defer { close(file) }

        // Plain C calls, because this runs for every file of what may be a very large folder.
        // Most files that aren't text show it at the start, so the rest of them is never read.
        let size = Int(info.st_size), start = min(size, 8192)
        let text: String? = withUnsafeTemporaryAllocation(byteCount: start, alignment: 1) { head -> String? in
            guard read(file, head.baseAddress, start) == start, memchr(head.baseAddress, 0, start) == nil else { return nil }
            var data = Data(head)
            if size > start {
                data.count = size
                let isComplete = data.withUnsafeMutableBytes { bytes in
                    var done = start
                    while done < size {
                        let count = read(file, bytes.baseAddress! + done, size - done)
                        guard count > 0 else { return false }
                        done += count
                    }
                    return true
                }
                guard isComplete else { return nil }
            }
            // Parsing YAML is slow, and every kubeconfig has these words.
            let isCandidate = data.withUnsafeBytes { bytes in
                memchr(bytes.baseAddress, 0, size) == nil && memmem(bytes.baseAddress, size, "clusters", 8) != nil
                    && memmem(bytes.baseAddress, size, "contexts", 8) != nil
            }
            return isCandidate ? String(data: data, encoding: .utf8) : nil
        }
        guard let text, let top = (try? Yams.compose(yaml: text))?.mapping else { return nil }

        if let kind = top["kind"]?.string, kind != "Config" { return nil }
        guard top["clusters"]?.sequence != nil, top["contexts"]?.sequence != nil,
              let config = try? Kubeconfig(yaml: text, path: url.path), !config.contexts.isEmpty else { return nil }
        return config
    }

    /// Without links, and always spelled the same: /tmp and /private/tmp are one folder.
    public static func realPath(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return path }
        defer { free(real) }
        return String(cString: real)
    }

    /// Reading such a file or folder would download it.
    private static func isOnlyInCloud(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_flags & UInt32(SF_DATALESS) != 0
    }
}
