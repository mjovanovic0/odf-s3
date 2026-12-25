import S3Core
import SwiftUI

extension BrowserModel {
    /// Keys that mean the same in every view.
    func handle(_ event: NSEvent) -> Bool {
        let command = event.modifierFlags.contains(.command)
        switch event.specialKey {
        case .carriageReturn?, .enter?: break
        case .downArrow? where command: break
        case .upArrow? where command:
            goUp()
            return true
        default:
            guard event.charactersIgnoringModifiers == " " else { return false }
            preview()
            return true
        }
        if let row = selectedRows.first, selection.count == 1 { open(row) }
        return true
    }
}

/// The right-click menu, the same in every view.
@MainActor enum RowMenu {
    static func fill(_ menu: NSMenu, for clicked: Row, in listing: Listing, of browser: BrowserModel) {
        // Like Finder: a click outside the selection acts on the clicked row only.
        var selected = [clicked]
        if listing.selection.contains(clicked.id) { selected = listing.rows.filter { listing.selection.contains($0.id) } }
        else if browser.style != .columns { listing.selection = [clicked.id] }
        else if clicked.object != nil { browser.select([clicked.id], in: listing) }
        let chosen = browser.chosen(selected, in: listing), location = clicked.object.flatMap { browser.location($0.key) }
        let several = selected.count > 1
        func add(_ title: String, _ action: @escaping @MainActor () -> Void) { menu.addItem(ActionItem(title, action)) }

        if clicked.object == nil, !several {
            add("Open") { browser.go(to: clicked.kind == .bucket ? clicked.name : listing.bucket, prefix: clicked.kind == .bucket ? "" : clicked.id) }
        }
        if clicked.kind != .bucket {
            if !several, clicked.object != nil { add("Preview") { browser.preview() } }
            if let chosen { add(several ? "Download \(selected.count) items" : "Download") { browser.download(chosen) } }
            menu.addItem(.separator())
        }
        if clicked.kind == .bucket {
            add("Copy name") { Clipboard.copy(selected.map(\.name).joined(separator: "\n")) }
            add("Copy S3 URI") { Clipboard.copy(selected.map { "s3://\($0.name)" }.joined(separator: "\n")) }
            if !several { add("Compare with…") { browser.compareFolder(bucket: clicked.name, prefix: "") } }
            if !several, browser.connection?.openedBuckets?.contains(clicked.name) == true {
                menu.addItem(.separator())
                add("Remove from this list") { browser.forgetBucket(clicked.name) }
            }
        } else {
            let bucket = listing.bucket ?? ""
            add(several ? "Copy keys" : clicked.object == nil ? "Copy prefix" : "Copy key") { Clipboard.copy(selected.map(\.id).joined(separator: "\n")) }
            add(several ? "Copy S3 URIs" : "Copy S3 URI") { Clipboard.copy(selected.map { "s3://\(bucket)/\($0.id)" }.joined(separator: "\n")) }
            guard let chosen else { return }
            menu.addItem(.separator())
            if !several, clicked.object == nil { add("Search in this folder…") { browser.searchObjects(in: clicked.id) } }
            if !several, clicked.object == nil {
                add("Compare with…") { browser.compareFolder(prefix: clicked.id) }
                add(browser.app.follows.item(chosen.connection.id, bucket, clicked.id) == nil ? "Follow" : "Stop following") { browser.toggleFollow(clicked.id) }
            }
            if chosen.objects.count == 2, chosen.folders.isEmpty { add("Compare") { browser.compareObjects(chosen.objects) } }
            if !several, let location { add("Edit tags") { browser.editTags(location) } }
            add(several ? "Delete \(selected.count) items" : "Delete") { browser.delete(chosen) }
        }
    }
}
