import Foundation
@testable import S3Core
import Synchronization
import Testing
@testable import AssistantCore

private final class Harness: Sendable {
    let access: Mutex<AssistantAccess>
    let sent = Mutex<[JSON]>([])
    let connections: [S3Connection]

    init(_ access: AssistantAccess, _ connections: [S3Connection]) {
        self.access = Mutex(access)
        self.connections = connections
    }

    func ask(_ lines: String...) async -> [JSON] {
        let source = AssistantSource(access: { self.access.withLock { $0 } }, connections: { self.connections }, explain: { "\($0) \($1.name)" }, log: { _ in })
        let server = AssistantServer(source, version: "1") { line in
            #expect(!line.contains(10))
            self.sent.withLock { $0.append(try! JSONDecoder().decode(JSON.self, from: line)) }
        }
        sent.withLock { $0 = [] }
        for line in lines { server.receive(Data(line.utf8)); await server.finish() }
        return sent.withLock { $0 }
    }
}

private func connection(_ id: String, _ cluster: String? = nil, bucket: String? = nil, host: String = "a") -> S3Connection {
    S3Connection(id: id, name: id, cluster: cluster, endpoint: URL(string: "https://\(host).invalid")!, accessKey: "AKIA-TEST", secretKey: "hidden", bucket: bucket)
}

private let hello = #"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#
private func call(_ name: String, _ arguments: String = "{}", meta: String = "") -> String {
    #"{"jsonrpc":"2.0","id":"x","method":"tools/call","params":{"name":"\#(name)","arguments":\#(arguments)\#(meta)}}"#
}
private let modern = #","_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#
private func said(_ answer: JSON?) -> String { if case .array(let parts) = answer?["result"]?["content"] { parts.first?["text"]?.text ?? "" } else { "" } }

