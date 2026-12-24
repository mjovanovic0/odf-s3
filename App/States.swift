import S3Core
import SwiftUI

/// What happened, why, and what the user can do, for any error.
struct Explanation {
    enum Action { case tryAgain, refreshKeys, editConnection, openBucket, openObject, copyDetails, dateSettings }

    var title: String
    var text: String
    var detail: String?
    var report: String?
    var actions: [Action]

    /// - Parameter cluster: where the keys can be fetched again, if they came from one.
    init(_ error: any Error, connection: S3Connection, cluster: String? = nil) {
        guard let problem = error as? S3Problem else {
            if error is CancellationError {
                (title, text, actions) = ("Cancelled", "The request was stopped before the server answered.", [.tryAgain])
            } else if let problem = error as? CertificateProblem {
                (title, text, actions) = ("The certificate for \(problem.host) needs your decision", "Open the connection in the main window to see it.", [.tryAgain])
            } else {
                (title, text, actions) = ("This didn’t work", error.localizedDescription, [.tryAgain])
            }
            return
        }
        detail = problem.summary
        report = problem.report
        let bucket = problem.bucket ?? connection.name
        switch problem.kind {
        case .unreachable(let cause):
            title = "Can’t reach \(problem.host)"
            text = switch cause {
            case .timedOut: "The server did not answer within \(Int(HTTPTransport.timeout)) seconds. Check that you are on the right network or VPN, and that the endpoint is correct."
            case .unknownHost: "No server has this name. Check the endpoint for typing mistakes, and that you are on the right network or VPN."
            case .refused: "The computer answered, but nothing accepts connections on port \(problem.port). Check the port, and that the server is running."
            case .offline: "This Mac has no network connection."
            case .noTLS: "A secure connection couldn’t be set up. The server may only support plain HTTP on this port, or an old version of TLS."
            case .dropped, .other: "The connection broke off before the server had answered."
            }
            actions = [.tryAgain, .editConnection]
        case .keysRejected:
            title = "The server didn’t accept these keys"
            text = "The access key or the secret key is wrong, or was replaced on the server."
                + (cluster.map { " The keys came from \($0), which may have new ones." } ?? "")
            actions = (cluster == nil ? [] : [.refreshKeys]) + [.editConnection, .tryAgain, .copyDetails]
        case .clockDiffers:
            title = "This Mac’s clock doesn’t match the server’s"
            text = "S3 refuses requests when the clocks are more than about 15 minutes apart. If this Mac’s time is right, the server’s is wrong."
            actions = [.dateSettings, .tryAgain]
        case .denied:
            switch problem.operation {
            case "ListBuckets":
                title = "These keys can’t list buckets"
                text = "The server accepted the keys but refused this action. If you know a bucket’s name, you can open it directly."
                actions = [.openBucket, .copyDetails]
            case "ListObjectsV2":
                title = "These keys can’t list objects in \(bucket)"
                text = "The server accepted the keys but refused this action. The bucket may still contain objects. If you know an object’s key, you can open it directly."
                actions = [.openObject, .copyDetails]
            default:
                title = "These keys can’t read this object"
                text = "The server accepted the keys but refused this action in \(bucket)."
                actions = [.copyDetails]
            }
        case .noSuchBucket:
            title = "There is no bucket named \(bucket)"
            text = "It may have been deleted, or the name is spelled differently. Bucket names are case-sensitive on some servers."
            actions = connection.bucket == nil ? [.openBucket, .copyDetails] : [.editConnection, .copyDetails]
        case .notFound:
            title = "This object no longer exists"
            text = "Nothing is stored under this key in \(bucket). Keys are case-sensitive."
            actions = [.tryAgain, .copyDetails]
        case .wrongRegion(let region):
            title = "\(bucket) is in another region"
            text = region.map { "Change the region of this connection to \($0)." } ?? "Change the region of this connection to the one the bucket is in."
            actions = [.editConnection, .copyDetails]
        case .changed:
            title = "The object changed while it was being read"
            text = "Someone stored a new version. Nothing was mixed: try again to get the new one."
            actions = [.tryAgain]
        case .notSupported:
            title = "This server doesn’t support \(problem.operation)"
            text = "Other actions may still work."
            actions = [.copyDetails]
        case .busy:
            title = "The server is busy"
            text = "It asked to slow down, and three tries weren’t enough."
            actions = [.tryAgain, .copyDetails]
        case .other:
            title = "The server reported an error"
            text = problem.message ?? "It gave no explanation."
            actions = [.tryAgain, .copyDetails]
        }
    }
}

