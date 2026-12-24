import KubeCore
import Observation
import S3Core
import SwiftUI

/// One piece of work on a cluster, with the questions that may come up on the way: an unknown certificate,
/// or a credential command that hasn't been allowed yet.
@MainActor @Observable
final class ClusterSession {
    enum Phase {
        case working
        case certificate(CertificateProblem)
        case command(Kubeconfig.ExecCommand)
        case failed(any Error)
        case done
    }

    private(set) var cluster: SavedCluster
    private(set) var phase = Phase.working
    private(set) var since = Date.now
    /// How the kubeconfig logs in, for advice on renewing it.
    private(set) var login: Kubeconfig.Login?

    @ObservationIgnored private let accepted: AcceptedCertificates
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var answer: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var work: ((KubeClient) async throws -> Void)?
    /// Certificates accepted until the app quits, by cluster.
    private static var untilQuit: [SavedCluster.ID: AcceptedCertificates] = [:]

    init(_ cluster: SavedCluster) {
        self.cluster = cluster
        accepted = Self.untilQuit[cluster.id] ?? AcceptedCertificates(always: cluster.acceptedCertificates)
        Self.untilQuit[cluster.id] = accepted
    }

    /// Lets the user pick another kubeconfig for a saved cluster, then tries again.
    func chooseFile(_ app: AppModel) {
        KubeconfigPanel.choose { [self] path in
            do {
                cluster = try cluster.moved(to: path)
                app.save(cluster)
                retry()
            } catch { phase = .failed(error) }
        }
    }

    static func forgetCertificates(of cluster: SavedCluster) { untilQuit[cluster.id] = nil }

    func run(_ work: @escaping (KubeClient) async throws -> Void) {
        self.work = work
        retry()
    }

    /// Reads the kubeconfig again, so a new login is picked up.
    func retry() {
        guard let work else { return }
        stop()
        phase = .working
        since = .now
        task = Task {
            do {
                try await work(try await connect())
                if !Task.isCancelled { phase = .done }
            } catch {
                guard !Task.isCancelled else { return }
                if let problem = error as? CertificateProblem { phase = .certificate(problem) } else { phase = .failed(error) }
            }
        }
    }

    func stop() {
        task?.cancel()
        answer?.resume(returning: false)
        answer = nil
    }

    private func connect() async throws -> KubeClient {
        let config = try Kubeconfig(contentsOf: URL(filePath: cluster.kubeconfig))
        login = try config.login(for: config.context(named: cluster.context))
        if case .none? = login { throw KubeClient.StatusError(code: 401) }
        return try await KubeClient(config, context: cluster.context, accepted: accepted) { [weak self] command in
            await self?.mayRun(command) ?? false
        }
    }

    private func mayRun(_ command: Kubeconfig.ExecCommand) async -> Bool {
        let fingerprint = SavedCluster.fingerprint(command)
        if cluster.allowedCommand == fingerprint { return true }
        phase = .command(command)
        let isAllowed = await withCheckedContinuation { answer = $0 }
        if isAllowed {
            cluster.allowedCommand = fingerprint
            phase = .working
            since = .now
        }
        return isAllowed
    }

    func allowCommand() {
        answer?.resume(returning: true)
        answer = nil
    }

    func accept(_ problem: CertificateProblem, always: Bool) {
        accepted.accept(problem, always: always)
        cluster.acceptedCertificates = accepted.saved
        retry()
    }

    func finishedSearch(found: Int) {
        cluster.lastSearched = .now
        cluster.foundCount = found
    }
}

extension SavedCluster {
    struct WrongFile: LocalizedError { var errorDescription: String? }

    /// This cluster, read from another kubeconfig. The file must lead to the same server, or refreshed keys would come from the wrong one.
    func moved(to path: String) throws -> SavedCluster {
        do {
            let choices = try Kubeconfig(contentsOf: URL(filePath: path)).clusterChoices.filter { $0.server == server }
            guard let match = choices.first(where: { $0.user == user }) ?? choices.first else {
                throw WrongFile(errorDescription: "That file has no context for \(server). To use another cluster, add it with +.")
            }
            var changed = self
            (changed.kubeconfig, changed.context, changed.user) = (path, match.context, match.user)
            return changed
        } catch let failure as Kubeconfig.Failure {
            let explanation = ClusterExplanation(failure, path: path)
            throw WrongFile(errorDescription: "\(explanation.title). \(explanation.text)")
        }
    }
}

/// What went wrong on a cluster, and what helps.
struct ClusterExplanation {
    enum Action { case tryAgain, reload, chooseFile, newConnection, copy(String, String) }

    var title: String
    var text: String
    var detail: String?
    var actions: [Action] = [.tryAgain]
    /// A new login in a terminal changes the kubeconfig, and then the app tries again by itself.
    var waitsForLogin = false

    @MainActor init(_ error: any Error, session: ClusterSession) {
        self.init(error, cluster: session.cluster, login: session.login)
    }

