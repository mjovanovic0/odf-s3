import FinderCore
import S3Core
import SwiftUI

struct MainWindow: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openSettings) private var openSettings
    @State private var browser: BrowserModel

    init(app: AppModel) { _browser = State(initialValue: BrowserModel(app: app)) }

    var body: some View {
        VStack(spacing: 0) {
            NavigationSplitView {
                Sidebar(browser: browser)
                    .navigationSplitViewColumnWidth(min: 170, ideal: 220, max: 360)
            } detail: {
                BrowserView(browser: browser)
                    .inspector(isPresented: $browser.showsInspector) {
                        InspectorView(browser: browser).patternFly().frame(maxWidth: .infinity, maxHeight: .infinity)
                            .glassCard().padding(.trailing, 12).padding(.leading, 6).padding(.top, 4).padding(.bottom, 12)
                            .background(Felt())
                            .inspectorColumnWidth(min: 220, ideal: 280, max: 480)
                    }
            }
            if browser.showsLog {
                RequestLogView().patternFly().glassCard().padding([.horizontal, .bottom], 12).frame(height: 212).background(Felt())
            }
        }
        .frame(minWidth: 760, minHeight: 440)
        .feltWindow()
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .background(DividerHider())
        // Without the button style, which would draw a second outline in the glass of the toolbar.
        .font(.body).tint(Color(nsColor: PF.brand))
        .focusedSceneValue(\.browser, browser)
        .sheet(item: $browser.sheet) { sheet in
            switch sheet {
            case .newConnection: ConnectionSheet { browser.open($0) }
            case .addCluster: AddClusterSheet(app: app, newConnection: { browser.sheet = .newConnection }) { browser.open($0) }
            case .refreshKeys: if let connection = browser.connection, let cluster = app.source(of: connection) { RefreshKeysSheet(connection: connection, cluster: cluster, app: app) }
            case .openBucket: NameSheet(title: "Open bucket by name", label: "Bucket", hint: "It stays in the list for this connection.") { browser.openBucket(named: $0) }
            case .openObject:
                NameSheet(title: "Open object by key", label: "Key", hint: "The full key, for example releases/2026/manifest.json.") {
                    if let location = browser.location($0) { PreviewPanel.shared.show(location, in: browser) }
                }
            }
        }
        .background {
            // A view can have one sheet only.
            Color.clear.sheet(item: $browser.dialog) { dialog in
                switch dialog {
                case .overwrite(let question): OverwriteSheet(question: question)
                case .delete(let question): DeleteSheet(question: question)
                case .tags(let editor): TagSheet(editor: editor)
                case .failures(let transfer): FailuresSheet(transfer: transfer)
                }
            }
        }
        .onChange(of: app.transfers.lastChange) { if let change = app.transfers.lastChange { browser.contentsChanged(change) } }
        .onChange(of: app.follows.lastChange) { if let change = app.follows.lastChange { browser.contentsChanged(change) } }
        // A link from Finder uses a window that is open.
        .handlesExternalEvents(preferring: ["show"], allowing: ["show"])
        .onOpenURL { if let link = AppLink($0) { browser.show(link) } }
        .onChange(of: browser.connection) { old, _ in browser.connectionsChanged(from: old) }
        .task {
            guard browser.connectionID == nil else { return }
            #if DEBUG
            if DemoScript.run(browser, openSettings: openSettings) { return }
            #endif
            // A link can arrive first.
            if let first = app.groups.first?.connections.first { browser.open(first.id) }
        }
    }
}

