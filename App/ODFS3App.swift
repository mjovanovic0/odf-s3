import S3Core
import SwiftUI

@main
struct ODFS3App: App {
    @State private var model: AppModel

    init() {
        UserDefaults.standard.register(defaults: [Preference.previewLimit: 20])
        TemporaryFiles.removeAll()
        #if DEBUG
        if let port = DemoScript.port {
            _model = State(initialValue: AppModel(store: DemoStore(port: port)))
            return
        }
        #endif
        let group = Bundle.main.object(forInfoDictionaryKey: "KeychainGroup") as? String ?? ""
        _model = State(initialValue: AppModel(store: ConnectionStore(accessGroup: group)))
    }

    var body: some Scene {
        WindowGroup { MainWindow(app: model).environment(model) }
            .defaultSize(width: 1080, height: 680)
            .commands { BrowserCommands() }
        Settings { SettingsView().environment(model) }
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
            Button("Download…") { browser?.download() }.keyboardShortcut("s", modifiers: [.command, .shift]).disabled(browser?.selectedObjects.isEmpty != false)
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
/// With `--control FILE`, options written to that file are carried out while the app runs.
@MainActor enum DemoScript {
    private static let start = ProcessInfo.processInfo.environment["ODF_S3_DEMO"] ?? ""
    static var port: Int? { Options(start)["--demo"]?.first.flatMap(Int.init) }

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
        if let key = options["--select"]?.first { browser.selection = [key] }
        if let pick = options["--pick"], let level = pick.first.flatMap(Int.init) { browser.select(Set(pick.dropFirst()), in: browser.columns[level]) }
        if options["--up"] != nil { browser.goUp() }
        if let level = options["--focus"]?.first.flatMap(Int.init) { browser.focusRequest = browser.columns[level].id }
        if options["--focus"] != nil { try? await Task.sleep(for: .milliseconds(300)) }
        if let folder = options["--download"]?.first, let connection = browser.connection, let service = try? browser.app.service(connection) {
            for object in browser.selectedObjects {
                guard let location = browser.location(object.key) else { continue }
                browser.app.transfers.download(location, with: service, to: URL(filePath: folder).appending(path: Downloads.fileName(object.key)))
            }
        }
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
            browser.app.settingsTab = ["connections": .connections, "clusters": .clusters][tab] ?? .general
            browser.app.editedConnection = browser.connectionID
            openSettings()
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
        if let key = options["--key"], let code = key.first.flatMap(UInt16.init) {
            let window = NSApp.windows.first { $0 is NSPanel && $0.isVisible && $0.title != "" } ?? NSApp.mainWindow ?? NSApp.windows.first { $0.isVisible }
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
