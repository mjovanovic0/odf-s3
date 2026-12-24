import AppKit
import FileProviderUI

/// Finder shows this for an error that needs a decision, such as rejected keys. The app has the screen for it, so this only opens the app there.
final class ErrorViewController: FPUIActionExtensionViewController {
    override func loadView() {
        let label = NSTextField(wrappingLabelWithString: "ODF S3 opens and shows the problem.")
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        view = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 90))
        view.addSubview(label)
        NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: view.centerXAnchor), label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                                     label.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -40)])
    }

    override func prepare(forError error: any Error) {
        // The key is `AppLink.key`. This extension does without the S3 code.
        let link = (error as NSError).userInfo["ODFS3Link"] as? String
        var location = URLComponents(string: "odf-s3://show")!
        location.queryItems = [URLQueryItem(name: "location", value: extensionContext.domainIdentifier?.rawValue ?? "")]
        if let url = link.flatMap(URL.init(string:)) ?? location.url { NSWorkspace.shared.open(url) }
        extensionContext.completeRequest()
    }

    override func prepare(forAction identifier: String, itemIdentifiers: [NSFileProviderItemIdentifier]) { extensionContext.completeRequest() }
}