struct Sidebar: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openSettings) private var openSettings
    let browser: BrowserModel

    var body: some View {
        VStack(spacing: 0) {
            // The first cluster is level with the path of the page, and its first connection with the title.
            list.padding(.top, 14.5)
            Divider()
            addMenu
        }
        .glassCard()
        .padding(.leading, 12).padding(.trailing, 6).padding(.top, 4).padding(.bottom, 12)
        .background(Felt())
    }

    private var list: some View {
        List(selection: Binding(get: { browser.connectionID }, set: { if let id = $0, id != browser.connectionID { browser.open(id) } })) {
            ForEach(app.groups, id: \.name) { group in
                Section {
                    ForEach(group.connections) { connection in
                        HStack(spacing: 8) {
                            ResourceBadge(isBucket: connection.bucket != nil, size: 9)
                            Text(connection.name).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                            if app.usesAcceptedCertificate(connection) {
                                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                                    .help("Uses a certificate you accepted, not one this Mac trusts")
                                    .accessibilityLabel("Uses an accepted certificate")
                            }
                        }
                        .help("\(connection.bucket.map { "One bucket: \($0)" } ?? "All buckets these keys can open")\n\(connection.endpoint.absoluteString)")
                        .contextMenu {
                            Button("Edit connection") { edit(connection.id) }
                            if let cluster = app.source(of: connection) {
                                Button("Refresh keys from \(cluster.name)") {
                                    browser.open(connection.id)
                                    browser.sheet = .refreshKeys
                                }
                            }
                        }
                    }
                } header: { Text(group.name).font(.custom("RedHatText-SemiBold", size: 11.5)).foregroundStyle(Color(nsColor: PF.subtle)).padding(.bottom, 9.5) }
            }
        }
        .scrollContentBackground(.hidden)
    }

    private var addMenu: some View {
        HStack {
            Menu {
                Button("Add OpenShift cluster") { browser.sheet = .addCluster }
                Button("New S3 connection") { browser.sheet = .newConnection }
                Divider()
                Button("Manage connections") { edit(browser.connectionID) }
            } label: { Label("Add", systemImage: "plus").labelStyle(.iconOnly) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("Add a connection")
            Spacer()
        }
        .padding(.horizontal, 12).frame(height: PF.barHeight)
    }

    private func edit(_ id: S3Connection.ID?) {
        app.settingsTab = .connections
        app.editedConnection = id
        openSettings()
    }
}