/// The layout every error and empty screen shares.
struct StateView<Extra: View, Buttons: View>: View {
    var title: String
    var text: String
    var detail: String?
    @ViewBuilder var extra: Extra
    @ViewBuilder var buttons: Buttons

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text(text).foregroundStyle(.secondary).lineSpacing(2)
                if let detail { DetailBox { Text(detail).monospaced() } }
                extra
                HStack { buttons }.padding(.top, 4)
            }
            .textSelection(.enabled)
            .frame(maxWidth: 520, alignment: .leading)
            .padding(36)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
    }
}

extension StateView where Extra == EmptyView {
    init(title: String, text: String, detail: String? = nil, @ViewBuilder buttons: () -> Buttons) {
        self.init(title: title, text: text, detail: detail, extra: { EmptyView() }, buttons: buttons)
    }
}

struct DetailBox<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content.font(.callout).frame(maxWidth: .infinity, alignment: .leading).padding(12)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
    }
}

struct ErrorView: View {
    let explanation: Explanation
    let perform: (Explanation.Action) -> Void

    init(_ error: any Error, connection: S3Connection, cluster: String? = nil, perform: @escaping (Explanation.Action) -> Void) {
        explanation = Explanation(error, connection: connection, cluster: cluster)
        self.perform = perform
    }

    var body: some View {
        StateView(title: explanation.title, text: explanation.text, detail: explanation.detail) {
            ForEach(Array(explanation.actions.enumerated()), id: \.offset) { index, action in
                let button = Button(label(action)) {
                    if action == .copyDetails { Clipboard.copy(explanation.report ?? explanation.title) } else { perform(action) }
                }
                if index == 0, action != .copyDetails { button.keyboardShortcut(.defaultAction) } else { button }
            }
        }
    }

    private func label(_ action: Explanation.Action) -> String {
        switch action {
        case .tryAgain: "Try again"
        case .refreshKeys: "Refresh from cluster"
        case .editConnection: "Edit connection"
        case .openBucket: "Open bucket by name"
        case .openObject: "Open object by key"
        case .copyDetails: "Copy details"
        case .dateSettings: "Open Date & Time settings"
        }
    }
}

struct CertificateView: View {
    let original: CertificateProblem
    let notSent: String
    let cancel: () -> Void
    let accept: (_ problem: CertificateProblem, _ always: Bool) -> Void
    @State private var isReviewing = false

    init(_ problem: CertificateProblem, notSent: String = "Your keys have not been sent.", cancel: @escaping () -> Void, accept: @escaping (CertificateProblem, Bool) -> Void) {
        original = problem
        self.notSent = notSent
        self.cancel = cancel
        self.accept = accept
    }

    private var problem: CertificateProblem { isReviewing ? original.reviewed : original }

