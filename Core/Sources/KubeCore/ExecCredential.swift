import Foundation

/// Runs a kubeconfig's credential command and reads the `ExecCredential` it prints.
public enum ExecCredential {
    public enum Failure: Error, Equatable {
        /// The user hasn't allowed this command to run.
        case notAllowed
        case notFound(String)
        case failed(exitCode: Int32)
        case timedOut
        case invalidOutput
    }

    struct Response: Decodable {
        struct Status: Decodable {
            var token: String?, clientCertificateData: String?, clientKeyData: String?
        }
        var status: Status?
    }

    static func run(_ exec: Kubeconfig.ExecCommand, cluster: Kubeconfig.Cluster, timeout: Duration = .seconds(60)) async throws -> Kubeconfig.Login {
        var environment = ProcessInfo.processInfo.environment
        // An app started from the Dock gets a minimal PATH without Homebrew.
        environment["PATH"] = [environment["PATH"], "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
            .compactMap(\.self).joined(separator: ":")
        environment.merge(exec.environment) { $1 }
        environment["KUBERNETES_EXEC_INFO"] = try info(exec, cluster)
        guard let path = resolve(exec.command, path: environment["PATH"] ?? "") else { throw Failure.notFound(exec.command) }

        let process = Process(), output = Pipe()
        process.executableURL = URL(filePath: path)
        process.arguments = exec.arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        // Commands may print secrets when they fail, so their messages are dropped.
        process.standardError = FileHandle.nullDevice

        let (exits, exit) = AsyncStream<Int32>.makeStream()
        process.terminationHandler = { exit.yield($0.terminationStatus); exit.finish() }
        try process.run()
        let running = UncheckedProcess(process)
        let timer = Task {
            try await Task.sleep(for: timeout)
            running.process.terminate()
            return true
        }
        defer { timer.cancel() }
        let handle = output.fileHandleForReading
        let data = try await withTaskCancellationHandler {
            try await Task.detached { try handle.readToEnd() ?? Data() }.value
        } onCancel: { running.process.terminate() }
        var code: Int32 = -1
        for await status in exits { code = status }
        try Task.checkCancellation()
        if process.terminationReason == .uncaughtSignal { throw Failure.timedOut }
        guard code == 0 else { throw Failure.failed(exitCode: code) }
        return try login(from: data)
    }

    static func login(from output: Data) throws -> Kubeconfig.Login {
        guard let status = try? JSONDecoder().decode(Response.self, from: output).status else { throw Failure.invalidOutput }
        if let certificate = status.clientCertificateData, let key = status.clientKeyData {
            return .certificate(certificate: Data(certificate.utf8), key: Data(key.utf8))
        }
        guard let token = status.token, !token.isEmpty else { throw Failure.invalidOutput }
        return .token(token)
    }

    private static func info(_ exec: Kubeconfig.ExecCommand, _ cluster: Kubeconfig.Cluster) throws -> String {
        var spec: [String: Any] = ["interactive": false]
        if exec.providesClusterInfo {
            var info: [String: Any] = ["server": cluster.server.absoluteString]
            info["certificate-authority-data"] = cluster.authority?.base64EncodedString()
            spec["cluster"] = info
        }
        let object: [String: Any] = ["apiVersion": exec.apiVersion, "kind": "ExecCredential", "spec": spec]
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private static func resolve(_ command: String, path: String) -> String? {
        let candidates = command.contains("/") ? [command] : path.split(separator: ":").map { "\($0)/\(command)" }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

private struct UncheckedProcess: @unchecked Sendable {
    let process: Process
    init(_ process: Process) { self.process = process }
}
