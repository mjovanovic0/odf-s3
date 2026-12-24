import UniformTypeIdentifiers

enum ContentType {
    /// What browsers and other tools expect, by the ending of the name.
    static func of(_ name: String) -> String? { UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType }
}
