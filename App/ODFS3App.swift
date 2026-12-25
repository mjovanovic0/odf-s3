import S3Core
import SwiftUI

@main
enum Main {
    static func main() {
        // An assistant starts the app this way. Then there are no windows and no Dock icon.
        if CommandLine.arguments.contains("--mcp") { AssistantProcess.run() } else { ODFS3App.main() }
    }
}

struct ODFS3App: App {
    @State private var model: AppModel
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    init() {
        UserDefaults.standard.register(defaults: [Preference.previewLimit: 20])
        TemporaryFiles.removeAll()
        #if DEBUG
        if let port = DemoScript.port {
            _model = State(initialValue: AppModel(store: DemoStore(port: port, logFolder: DemoScript.logFolder)))
            return
        }
        #endif
        let model = AppModel(store: ConnectionStore.shared)
        _model = State(initialValue: model)
        #if DEBUG
        FinderTest.run(model)
        #endif
    }

    var body: some Scene {
        WindowGroup { MainWindow(app: model).environment(model).onAppear { delegate.transfers = model.transfers } }
            .handlesExternalEvents(matching: ["show"])
            .defaultSize(width: 1080, height: 680)
            .commands { BrowserCommands() }
        Settings { SettingsView().environment(model) }
    }
}

/// Stops transfers before the app quits, so that no unfinished upload stays on a server.
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    var transfers: Transfers?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let transfers, transfers.isRunning else { return .terminateNow }
        Task {
            await transfers.stopAll()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

struct BrowserCommands: Commands {
    @FocusedValue(\.browser) private var browser

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("Add OpenShift Cluster…") { browser?.sheet = .addCluster }.disabled(browser == nil)
            Button("New S3 Connection") { browser?.sheet = .newConnection }.keyboardShortcut("n", modifiers: [.command, .shift]).disabled(browser == nil)
            Divider()
            Button("Open Bucket by Name…") { browser?.sheet = .openBucket }.disabled(browser?.connection == nil || browser?.connection?.bucket != nil)
            Button("Open Object by Key…") { browser?.sheet = .openObject }.keyboardShortcut("o", modifiers: [.command, .shift]).disabled(browser?.bucket == nil)
            Divider()
            Button("Upload…") { browser?.chooseUpload() }.keyboardShortcut("u").disabled(browser?.bucket == nil)
            Button("Download…") { browser?.download() }.keyboardShortcut("s", modifiers: [.command, .shift]).disabled(browser?.hasChosenRows != true)
            Button("Edit Tags…") { browser?.editTags() }.keyboardShortcut("t", modifiers: [.command, .option]).disabled(browser?.selection.count != 1 || browser?.selectedObjects.count != 1)
            Button("Delete…") { browser?.delete() }.keyboardShortcut(.delete).disabled(browser?.hasChosenRows != true)
        }
        CommandGroup(before: .sidebar) {
            Picker("View", selection: Binding(get: { browser?.style ?? .list }, set: { browser?.style = $0 })) {
                ForEach(Array(ViewStyle.allCases.enumerated()), id: \.element) { index, style in
                    Text(style.title).tag(style).keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
                }
            }
            .pickerStyle(.inline).labelsHidden().disabled(browser == nil)
            Button("Reload") { browser?.load() }.keyboardShortcut("r").disabled(browser?.connection == nil)
            Button("Enclosing Folder") { browser?.goUp() }.keyboardShortcut(.upArrow).disabled(browser?.canGoUp != true)
            Divider()
            Button(browser?.showsInspector == true ? "Hide Inspector" : "Show Inspector") { browser?.showsInspector.toggle() }
                .keyboardShortcut("i", modifiers: [.command, .option]).disabled(browser == nil)
            Button(browser?.showsLog == true ? "Hide Request Log" : "Show Request Log") { browser?.showsLog.toggle() }
                .keyboardShortcut("l", modifiers: [.command, .option]).disabled(browser == nil)
            Divider()
        }
    }
}

