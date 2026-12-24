import S3Core
import SwiftUI

/// What the user is typing, before it is a connection.
struct ConnectionDraft: Equatable {
    var name = "", endpoint = "", accessKey = "", secretKey = "", region = "us-east-1", bucket = ""
    var usesPathStyle = true

    init() {}

    init(_ connection: S3Connection) {
        name = connection.name
        endpoint = connection.endpoint.absoluteString
        accessKey = connection.accessKey
        secretKey = connection.secretKey
        region = connection.region
        bucket = connection.bucket ?? ""
        usesPathStyle = connection.usesPathStyle
    }

    /// Nil until everything needed is there.
    func connection(changing old: S3Connection? = nil) -> S3Connection? {
        func clean(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let url = S3Connection.endpoint(from: endpoint), !clean(name).isEmpty, !clean(accessKey).isEmpty, !clean(secretKey).isEmpty else { return nil }
        var connection = old ?? S3Connection(name: "", endpoint: url, accessKey: "", secretKey: "")
        connection.name = clean(name)
        connection.endpoint = url
        connection.accessKey = clean(accessKey)
        connection.secretKey = clean(secretKey)
        connection.region = clean(region).isEmpty ? "us-east-1" : clean(region)
        connection.bucket = clean(bucket).isEmpty ? nil : clean(bucket)
        connection.usesPathStyle = usesPathStyle
        return connection
    }

    var endpointProblem: String? {
        endpoint.isEmpty || S3Connection.endpoint(from: endpoint) != nil ? nil : "Enter a server address, such as https://s3.example.com. Leave the bucket out."
    }
    var isUnencrypted: Bool { S3Connection.endpoint(from: endpoint)?.scheme == "http" }
}

/// Tries a connection that may not be saved yet.
@MainActor @Observable
final class ConnectionTest {
    enum Outcome { case success(String), warning(String), failure(Explanation) }

    private(set) var outcome: Outcome?
    private(set) var isRunning = false
    var certificateProblem: CertificateProblem?
    @ObservationIgnored private var task: Task<Void, Never>?

    func run(_ connection: S3Connection, accepted: AcceptedCertificates, log: @escaping RequestLog) {
        reset()
        isRunning = true
        task = Task {
            do {
                let service = try S3Service(connection, accepted: accepted, log: log)
                var found: String
                if let bucket = connection.bucket {
                    _ = try await service.list(bucket: bucket, limit: 1)
                    found = "\(bucket) is available"
                } else {
                    let count = try await service.buckets().count
                    found = "\(count) \(count == 1 ? "bucket" : "buckets") visible"
                }
                switch accepted.state(host: connection.host, port: connection.port) {
                case .trusted: found += ", certificate trusted"
                case .accepted: found += ", using the certificate you accepted"
                case nil: if !connection.usesTLS { found += ", not encrypted" }
                }
                finish(.success("Connected. \(found)."))
            } catch let problem as CertificateProblem {
                finish(nil)
                certificateProblem = problem
            } catch let problem as S3Problem where problem.kind == .denied && problem.operation == "ListBuckets" {
                finish(.warning("Connected, but these keys cannot list buckets. Enter a bucket, or open one by name later."))
            } catch { finish(.failure(Explanation(error, connection: connection))) }
        }
    }

    private func finish(_ outcome: Outcome?) {
        guard !Task.isCancelled else { return }
        self.outcome = outcome
        isRunning = false
    }

    func reset() {
        task?.cancel()
        outcome = nil
        certificateProblem = nil
        isRunning = false
    }
}

struct TestResult: View {
    let test: ConnectionTest

    var body: some View {
        if test.isRunning {
            HStack { ProgressView().controlSize(.small); Text("Connecting") }.foregroundStyle(.secondary)
        }
        switch test.outcome {
        case .success(let text): box(text, "checkmark.circle", .green)
        case .warning(let text): box(text, "exclamationmark.triangle", .orange)
        case .failure(let problem): box([problem.title + ".", problem.text, problem.detail].compactMap { $0 }.joined(separator: " "), "xmark.octagon", .red)
        case nil: EmptyView()
        }
    }