struct BrowserView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openURL) private var openURL
    @Bindable var browser: BrowserModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let connection = browser.connection {
                PageHeader(browser: browser, connection: connection)
                if browser.bucket != nil {
                    HStack {
                        PageTabs(browser: browser)
                        Spacer()
                        if let follow = browser.followed { FollowLabel(follow: follow) }
                    }
                    .padding(.horizontal, 20)
                }
                Divider()
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay { if browser.isDropTarget, let bucket = browser.bucket { DropArea(prefix: browser.prefix, bucket: bucket, connection: browser.connection) } }
                .dropDestination(for: URL.self) { urls, _ in
                    guard let target = browser.uploadTarget else { return false }
                    browser.upload(urls.filter(\.isFileURL), to: target)
                    return true
                } isTargeted: { browser.isDropTarget = $0 }
            TransferList(browser: browser)
        }
        .patternFly()
        .glassCard()
        .padding(.leading, 6).padding(.trailing, browser.showsInspector ? 6 : 12).padding(.bottom, 12).padding(.top, 4)
        .background(Felt())
        .navigationTitle(browser.connection?.name ?? "ODF S3")
        .navigationSubtitle(browser.connection?.cluster.map { "on \($0)" } ?? "")
        .searchable(text: $browser.filter, placement: .toolbar, prompt: browser.bucket == nil ? "Filter" : "Filter by prefix")
        .toolbar(removing: .title)
        .toolbar {
            ToolbarItemGroup {
                Toggle("Inspector", systemImage: "sidebar.right", isOn: $browser.showsInspector).help("Show or hide the inspector")
                Toggle("Request log", systemImage: "rectangle.bottomthird.inset.filled", isOn: $browser.showsLog).help("Show or hide the request log")
            }
        }
    }

    @ViewBuilder private var content: some View {
        if let connection = browser.connection {
            if browser.page == .overview, let bucket = browser.bucket {
                OverviewView(browser: browser, model: app.scan(of: bucket, connection))
            } else if browser.page == .versions, let bucket = browser.bucket {
                VersionsView(browser: browser, connection: connection, bucket: bucket, prefix: browser.prefix)
            } else if browser.style == .columns, !browser.ancestors.isEmpty || !showsState {
                list(connection)
            } else if showsState {
                state(connection)
            } else {
                list(connection)
            }
        } else if let problem = app.storeProblem {
            StateView(title: "Cannot read the saved connections", text: problem) { EmptyView() }
        } else if app.connections.isEmpty {
            StateView(title: "Connect to your first S3 server", text: "Use a kubeconfig to find the buckets on an OpenShift cluster, or enter the details of any S3 server.", symbol: "externaldrive.connected.to.line.below") {
                Button("Add OpenShift cluster") { browser.sheet = .addCluster }.keyboardShortcut(.defaultAction)
                Button("New S3 connection") { browser.sheet = .newConnection }
            }
        } else {
            StateView(title: "No connection selected", text: "Choose one in the sidebar.") { EmptyView() }
        }
    }

    /// There are no rows to show, but a reason why.
    private var showsState: Bool {
        if browser.showsPlaceholders { return true }
        return switch browser.phase {
        case .failed: true
        case .loaded: browser.rows.isEmpty && !browser.hasMore
        default: false
        }
    }

    @ViewBuilder private func state(_ connection: S3Connection) -> some View {
        if browser.showsPlaceholders, let since = browser.listing.loadingSince {
            LoadingView(since: since, what: browser.bucket == nil ? "buckets" : "objects", server: connection.cluster ?? connection.host) { browser.cancelLoading() }
        } else if case .failed(let error) = browser.phase {
            if let problem = error as? CertificateProblem {
                CertificateView(problem) { browser.cancelLoading() } accept: { browser.accept($0, always: $1) }
            } else {
                ErrorView(error, connection: connection, cluster: app.source(of: connection)?.name) { perform($0, connection) }
            }
        } else {
            empty(connection)
        }
    }

    private func list(_ connection: S3Connection) -> some View {
        VStack(spacing: 0) {
            if browser.columns[0].showsOnlyOpenedBuckets {
                PFAlert(status: .info, text: "These keys cannot list buckets. The list shows the buckets that you opened by name.") {
                    Button("Open bucket by name") { browser.sheet = .openBucket }
                }
                .padding(.horizontal, 20).padding(.vertical, 10)
            }
            switch browser.style {
            case .icons: ObjectGrid(browser: browser, listing: browser.listing)
            case .list: ObjectTable(browser: browser, listing: browser.listing)
            case .columns: ColumnsView(browser: browser, showsState: showsState) { state(connection) }
            case .gallery: GalleryView(browser: browser)
            }
            Divider()
            footer.font(.callout).foregroundStyle(.secondary).padding(.horizontal, 20).frame(minHeight: PF.barHeight)
        }
    }

    @ViewBuilder private var footer: some View {
        HStack {
            if let problem = browser.listing.moreProblem, let connection = browser.connection {
                Label("\(counts) shown. The rest did not load: \(Explanation(problem, connection: connection).title)", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red).lineLimit(2).help((problem as? S3Problem)?.report ?? problem.localizedDescription)
                Spacer()
                Button("Try again") { browser.listing.retryMore() }.controlSize(.small)
            } else {
                Text(browser.hasMore ? "First \(counts), more load as you scroll" : counts).monospacedDigit()
                Spacer()
                if browser.selection.count > 1 { Text("\(browser.selection.count.formatted()) selected") }
            }
        }
    }

    private var counts: String {
        var buckets = 0, folders = 0, objects = 0
        for row in browser.rows { switch row.kind { case .bucket: buckets += 1; case .folder: folders += 1; case .object: objects += 1 } }
        func text(_ count: Int, _ word: String) -> String? { count == 0 ? nil : "\(count.formatted()) \(word)\(count == 1 ? "" : "s")" }
        return [text(buckets, "bucket"), text(folders, "folder"), text(objects, "object")].compactMap { $0 }.joined(separator: " and ")
    }

    @ViewBuilder private func empty(_ connection: S3Connection) -> some View {
        if !browser.filter.isEmpty {
            if browser.bucket == nil {
                StateView(title: "No bucket name contains “\(browser.filter)”", text: "If the keys cannot list it, you can open it by name.", symbol: "magnifyingglass") {
                    Button("Clear filter") { browser.filter = "" }
                    Button("Open bucket by name") { browser.sheet = .openBucket }
                }
            } else {
                StateView(title: "No keys start with \(browser.prefix + browser.filter)",
                          text: "It is possible that the bucket has objects with other prefixes. Uppercase and lowercase letters are different.", symbol: "magnifyingglass") {
                    Button("Clear prefix") { browser.filter = "" }
                }
            }
        } else if browser.bucket == nil {
            StateView(title: "No buckets", text: "The server answered, and these keys own no buckets. If you know the name of one they can open, open it directly.") {
                Button("Open bucket by name") { browser.sheet = .openBucket }
            }
        } else if browser.prefix.isEmpty {
            StateView(title: "This bucket is empty", text: "The server answered, and there are no objects in it.", symbol: "cube.transparent") {
                Button("Upload files") { browser.chooseUpload() }.buttonStyle(PFButtonStyle(isPrimary: true))
                reload
            }
        } else {
            StateView(title: "This folder is empty", text: "No objects are stored under \(browser.prefix).", symbol: "folder") { reload }
        }
    }

    private var reload: some View { Button("Reload") { browser.load() } }

    private func perform(_ action: Explanation.Action, _ connection: S3Connection) {
        switch action {
        case .tryAgain: browser.load()
        case .refreshKeys: browser.sheet = .refreshKeys
        case .editConnection:
            app.settingsTab = .connections
            app.editedConnection = connection.id
            openSettings()
        case .openBucket: browser.sheet = .openBucket
        case .openObject: browser.sheet = .openObject
        case .dateSettings: openURL(URL(string: "x-apple.systempreferences:com.apple.Date-Time-Settings.extension")!)
        case .copyDetails: break
        }
    }
}