@Suite struct AssistantTests {
    @Test func olderClients() async {
        let answers = await Harness(.init(), []).ask(
            hello, #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#, #"{"jsonrpc":"2.0","id":3,"method":"resources/list"}"#)
        #expect(answers.count == 4)
        #expect(answers[0]["result"]?["protocolVersion"] == "2025-11-25")
        #expect(answers[1]["result"] == [:])
        guard case .array(let tools) = answers[2]["result"]?["tools"] else { Issue.record("no tools"); return }
        #expect(tools.compactMap { $0["name"]?.text } == AssistantTools.names)
        #expect(tools.allSatisfy { $0["annotations"]?["readOnlyHint"] == true })
        #expect(answers[2]["result"]?["resultType"] == nil)
        #expect(answers[3]["error"]?["code"] == -32601)
    }

    @Test func unknownOlderVersionGetsOurs() async {
        let answers = await Harness(.init(), []).ask(#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"1999-01-01"}}"#)
        #expect(answers[0]["result"]?["protocolVersion"] == "2025-11-25")
    }

    @Test func currentClients() async {
        func request(_ method: String, _ meta: String) -> String { #"{"jsonrpc":"2.0","id":1,"method":"\#(method)","params":{"_meta":{\#(meta)}}}"# }
        let version = #""io.modelcontextprotocol/protocolVersion":"#, capabilities = #","io.modelcontextprotocol/clientCapabilities":{}"#
        let answers = await Harness(.init(), []).ask(
            request("server/discover", version + #""2026-07-28""# + capabilities), request("tools/list", version + #""2026-07-28""# + capabilities),
            request("tools/list", version + #""1900-01-01""# + capabilities), request("tools/list", version + #""2026-07-28""#), request("tools/list", ""),
            call("list_buckets", meta: modern))
        #expect(answers[0]["result"]?["supportedVersions"] == ["2026-07-28"])
        for answer in answers[0...1] {
            #expect(answer["result"]?["resultType"] == "complete" && answer["result"]?["ttlMs"] != nil && answer["result"]?["cacheScope"] == "public")
        }
        #expect(answers[2]["error"]?["code"] == -32022 && answers[2]["error"]?["data"]?["requested"] == "1900-01-01")
        #expect(answers[3]["error"]?["code"] == -32602 && answers[4]["error"]?["code"] == -32602)
        #expect(answers[5]["result"]?["resultType"] == "complete")
    }

    @Test func brokenMessages() async {
        let answers = await Harness(.init(), []).ask("{", "[]", #"{"id":null,"method":"ping"}"#, #"{"id":1,"result":{}}"#, call("delete_object"), hello, call("delete_object"))
        #expect(answers.map { $0["error"]?["code"] } == [-32700, -32600, -32600, -32602, nil, -32602])
    }

    @Test func accessIsReadForEachCall() async {
        let one = connection("one", "c", bucket: "logs"), all = connection("all")
        var access = AssistantAccess()
        access.set("logs", of: one, to: true)
        access.set("mine", of: all, to: true)
        let harness = Harness(access, [one, all])
        #expect(said(await harness.ask(hello, call("list_buckets")).last).contains("is off"))
        harness.access.withLock { $0.isOn = true }
        let list = await harness.ask(hello, call("list_buckets")).last
        #expect(said(list) == #"{"buckets":[{"bucket":"mine","connection":"all"},{"bucket":"logs","cluster":"c","connection":"one"}]}"#)
        for arguments in [#"{"bucket":"secret"}"#, #"{"bucket":"logs","cluster":"other"}"#, #"{"bucket":"logs","connection":"all"}"#] {
            let refused = await harness.ask(hello, call("list_objects", arguments)).last
            #expect(refused?["result"]?["isError"] == true && said(refused).contains("did not select"))
        }
        #expect(said(await harness.ask(hello, call("list_objects")).last).contains("missing"))
        harness.access.withLock { $0.isOn = false }
        #expect(said(await harness.ask(hello, call("read_object", #"{"bucket":"logs","key":"a"}"#)).last).contains("is off"))
    }

    @Test func sameNameOnTwoServers() async {
        let first = connection("one", "a", bucket: "logs"), second = connection("two", "b", bucket: "logs", host: "b")
        var access = AssistantAccess(isOn: true)
        for one in [first, second] { access.set("logs", of: one, to: true) }
        #expect(said(await Harness(access, [first, second]).ask(hello, call("list_objects", #"{"bucket":"logs"}"#)).last).contains("Several buckets"))
    }

    @Test func accessFollowsTheConnection() {
        var one = connection("one", bucket: "logs"), access = AssistantAccess(isOn: true)
        access.set("logs", of: one, to: true)
        #expect(access.includes("logs", of: one) && !access.includes("other", of: one))
        one.bucket = "production"
        #expect(!access.includes("logs", of: one) && !access.includes("production", of: one) && access.selected(of: one).isEmpty)
        access.forget("one")
        #expect(access == AssistantAccess(isOn: true))
    }

    @Test(arguments: ["abcčž", "ab€", "a😀b", "plain"]) func partsJoinToTheWholeText(_ text: String) {
        let data = Data(text.utf8)
        for size in 4...8 {
            var start = 0, joined = ""
            while start < data.count {
                let slice = Data(data.dropFirst(start).prefix(size))
                guard let part = TextPart(slice, isLast: start + slice.count == data.count), part.length > 0 else { Issue.record("no part"); return }
                joined += part.text
                start += part.length
            }
            #expect(joined == text)
        }
    }

    @Test func otherEncodings() {
        let wide = Data([0xFF, 0xFE]) + "hello".data(using: .utf16LittleEndian)!
        #expect(TextPart(wide, isLast: true)?.text == "hello")
        #expect(TextPart(wide.dropFirst(6), isLast: true, mark: wide.prefix(2)) == TextPart(wide.dropFirst(6), isLast: true, mark: Data([0xFF, 0xFE])))
        #expect(TextPart(Data(wide.dropFirst(6)), isLast: true, mark: wide.prefix(2))?.text == "llo")
        #expect(TextPart(Data([1, 0, 2, 0]), isLast: true) == nil)
    }

    @Test func logKeepsTheNewest() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = AssistantLog(folder: folder)
        #expect(log.entries().isEmpty && log.modified == nil)
        DispatchQueue.concurrentPerform(iterations: AssistantLog.limit + 20) { number in
            var entry = RequestLogEntry(date: .now, duration: .milliseconds(3), connection: "\(number)", endpoint: URL(string: "https://h")!, region: "r",
                                        call: S3Call(operation: "GetObject", bucket: "b", target: "k"))
            entry.isFromAssistant = true
            log.add(entry)
        }
        #expect(log.entries().count == AssistantLog.limit && log.entries().allSatisfy(\.isFromAssistant))
        #expect(Set(log.entries().map(\.id)).count == AssistantLog.limit)
        let mode = try FileManager.default.attributesOfItem(atPath: folder.appending(path: "assistant-requests.jsonl").path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        try log.removeAll()
        try log.removeAll()
        #expect(log.entries().isEmpty)
    }
}