    private func box(_ text: String, _ symbol: String, _ color: Color) -> some View {
        Label { Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: symbol).foregroundStyle(color) }
            .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            .background(color.opacity(0.12), in: .rect(cornerRadius: 8))
    }
}

struct ConnectionSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let added: (S3Connection.ID) -> Void
    @State private var draft = ConnectionDraft()
    @State private var test = ConnectionTest()
    @State private var accepted = AcceptedCertificates()
    @State private var saveProblem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New S3 connection").font(.title2.weight(.semibold))
            field("Name") { TextField("Name", text: $draft.name, prompt: Text("MinIO lab")) }
            field("Endpoint", note: draft.endpointProblem ?? (draft.isUnencrypted ? "Not encrypted: others on the network can read what you transfer." : nil), isWarning: true) {
                TextField("Endpoint", text: $draft.endpoint, prompt: Text(verbatim: "https://minio.lab.example.com:9000")).monospaced()
            }
            HStack(alignment: .top, spacing: 14) {
                field("Access key", note: "Saved in the macOS Keychain.") { TextField("Access key", text: $draft.accessKey, prompt: Text("")).monospaced() }
                field("Secret key") { SecureField("Secret key", text: $draft.secretKey, prompt: Text("")) }
            }
            HStack(alignment: .top, spacing: 14) {
                field("Region") { TextField("Region", text: $draft.region).monospaced() }
                field("Bucket (optional)", note: "Enter a bucket if these keys cannot list buckets.") { TextField("Bucket (optional)", text: $draft.bucket, prompt: Text("")).monospaced() }
            }
            field("Bucket addressing") {
                Picker("Bucket addressing", selection: $draft.usesPathStyle) {
                    Text("Path-style, host/bucket").tag(true)
                    Text("Virtual-hosted, bucket.host").tag(false)
                }
                .pickerStyle(.radioGroup)
            }
            TestResult(test: test)
            if let saveProblem { Text(saveProblem).foregroundStyle(.red) }
            HStack {
                Button("Test connection") { runTest() }.disabled(draft.connection() == nil || test.isRunning)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add connection", action: add).keyboardShortcut(.defaultAction).disabled(draft.connection() == nil)
            }
            .padding(.top, 6)
        }
        .labelsHidden()
        .textFieldStyle(.roundedBorder)
        .padding(24)
        .frame(width: 500)
        .onChange(of: draft) { old, new in
            test.reset()
            // AWS names buckets in the host, everyone else usually in the path.
            if old.endpoint != new.endpoint { draft.usesPathStyle = new.connection()?.isAWS != true && !new.endpoint.contains(".amazonaws.com") }
        }
        .onDisappear { test.reset() }
        .certificateSheet(test, accepted: accepted, retry: runTest)
    }

    private func runTest() {
        if let connection = draft.connection() { test.run(connection, accepted: accepted, log: app.logger) }
    }

    private func add() {
        guard var connection = draft.connection() else { return }
        connection.acceptedCertificates = accepted.saved
        do {
            try app.save(connection, accepted: accepted)
            dismiss()
            added(connection.id)
        } catch { saveProblem = "The Keychain did not save the connection. \(error.localizedDescription)" }
    }

    private func field(_ label: String, note: String? = nil, isWarning: Bool = false, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).fontWeight(.medium).accessibilityHidden(true)
            content()
            if let note { Text(note).font(.callout).foregroundStyle(isWarning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary)).fixedSize(horizontal: false, vertical: true) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension View {
    /// Shows a certificate found during a test, and tests again once it is accepted.
    func certificateSheet(_ test: ConnectionTest, accepted: AcceptedCertificates, retry: @escaping () -> Void) -> some View {
        sheet(isPresented: Binding(get: { test.certificateProblem != nil }, set: { if !$0 { test.certificateProblem = nil } })) {
            if let problem = test.certificateProblem {
                CertificateView(problem) { test.certificateProblem = nil } accept: { problem, always in
                    accepted.accept(problem, always: always)
                    retry()
                }
                .frame(width: 580, height: 420)
            }
        }
    }
}
