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
                (title, text, actions) = ("Cancelled", "You stopped the request before the server answered.", [.tryAgain])
            } else if let problem = error as? CertificateProblem {
                (title, text, actions) = ("The certificate for \(problem.host) needs your decision", "Open the connection in the main window to see it.", [.tryAgain])
            } else if let problem = error as? TransferProblem {
                (title, text, actions) = (problem.rawValue, "", [])
            } else {
                (title, text, actions) = ("This did not work", error.localizedDescription, [.tryAgain])
            }
            return
        }
        detail = problem.summary
        report = problem.report
        let bucket = problem.bucket ?? connection.name
        switch problem.kind {
        case .unreachable(let cause):
            title = "Cannot reach \(problem.host)"
            text = switch cause {
            case .timedOut: "The server did not answer within \(Int(HTTPTransport.timeout)) seconds. Check that you are on the right network or VPN, and that the endpoint is correct."
            case .unknownHost: "No server has this name. Check the endpoint for typing mistakes, and that you are on the right network or VPN."
            case .refused: "The computer answered, but nothing accepts connections on port \(problem.port). Make sure that the port is correct and that the server is on."
            case .offline: "This Mac has no network connection."
            case .noTLS: "The app cannot make a secure connection. It is possible that this port supports only HTTP or an old version of TLS."
            case .dropped, .other: "The connection stopped before the server answered."
            }
            actions = [.tryAgain, .editConnection]
        case .keysRejected:
            title = "The server did not accept these keys"
            text = "The access key or the secret key is wrong, or the server has new keys."
                + (cluster.map { " The keys came from \($0). Refresh them to get the new keys." } ?? "")
            actions = (cluster == nil ? [] : [.refreshKeys]) + [.editConnection, .tryAgain, .copyDetails]
        case .clockDiffers:
            title = "This Mac’s clock does not match the server’s"
            text = "S3 refuses requests when the clocks are more than about 15 minutes apart. If this Mac’s time is right, the server’s is wrong."
            actions = [.dateSettings, .tryAgain]
        case .denied:
            switch problem.operation {
            case "ListBuckets":
                title = "These keys cannot list buckets"
                text = "The server accepted the keys but refused this action. If you know a bucket’s name, you can open it directly."
                actions = [.openBucket, .copyDetails]
            case "ListObjectsV2":
                title = "These keys cannot list objects in \(bucket)"
                text = "The server accepted the keys but refused this action. It is possible that the bucket contains objects. If you know an object’s key, you can open it directly."
                actions = [.openObject, .copyDetails]
            case "PutObject", "CreateMultipartUpload", "UploadPart", "CompleteMultipartUpload":
                title = "These keys cannot upload to \(bucket)"
                text = "The server accepted the keys but refused this action."
                actions = [.copyDetails]
            case "DeleteObject", "DeleteObjects":
                title = "These keys cannot delete this object"
                text = "The server accepted the keys but refused this action in \(bucket)."
                actions = [.copyDetails]
            case "GetObjectTagging", "PutObjectTagging", "DeleteObjectTagging":
                title = problem.operation == "GetObjectTagging" ? "These keys cannot read tags" : "These keys cannot change tags"
                text = "The server accepted the keys but refused this action in \(bucket)."
                actions = [.copyDetails]
            default:
                title = "These keys cannot read this object"
                text = "The server accepted the keys but refused this action in \(bucket)."
                actions = [.copyDetails]
            }
        case .noSuchBucket:
            title = "There is no bucket named \(bucket)"
            text = "Someone deleted it, or the name is not correct. On some servers, uppercase and lowercase letters are different."
            actions = connection.bucket == nil ? [.openBucket, .copyDetails] : [.editConnection, .copyDetails]
        case .notFound:
            title = "This object no longer exists"
            text = "Nothing is stored under this key in \(bucket). Keys are case-sensitive."
            actions = [.tryAgain, .copyDetails]
        case .wrongRegion(let region):
            title = "\(bucket) is in another region"
            text = region.map { "Change the region of this connection to \($0)." } ?? "Change the region of this connection to the one the bucket is in."
            actions = [.editConnection, .copyDetails]
        case .changed where problem.operation == "PutObject":
            title = "The file changed during the upload"
            text = "Try again to upload the new version."
            actions = [.tryAgain]
        case .changed:
            title = "The object changed during the download"
            text = "Someone stored a new version. Try again to get the new version."
            actions = [.tryAgain]
        case .notSupported:
            title = "This server does not support \(problem.operation)"
            text = "Other actions can continue to work."
            actions = [.copyDetails]
        case .busy:
            title = "The server is busy"
            text = "The app tried three times. Wait a moment, then try again."
            actions = [.tryAgain, .copyDetails]
        case .other:
            title = "The server reported an error"
            text = problem.message ?? "It gave no explanation."
            actions = [.tryAgain, .copyDetails]
        }
    }
}