#if DEBUG
/// Set by `Scripts/demo.sh`, as options separated by "|". AppKit would take plain arguments for files to open.
///
/// `--demo PORT` uses made-up connections. `--show CONNECTION [BUCKET [PREFIX]]`, `--select KEY`, `--filter TEXT`, `--preview`,
/// `--panels`, `--sheet NAME`, `--settings TAB`, `--dark`, `--key CODE [command]`, `--download FOLDER`, `--more`, `--end` and `--accept` open a state directly.
/// `--sheet addCluster --contexts NAME... --connect`, then `--keep` with `--choose ID...`, `--allow` or `--add`, go through adding a cluster.
/// `--style NAME` picks a view. In Columns, `--pick LEVEL ID...` selects rows and `--focus LEVEL` moves the keyboard there. `--up` opens the enclosing folder.
/// `--upload PATH...` with `--answer new|replace|cancel`, `--delete` with `--type TEXT` and `--confirm`, `--tags` with `--tag KEY VALUE` and `--save-tags [mine|theirs]`,
/// `--failures`, `--retry`, `--cancel`, `--close`, `--drag` and `--quit` go through changing data.
/// `--settings assistants` with `--assistants on|off` and `--expand` shows what assistants can read, and `--log-folder FOLDER` has their requests.
/// With `--control FILE`, options written to that file are carried out while the app runs.
/// Puts a stand-in server in Finder, or takes it out again: "PORT|BUCKET", "PORT|BUCKET|wrong" or "remove". Then the app quits.
@MainActor enum FinderTest {
    static func run(_ model: AppModel) {
        guard let text = ProcessInfo.processInfo.environment["ODF_S3_FINDER_TEST"] else { return }
        let parts = text.split(separator: "|").map(String.init), id = parts.contains("wrong") ? "finder-test-wrong" : "finder-test"
        Task {
            do {
                if parts.count >= 2, let endpoint = URL(string: "http://localhost:\(parts[0])") {
                    var connection = S3Connection(name: id, endpoint: endpoint, accessKey: parts.contains("wrong") ? "wrong" : "demo", secretKey: "not-a-real-secret")
                    (connection.id, connection.bucket) = (id, parts[1])
                    try model.save(connection)
                } else {
                    for id in ["finder-test", "finder-test-wrong"] { if let connection = model.connection(id) { try model.remove(connection) } }
                }
            } catch { print("failed: \(error)") }
            await model.finder.finish()
            print("problem: \(model.finder.problem ?? "none"), kept: \(model.finder.kept?.path ?? "none")")
            exit(0)
        }
    }
}

@MainActor enum DemoScript {
    private static let start = ProcessInfo.processInfo.environment["ODF_S3_DEMO"] ?? ""
    static var port: Int? { Options(start)["--demo"]?.first.flatMap(Int.init) }

    static var logFolder: String? { Options(start)["--log-folder"]?.first }
    static var kubeconfig: String? { Options(start)["--kubeconfig"]?.first }
    static weak var adding: AddClusterModel?

    struct Options {
        private var values: [String: [String]] = [:]

        init(_ text: String) {
            var name = ""
            for word in text.trimmingCharacters(in: .newlines).split(separator: "|").map(String.init) {
                if word.hasPrefix("--") { name = word; values[name] = [] } else { values[name, default: []].append(word) }
            }
        }

        subscript(_ name: String) -> [String]? { values[name] }
    }