    init(_ error: any Error, cluster: SavedCluster, login: Kubeconfig.Login? = nil) {
        let host = URL(string: cluster.server)?.host() ?? cluster.server
        (title, text) = ("\(cluster.name) didn’t answer as expected", error.localizedDescription)
        switch error {
        case let error as KubeClient.StatusError where error.code == 401: expired(cluster, login)
        case let error as URLError where [.clientCertificateRejected, .clientCertificateRequired].contains(error.code): expired(cluster, login)
        case let error as KubeClient.StatusError:
            title = error.code == 403 ? "\(cluster.name) refused this" : "\(cluster.name) reported an error"
            text = error.code == 403 ? "Your account \(cluster.user) isn’t allowed to do something the app needs." : "The cluster answered, but not with what was asked for."
            detail = ["\(error.code)", error.reason, error.message].compactMap { $0 }.joined(separator: " ")
        case let error as URLError:
            let cause = S3Problem.Unreachable(error), port = URL(string: cluster.server)?.port ?? 443
            title = "Can’t reach \(host)"
            text = "The cluster’s API didn’t answer. Check that you are on the right network or VPN. Buckets you already added are not affected."
            detail = "\(cause.label): \(host), port \(port)"
        case Discovery.Failure.noDataFoundation:
            title = "\(cluster.name) has no OpenShift Data Foundation"
            text = "The app finds buckets that ODF provides. If this cluster uses another S3 server, enter its details yourself."
            actions = [.newConnection, .tryAgain]
        case Discovery.Failure.denied(let permission):
            let place = permission.namespace ?? "this cluster"
            title = "You can’t read \(permission.resource) in \(place)"
            text = "The keys for this bucket are in a secret, and your account \(cluster.user) isn’t allowed to read it. Ask an administrator of \(place) for access."
            detail = "Missing permission: \(permission.text)"
            actions = [.copy("Copy request", Permission.request([permission], user: cluster.user, server: cluster.server)), .tryAgain]
        case Discovery.Failure.missingSecret(let name, let namespace):
            title = "The keys are no longer on \(cluster.name)"
            text = "The bucket claim or user may have been deleted. The connection you have stays as it is."
            detail = "No secret \(name) in namespace \(namespace)"
        case Discovery.Failure.incompleteSecret(let name):
            title = "The secret has no S3 keys"
            text = "The bucket may still be being set up. Try again in a moment."
            detail = "Secret \(name)"
        case let failure as Kubeconfig.Failure: explain(failure, cluster)
        case let failure as ExecCredential.Failure:
            title = "The login command didn’t work"
            text = switch failure {
            case .notAllowed: "It wasn’t allowed to run."
            case .notFound(let command): "\(command) isn’t installed on this Mac, or can’t be found."
            case .failed(let code): "It stopped with exit code \(code). Run a command such as oc get projects in a terminal to see why."
            case .timedOut: "It took longer than a minute."
            case .invalidOutput: "It printed no credentials."
            }
        case is SavedCluster.WrongFile:
            title = "This kubeconfig can’t be used"
            actions = [.chooseFile, .reload]
        default: break
        }
    }

    init(_ failure: Kubeconfig.Failure, path: String) {
        (title, text) = ("", "")
        explain(failure, SavedCluster(name: "", kubeconfig: path, context: "", server: "", user: ""))
    }

    private mutating func expired(_ cluster: SavedCluster, _ login: Kubeconfig.Login?) {
        title = "Your login for \(cluster.name) has expired"
        text = "You need it only to find buckets or refresh keys. Buckets you already added keep working."
        if case .certificate? = login {
            text += " This kubeconfig logs in with a client certificate, which has to be replaced. Get a new kubeconfig from whoever gave you this one."
            actions = [.chooseFile, .reload]
            return
        }
        var words = ["oc", "login", "--web", cluster.server]
        if cluster.shownPath != "~/.kube/config" { words.append("--kubeconfig=\(cluster.kubeconfig)") }
        let command = words.map(RequestLogEntry.quoted).joined(separator: " ")
        text += " To log in again, run this command in a terminal."
        detail = command
        actions = [.copy("Copy command", command), .reload]
        waitsForLogin = true
    }