/// Path, name and actions, as at the top of a page in the OpenShift console.
struct PageHeader: View {
    @Bindable var browser: BrowserModel
    let connection: S3Connection

    private var title: String {
        guard let bucket = browser.bucket else { return connection.name }
        return browser.prefix.split(separator: "/").last.map(String.init) ?? bucket
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Breadcrumbs(browser: browser)
            HStack(spacing: 10) {
                if browser.prefix.isEmpty { ResourceBadge(isBucket: browser.bucket != nil, size: 13) } else { Image(systemName: "folder.fill").foregroundStyle(Color(nsColor: PF.icon)).accessibilityHidden(true) }
                Text(title).font(.custom("RedHatDisplay-SemiBold", size: 22)).lineLimit(1).truncationMode(.middle).textSelection(.enabled).accessibilityAddTraits(.isHeader).layoutPriority(1)
                // The whole server name, or nothing when there is no room.
                ViewThatFits(in: .horizontal) {
                    PFLabel(text: connection.host, symbol: connection.usesTLS ? "lock.fill" : "lock.open", color: Color(nsColor: connection.usesTLS ? PF.success : PF.warning)).fixedSize()
                    Color.clear.frame(width: 0, height: 1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if browser.page == .objects {
                    Picker("View", selection: $browser.style) {
                        ForEach(ViewStyle.allCases) { Image(systemName: $0.symbol).accessibilityLabel($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize().help("Choose how to show the objects")
                    Button("Download") { browser.download() }.disabled(!browser.hasChosenRows).help("Download the selected objects and folders").fixedSize()
                }
                Button("Upload") { browser.chooseUpload() }.buttonStyle(PFButtonStyle(isPrimary: true)).disabled(browser.bucket == nil)
                    .help("Upload files and folders to the open folder").fixedSize()
            }
        }
        .padding(.horizontal, 20).padding(.top, 14).padding(.bottom, browser.bucket == nil ? 14 : 6)
    }
}

struct Breadcrumbs: View {
    let browser: BrowserModel

    private var parts: [(name: String, bucket: String?, prefix: String)] {
        guard let connection = browser.connection else { return [] }
        var parts: [(String, String?, String)] = connection.bucket == nil ? [(connection.name, nil, "")] : []
        guard let bucket = browser.bucket else { return parts }
        parts.append((bucket, bucket, ""))
        var prefix = ""
        for name in browser.prefix.dropLast().split(separator: "/", omittingEmptySubsequences: false) where !browser.prefix.isEmpty {
            prefix += name + "/"
            parts.append((name.isEmpty ? "(no name)" : String(name), bucket, prefix))
        }
        return parts
    }

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 7) {
                Text(browser.connection?.cluster ?? "Other").foregroundStyle(.secondary)
                ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Color(nsColor: PF.icon)).accessibilityHidden(true)
                    if index == parts.count - 1 { Text(part.name) } else {
                        Button {
                            browser.go(to: part.bucket, prefix: part.prefix)
                            if browser.page == .overview { browser.page = .objects }
                        } label: { Text(part.name).foregroundStyle(Color(nsColor: PF.link)) }.buttonStyle(.plain).pointerStyle(.link)
                    }
                }
            }
            .font(.callout)
        }
        .scrollIndicators(.never)
        .defaultScrollAnchor(.trailing, for: .sizeChanges)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityLabel("Path")
    }
}

/// Asks for one name.
struct NameSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String, label: String, hint: String
    let open: (String) -> Void
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.title3.weight(.semibold))
            TextField(label, text: $name).textFieldStyle(.roundedBorder).monospaced()
            Text(hint).font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Open") {
                    dismiss()
                    open(name.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

extension FocusedValues {
    @Entry var browser: BrowserModel?
}
