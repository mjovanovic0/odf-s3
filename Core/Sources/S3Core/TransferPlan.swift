import Foundation

/// One file and the key it gets.
public struct UploadItem: Sendable, Equatable {
    public var file: URL
    public var key: String
    public var size: Int64
    public var modified: Date?

    public init(file: URL, key: String, size: Int64, modified: Date? = nil) {
        self.file = file
        self.key = key
        self.size = size
        self.modified = modified
    }
}

public enum UploadPlan {
    /// Why a file the user chose is not uploaded.
    public enum Skipped: Sendable, Equatable { case sameKey, unreadable, linkToFolder }

    /// The files to upload from what the user chose. Folders keep their structure.
    public static func items(for chosen: [URL], into prefix: String) -> (items: [UploadItem], skipped: [(item: UploadItem, reason: Skipped)]) {
        var items: [UploadItem] = [], skipped: [(item: UploadItem, reason: Skipped)] = [], seen: Set<String> = []
        func skip(_ url: URL, _ path: String, _ reason: Skipped) { skipped.append((UploadItem(file: url, key: prefix + path, size: 0), reason)) }
        func add(_ url: URL, _ path: String) {
            guard url.lastPathComponent != ".DS_Store" else { return }
            let file = url.resolvingSymlinksInPath()
            guard let values = try? FileManager.default.attributesOfItem(atPath: file.path) else { return skip(url, path, .unreadable) }
            if values[.type] as? FileAttributeType == .typeDirectory { return skip(url, path, .linkToFolder) }
            // Sockets and devices have no contents to upload.
            guard values[.type] as? FileAttributeType == .typeRegular else { return }
            // Some file systems split "č" into two characters. Other computers would then not find the key.
            let item = UploadItem(file: url, key: prefix + path.precomposedStringWithCanonicalMapping, size: (values[.size] as? NSNumber)?.int64Value ?? 0,
                                  modified: values[.modificationDate] as? Date)
            if seen.insert(item.key).inserted { items.append(item) } else { skipped.append((item, .sameKey)) }
        }
        for url in chosen {
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
                add(url, url.lastPathComponent)
                continue
            }
            // Links to folders are not followed, so loops can't happen.
            let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.producesRelativePathURLs]) { folder, _ in
                skip(folder, folder.lastPathComponent, .unreadable)
                return true
            }
            while let file = files?.nextObject() as? URL {
                if (try? file.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { continue }
                add(file.absoluteURL, url.lastPathComponent + "/" + file.relativePath)
            }
        }
        return (items, skipped)
    }
}

/// Where objects go on this Mac. Keys can hold anything: "..", names that differ only in case, or a name that is both a file and a folder.
public enum DownloadPlan {
    /// A relative path for each key, given as its parts. An empty last part stands for a folder without contents, and its path ends in "/".
    /// - Parameter existing: names that are in the target folder already. They are never replaced.
    public static func paths(for keys: [[String]], existing: [String]) -> (paths: [String], renamed: Int) {
        // macOS usually sees upper and lower case, and both spellings of "č", as the same.
        func fold(_ text: String) -> String { text.decomposedStringWithCanonicalMapping.lowercased() }
        func clean(_ part: String) -> String { ["", ".", ".."].contains(part) ? "_" : part.replacingOccurrences(of: "\0", with: "_") }
        func numbered(_ name: String, _ number: Int, isFolder: Bool) -> String {
            let ending = isFolder ? "" : (name as NSString).pathExtension
            return ending.isEmpty ? "\(name) \(number)" : "\((name as NSString).deletingPathExtension) \(number).\(ending)"
        }

        var top = Set(existing.map(fold)), topFolders: [String: String] = [:]
        for parts in keys where parts.count > 1 && topFolders[parts[0]] == nil {
            let name = clean(parts[0])
            var free = name, number = 2
            while !top.insert(fold(free)).inserted { (free, number) = (numbered(name, number, isFolder: true), number + 1) }
            topFolders[parts[0]] = free
        }
        let folders = keys.map { parts in
            parts.count < 2 ? "" : ([topFolders[parts[0]]!] + parts.dropFirst().dropLast().map(clean)).joined(separator: "/") + "/"
        }
        var taken = top
        for folder in Set(folders) {
            var path = ""
            for part in folder.split(separator: "/") {
                path += (path.isEmpty ? "" : "/") + part
                taken.insert(fold(path))
            }
        }
        var renamed = 0
        let paths = zip(keys, folders).map { parts, folder in
            if parts.count > 1, parts.last == "" { return folder }
            let name = clean(parts.last ?? "")
            var free = folder + name, number = 2
            while !taken.insert(fold(free)).inserted { (free, number) = (folder + numbered(name, number, isFolder: false), number + 1) }
            if free != folder + (parts.last ?? "") { renamed += 1 }
            return free
        }
        return (paths, renamed)
    }
}