    var body: some View {
        StateView(title: title, text: text) {
            DetailBox {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 20, verticalSpacing: 8) {
                    line("Issued by", problem.certificate.issuer + (problem.certificate.isSelfSigned ? " (self-signed)" : ""),
                         isBad: problem.issues.contains(.untrusted))
                    if problem.issues.contains(.expired) {
                        line("Expired", problem.certificate.notAfter.formatted(date: .abbreviated, time: .shortened), isBad: true)
                    } else {
                        line("Valid", "\(problem.certificate.notBefore.formatted(date: .abbreviated, time: .omitted)) to \(problem.certificate.notAfter.formatted(date: .abbreviated, time: .omitted))",
                             isBad: problem.issues.contains(.notYetValid))
                    }
                    if problem.issues.contains(.wrongHost) { line("Issued for", names, isBad: true) }
                    if case .changed(let earlier) = problem.issues.first {
                        line("Accepted earlier", earlier, isCode: true)
                        line("SHA-256 now", problem.certificate.sha256, isBad: true, isCode: true)
                    } else {
                        line("SHA-256", problem.certificate.sha256, isCode: true)
                    }
                }
            }
        } buttons: {
            // Cancel is the default, so Return never accepts anything.
            Button("Cancel", action: cancel).keyboardShortcut(.defaultAction)
            ForEach(Array(problem.choices.enumerated()), id: \.offset) { _, choice in
                switch choice {
                case .connectOnce: Button("Connect once") { accept(problem, false) }
                case .connectAnyway: Button("Connect anyway") { accept(problem, false) }
                case .alwaysTrust: Button("Always trust this certificate") { accept(problem, true) }
                case .reviewNew: Button("Review new certificate") { isReviewing = true }
                }
            }
        }
        .onChange(of: original) { isReviewing = false }
    }

    private var names: String {
        problem.certificate.names.isEmpty ? "no host name" : problem.certificate.names.prefix(5).joined(separator: ", ")
    }

    private var title: String {
        switch problem.issues.first {
        case .changed: "The certificate for \(problem.host) is not the one you accepted"
        case .expired: "The certificate for \(problem.host) has expired"
        case .notYetValid: "The certificate for \(problem.host) is not valid yet"
        case .wrongHost: "The certificate is not for \(problem.host)"
        default: "This Mac doesn’t trust the certificate for \(problem.host)"
        }
    }

    private var text: String {
        var parts: [String] = []
        for issue in problem.issues {
            switch issue {
            case .changed: parts.append("The server may have a new certificate, or someone may be answering in its place.")
            case .untrusted:
                parts.append(problem.certificate.isSelfSigned
                    ? "The server signed its own certificate, so its identity can’t be checked. Accept it only if you know this server."
                    : "This Mac doesn’t know the issuer, so the server’s identity can’t be checked. Accept it only if you know this server.")
            case .expired:
                parts.append("It ran out \(problem.certificate.notAfter.formatted(.relative(presentation: .numeric))). The server may simply need a renewal, but an expired certificate gives weaker proof of who you are talking to.")
            case .notYetValid: parts.append("It starts later than today. Check that this Mac’s clock is right.")
            case .wrongHost: parts.append("It was issued for \(names), not for \(problem.host).")
            }
        }
        return (parts + [notSent]).joined(separator: " ")
    }

    private func line(_ label: String, _ value: String, isBad: Bool = false, isCode: Bool = false) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).monospaced(isCode).foregroundStyle(isBad ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
        }
    }
}

/// Grey rows while a listing takes longer than a moment. After 5 seconds it says what it waits for.
struct LoadingView: View {
    let since: Date
    let what: String
    let server: String
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach([0.38, 0.52, 0.3, 0.46, 0.41], id: \.self) { width in
                GeometryReader { space in
                    HStack {
                        RoundedRectangle(cornerRadius: 4).fill(.quaternary).frame(width: space.size.width * width, height: 10)
                        Spacer()
                        RoundedRectangle(cornerRadius: 4).fill(.quaternary).frame(width: 110, height: 10)
                    }
                    .frame(maxHeight: .infinity)
                }
                .frame(height: 30)
                Divider()
            }
            Spacer()
            TimelineView(.periodic(from: since, by: 1)) { context in
                let seconds = Int(context.date.timeIntervalSince(since).rounded())
                if seconds >= 5 {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Still listing \(what)").fontWeight(.semibold)
                            Text("Waiting for \(server) to answer. \(seconds) seconds so far.").foregroundStyle(.secondary).monospacedDigit()
                        }
                        Spacer()
                        Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                    }
                }
            }
        }
        .padding(20)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Listing \(what)")
    }
}
