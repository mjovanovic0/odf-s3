import AssistantCore
import Foundation
import S3Core

/// The app without windows, as the Model Context Protocol server of an assistant. It ends when the assistant closes it.
@MainActor enum AssistantProcess {
    static func run() -> Never {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let source = source()
        Task.detached {
            await AssistantServer.serve(source, version: version)
            exit(0)
        }
        dispatchMain()
    }

    private static func source() -> AssistantSource {
        #if DEBUG
        if let port = DemoScript.port {
            let store = DemoStore(port: port, logFolder: DemoScript.logFolder)
            let access = store.assistantAccess(), connections = store.all()
            return AssistantSource(access: { access }, connections: { connections }, explain: explain, log: logger(store.assistantLog) { true })
        }
        #endif
        let store = ConnectionStore.shared
        return AssistantSource(access: { try store.assistantAccess() }, connections: { try store.all() }, explain: explain,
                               log: logger(store.assistantLog) { (try? store.assistantAccess().isOn) == true })
    }

    /// Nothing is written after the user turned the switch off.
    private nonisolated static func logger(_ log: AssistantLog?, isOn: @escaping @Sendable () -> Bool) -> RequestLog {
        { entry in
            guard isOn() else { return }
            var entry = entry
            entry.isFromAssistant = true
            log?.add(entry)
        }
    }

    @Sendable private nonisolated static func explain(_ error: any Error, _ connection: S3Connection) -> String {
        let explanation = Explanation(error, connection: connection)
        return "\(explanation.title). \(explanation.text)" + (explanation.detail.map { " (\($0))" } ?? "")
    }
}