extension Explanation {
    /// One line for a list of failures, such as "These keys cannot delete this object (403 AccessDenied)".
    static func reason(_ error: any Error, connection: S3Connection) -> String {
        guard let problem = error as? S3Problem else { return error is TransferProblem || error is CertificateProblem ? Explanation(error, connection: connection).title : error.localizedDescription }
        let code = [problem.status.map(String.init), problem.code].compactMap { $0 }.joined(separator: " ")
        return Explanation(error, connection: connection).title + (code.isEmpty ? "" : " (\(code))")
    }
}

/// The layout every error and empty screen shares: PatternFly's empty state.
struct StateView<Extra: View, Buttons: View>: View {
    var title: String
    var text: String
    var detail: String?
    var symbol: String?
    var status: PFStatus?
    @ViewBuilder var extra: Extra
    @ViewBuilder var buttons: Buttons

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                if let symbol = status?.symbol ?? symbol {
                    Image(systemName: symbol).font(.system(size: 40)).foregroundStyle(status?.color ?? Color(nsColor: PF.icon)).padding(.bottom, 4).accessibilityHidden(true)
                }
                Text(title).font(.title2).accessibilityAddTraits(.isHeader)
                Text(text).foregroundStyle(.secondary).lineSpacing(3)
                if let detail { DetailBox { Text(detail).font(.custom("RedHatMono-Regular", size: 12.5)) }.multilineTextAlignment(.leading) }
                extra.multilineTextAlignment(.leading)
                HStack(spacing: 10) { buttons }.padding(.top, 6)
            }
            .multilineTextAlignment(.center)
            .textSelection(.enabled)
            .frame(maxWidth: 540)
            .padding(36)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
    }
}

extension StateView where Extra == EmptyView {
    init(title: String, text: String, detail: String? = nil, symbol: String? = nil, status: PFStatus? = nil, @ViewBuilder buttons: () -> Buttons) {
        self.init(title: title, text: text, detail: detail, symbol: symbol, status: status, extra: { EmptyView() }, buttons: buttons)
    }
}

struct DetailBox<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content.font(.callout).frame(maxWidth: .infinity, alignment: .leading).padding(12)
            .background(Color(nsColor: PF.page), in: .rect(cornerRadius: PF.smallRadius))
            .overlay { RoundedRectangle(cornerRadius: PF.smallRadius).strokeBorder(Color(nsColor: PF.border), lineWidth: 1) }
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
        StateView(title: explanation.title, text: explanation.text, detail: explanation.detail, status: .danger) {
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

    init(_ problem: CertificateProblem, notSent: String = "The app did not send your keys.", cancel: @escaping () -> Void, accept: @escaping (CertificateProblem, Bool) -> Void) {
        original = problem
        self.notSent = notSent
        self.cancel = cancel
        self.accept = accept
    }

    private var problem: CertificateProblem { isReviewing ? original.reviewed : original }

    var body: some View {
        StateView(title: title, text: text, status: .warning) {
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
        case .expired: "The certificate for \(problem.host) expired"
        case .notYetValid: "The certificate for \(problem.host) is not valid yet"
        case .wrongHost: "The certificate is not for \(problem.host)"
        default: "This Mac does not trust the certificate for \(problem.host)"
        }
    }

    private var text: String {
        var parts: [String] = []
        for issue in problem.issues {
            switch issue {
            case .changed: parts.append("It is possible that the server has a new certificate, or that a different computer answers in its place.")
            case .untrusted:
                parts.append(problem.certificate.isSelfSigned
                    ? "The server signed its own certificate, so the app cannot check its identity. Accept it only if you know this server."
                    : "This Mac does not know the issuer, so the app cannot check the identity of the server. Accept it only if you know this server.")
            case .expired:
                parts.append("It ran out \(problem.certificate.notAfter.formatted(.relative(presentation: .numeric))). An old certificate gives less proof that this is the correct server.")
            case .notYetValid: parts.append("It starts later than today. Check that this Mac’s clock is right.")
            case .wrongHost: parts.append("It is for \(names), not for \(problem.host).")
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
                        RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: PF.hover)).frame(width: space.size.width * width, height: 10)
                        Spacer()
                        RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: PF.hover)).frame(width: 110, height: 10)
                    }
                    .frame(maxHeight: .infinity)
                }
                .frame(height: 38)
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