    static func run(_ browser: BrowserModel, openSettings: OpenSettingsAction) -> Bool {
        guard port != nil else { return false }
        let options = Options(start)
        Task {
            await perform(options, browser, openSettings)
            guard let file = options["--control"]?.first else { return }
            var last = ""
            while true {
                if let text = try? String(contentsOfFile: file, encoding: .utf8), text != last {
                    last = text
                    await perform(Options(text), browser, openSettings)
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        return options["--show"] != nil
    }

    private static func change(_ options: Options, _ browser: BrowserModel) async {
        func wait(_ ready: () -> Bool) async { for _ in 0..<200 where !ready() { try? await Task.sleep(for: .milliseconds(50)) } }
        browser.isDropTarget = options["--drag"] != nil
        if options["--close"] != nil { browser.dialog = nil }
        if let paths = options["--upload"], let target = browser.uploadTarget { browser.upload(paths.map { URL(filePath: $0) }, to: target) }
        if let answer = options["--answer"]?.first, case .overwrite(let question) = browser.dialog {
            question.give(["new": .onlyNew, "replace": .replace][answer] ?? .cancel)
            browser.dialog = nil
        }
        if options["--delete"] != nil { browser.delete() }
        if case .delete(let question) = browser.dialog {
            if let text = options["--type"]?.first { question.typed = text }
            if options["--confirm"] != nil {
                await wait { question.isAllowed }
                if question.isAllowed { browser.app.transfers.delete(question.items, from: question.chosen) }
                browser.dialog = nil
            }
        }
        if options["--tags"] != nil { browser.editTags() }
        if let number = options["--press"]?.first.flatMap(Int.init) {
            // Presses the real button, as a click does. SwiftUI gives AppKit no names, so buttons go by their order in the sheet.
            func buttons(_ view: NSView) -> [NSButton] { ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons) }
            let found = NSApp.windows.first(where: \.isSheet)?.contentView.map(buttons) ?? []
            var tags: [String] { if case .tags(let editor) = browser.dialog { editor.tags.map(\.key) } else { [] } }
            let before = tags
            if found.indices.contains(number) { found[number].performClick(nil) }
            FileHandle.standardError.write(Data("press \(number) of \(found.count): \(before) -> \(tags)\n".utf8))
        }
        if case .tags(let editor) = browser.dialog {
            await wait { !editor.isBusy }
            if let tag = options["--tag"] {
                editor.tags.removeAll { $0.key == tag[0] || $0.key.isEmpty }
                editor.tags.append(.init(key: tag[0], value: tag.count > 1 ? tag[1] : ""))
            }
            if let save = options["--save-tags"] {
                if save.first == "theirs", let theirs = editor.theirs { editor.show(theirs) } else if await editor.save(overTheirs: save.first == "mine") { browser.dialog = nil }
            }
        }
        let transfers = browser.app.transfers
        if options["--failures"] != nil, let failed = transfers.items.last(where: { !$0.failures.isEmpty }) { browser.dialog = .failures(failed) }
        if options["--retry"] != nil, let failed = transfers.items.last(where: { $0.state == .failed }) { transfers.retry(failed) }
        if options["--cancel"] != nil { transfers.items.filter(\.isActive).forEach(transfers.cancel) }
    }

    private static func perform(_ options: Options, _ browser: BrowserModel, _ openSettings: OpenSettingsAction) async {
        NSApp.appearance = NSAppearance(named: options["--dark"] == nil ? .aqua : .darkAqua)
        (browser.showsInspector, browser.showsLog) = (options["--panels"] != nil, options["--panels"] != nil)
        if let style = options["--style"]?.first.flatMap(ViewStyle.init) { browser.style = style }
        if let show = options["--show"], let connection = show.first {
            browser.open(connection)
            if show.count > 1 { browser.go(to: show[1], prefix: show.count > 2 ? show[2] : "") }
        }
        func settle() async { while browser.isLoading, !browser.showsPlaceholders { try? await Task.sleep(for: .milliseconds(20)) } }
        await settle()
        if options["--accept"] != nil, case .failed(let error) = browser.phase, let problem = error as? CertificateProblem { browser.accept(problem, always: true) }
        if let filter = options["--filter"]?.first { browser.filter = filter }
        if let keys = options["--select"] { browser.selection = Set(keys) }
        if let pick = options["--pick"], let level = pick.first.flatMap(Int.init) { browser.select(Set(pick.dropFirst()), in: browser.columns[level]) }
        if options["--up"] != nil { browser.goUp() }
        if let level = options["--focus"]?.first.flatMap(Int.init) { browser.focusRequest = browser.columns[level].id }
        if options["--focus"] != nil { try? await Task.sleep(for: .milliseconds(300)) }
        if let folder = options["--download"]?.first, let chosen = browser.chosen() { browser.app.transfers.download(chosen, to: URL(filePath: folder)) }
        await change(options, browser)
        if options["--end"] != nil {
            func scrollToEnd(_ view: NSView?) {
                if let table = view as? NSTableView, table.numberOfRows > 0, table.style != .sourceList { table.scrollRowToVisible(table.numberOfRows - 1) }
                if let grid = view as? NSCollectionView { grid.scrollToVisible(NSRect(x: grid.bounds.maxX - 1, y: grid.bounds.maxY - 1, width: 1, height: 1)) }
                view?.subviews.forEach(scrollToEnd)
            }
            // Scrolling to the end again and again loads every page, as a user would.
            for _ in 0..<400 where browser.hasMore {
                for window in NSApp.windows { scrollToEnd(window.contentView) }
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
        if options["--more"] != nil { browser.loadMore() }
        if options["--preview"] != nil { browser.preview() }
        if options["--keep"] == nil { browser.sheet = options["--sheet"]?.first.flatMap(BrowserModel.Sheet.init) }
        if let tab = options["--settings"]?.first {
            browser.app.settingsTab = ["connections": .connections, "clusters": .clusters, "finder": .finder, "assistants": .assistants][tab] ?? .general
            browser.app.editedConnection = browser.connectionID
            openSettings()
        }
        if let state = options["--assistants"]?.first { browser.app.changeAssistants { $0.isOn = state == "on" } }
        if options["--expand"] != nil {
            // Presses the real arrows, as a click does.
            func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] { ((view as? V).map { [$0] } ?? []) + (view?.subviews ?? []).flatMap { views(type, in: $0) } }
            func lists() -> [NSOutlineView] { NSApp.windows.flatMap { views(NSOutlineView.self, in: $0.contentView) }.filter { $0.style != .sourceList } }
            for _ in 0..<2 {
                try? await Task.sleep(for: .seconds(1))
                for list in lists() {
                    list.scrollRowToVisible(list.numberOfRows - 1)
                    list.layoutSubtreeIfNeeded()
                    for arrow in views(NSButton.self, in: list) where arrow.identifier == NSOutlineView.disclosureButtonIdentifier && arrow.state == .off { arrow.performClick(nil) }
                }
            }
        }
        if let contexts = options["--contexts"] {
            try? await Task.sleep(for: .milliseconds(400))
            if let folder = options["--folder"]?.first { adding?.pick(folder) }
            while adding?.isSearching == true { try? await Task.sleep(for: .milliseconds(50)) }
            adding?.choose(contexts)
            if options["--connect"] != nil { adding?.connect() }
        }
        if let choices = options["--choose"] { adding?.search?.chosen = Set(choices) }
        if options["--allow"] != nil, let session = adding?.search?.session {
            if case .certificate(let problem) = session.phase { session.accept(problem, always: true) } else { session.allowCommand() }
        }
        if options["--add"] != nil, let search = adding?.search, let first = await search.add(), adding?.next(added: first) == false {
            browser.sheet = nil
            browser.open(first)
        }
        if options["--save-cluster"] != nil, let search = adding?.search { search.saveCluster() }
        if let name = options["--rename"]?.first, let cluster = browser.app.clusters.first { try? browser.app.rename(cluster, to: name) }
        if let keep = options["--remove"]?.first, let cluster = browser.app.clusters.first { try? browser.app.remove(cluster, keepingConnections: keep == "keep") }
        if options["--spoil"] != nil, var connection = browser.connection {
            connection.accessKey = "wrong"
            try? browser.app.save(connection)
        }
        // Quitting waits in a nested run loop, which must not start inside a main queue task.
        if options["--quit"] != nil { NSApp.perform(#selector(NSApplication.terminate), with: nil, afterDelay: 0) }
        if let key = options["--key"], let code = key.first.flatMap(UInt16.init) {
            let window = NSApp.windows.first { $0 is NSPanel && $0.isVisible && $0.title != "" } ?? NSApp.windows.first { $0.isSheet && $0.isVisible } ?? NSApp.mainWindow ?? NSApp.windows.first { $0.isVisible }
            let characters = [49: " ", 53: "\u{1b}", 36: "\r", 125: "\u{F701}", 126: "\u{F700}", 123: "\u{F702}", 124: "\u{F703}"][Int(code)] ?? key.last ?? ""
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: key.contains("command") ? .command : [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window?.windowNumber ?? 0, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                                isARepeat: false, keyCode: code) { NSApp.sendEvent(event) }
            }
        }
    }
}
#endif