    private mutating func explain(_ failure: Kubeconfig.Failure, _ cluster: SavedCluster) {
        actions = [.chooseFile, .reload]
        detail = cluster.shownPath
        switch failure {
        case .missingFile(let path):
            (title, text) = ("The kubeconfig is missing", "There is no file at this path. It may have been moved or deleted.")
            detail = (path as NSString).abbreviatingWithTildeInPath
        case .unreadableFile(let path):
            (title, text) = ("The kubeconfig can’t be read", "macOS or the file’s permissions blocked it.")
            detail = (path as NSString).abbreviatingWithTildeInPath
        case .invalid(let path, let line, let reason):
            (title, text) = ("This file is \(reason.hasPrefix("not") ? reason : "not a valid kubeconfig")", reason.hasPrefix("not") ? "Its contents couldn’t be understood." : "Its contents couldn’t be understood: \(reason).")
            detail = (path as NSString).abbreviatingWithTildeInPath + (line.map { ", line \($0)" } ?? "")
        case .unknownContext(let name): (title, text) = ("The kubeconfig no longer has the context \(name)", "It may have been renamed or removed. Add the cluster again with the new context, or choose another file.")
        case .unknownCluster(let name): (title, text) = ("The kubeconfig is incomplete", "It has no usable server address for the cluster \(name).")
        case .unknownUser(let name): (title, text) = ("The kubeconfig is incomplete", "It has no entry for the user \(name).")
        case .unsupported(let field): (title, text) = ("This kubeconfig uses \(field)", "The app doesn’t support that setting yet.")
        }
    }
}

/// Shows whatever a session is waiting for. When the work is done, shows `content`.
struct ClusterSessionView<Content: View>: View {
    let session: ClusterSession
    let working: String
    /// Work that fills in its results as they come shows them early.
    var showsContentEarly = false
    let cancel: () -> Void
    var chooseFile: (() -> Void)?
    var newConnection: (() -> Void)?
    @ViewBuilder var content: Content

    var body: some View {
        switch session.phase {
        case .done: content
        case .working:
            if showsContentEarly { content } else {
                VStack(spacing: 10) {
                    ProgressView()
                    TimelineView(.periodic(from: session.since, by: 1)) { context in
                        let seconds = Int(context.date.timeIntervalSince(session.since).rounded())
                        Text(seconds < 5 ? working : "Waiting for \(session.cluster.name) to answer. \(seconds) seconds so far.")
                            .foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .certificate(let problem):
            CertificateView(problem, notSent: "Your login has not been sent.", cancel: cancel) { session.accept($0, always: $1) }
        case .command(let command):
            StateView(title: "Run a command to log in to \(session.cluster.name)?",
                      text: "This kubeconfig gets its login from a program on your Mac. Allow it only if you trust where the file came from. The app asks again if the command changes.",
                      detail: ([command.command] + command.arguments).map(RequestLogEntry.quoted).joined(separator: " ")) {
                Button("Cancel", action: cancel).keyboardShortcut(.defaultAction)
                Button("Run command") { session.allowCommand() }
            }
        case .failed(let error): failure(ClusterExplanation(error, session: session))
        }
    }

    private func failure(_ explanation: ClusterExplanation) -> some View {
        StateView(title: explanation.title, text: explanation.text, detail: explanation.detail) {
            ForEach(Array(explanation.actions.enumerated()), id: \.offset) { _, action in
                switch action {
                case .tryAgain: Button("Try again") { session.retry() }
                case .reload: Button("Reload kubeconfig") { session.retry() }
                case .chooseFile: if let chooseFile { Button("Choose another file", action: chooseFile) }
                case .newConnection: if let newConnection { Button("Add a manual connection", action: newConnection) }
                case .copy(let title, let text): Button(title) { Clipboard.copy(text) }
                }
            }
        }
        .task(id: explanation.waitsForLogin) {
            guard explanation.waitsForLogin else { return }
            let path = session.cluster.kubeconfig
            func changed() -> Date? { try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date }
            let before = changed()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if let now = changed(), now != before, !Task.isCancelled { return session.retry() }
            }
        }
    }
}

/// Fetches the keys of one connection again.
struct RefreshKeysSheet: View {
    @Environment(\.dismiss) private var dismiss
    let connection: S3Connection
    let app: AppModel
    @State private var session: ClusterSession
    @State private var result = ""

    init(connection: S3Connection, cluster: SavedCluster, app: AppModel) {
        self.connection = connection
        self.app = app
        _session = State(initialValue: ClusterSession(cluster))
    }

    var body: some View {
        VStack(spacing: 0) {
            ClusterSessionView(session: session, working: "Reading the keys of \(connection.name)", cancel: { dismiss() }, chooseFile: { session.chooseFile(app) }) {
                StateView(title: result, text: "\(connection.name) on \(session.cluster.name)") { EmptyView() }
            }
            Divider()
            HStack {
                Spacer()
                if case .done = session.phase { Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
                else { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
            }
            .padding(16)
        }
        .frame(width: 580, height: 380)
        .onAppear { refresh() }
        .onDisappear { session.stop() }
    }

    private func refresh() {
        guard let source = connection.source else { return }
        session.run { client in
            let keys = try await Discovery.keys(secret: source.secret, namespace: source.namespace, on: client)
            app.save(session.cluster)
            guard var current = app.connection(connection.id) else { return }
            if current.accessKey == keys.access, current.secretKey == keys.secret {
                result = "The cluster has the same keys"
                return
            }
            current.accessKey = keys.access
            current.secretKey = keys.secret
            try app.save(current)
            result = "The keys were replaced"
        }
    }
}
