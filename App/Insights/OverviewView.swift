import InsightCore
import S3Core
import SwiftUI

/// The tabs below the name of a bucket, as in the OpenShift console.
struct PageTabs: View {
    @Bindable var browser: BrowserModel

    var body: some View {
        HStack(spacing: 22) {
            ForEach(BrowserModel.Page.allCases) { page in
                let isOpen = browser.page == page
                Button { browser.page = page } label: {
                    Text(page.title).font(isOpen ? .headline : .body).foregroundStyle(Color(nsColor: isOpen ? PF.text : PF.subtle)).padding(.vertical, 8)
                        .overlay(alignment: .bottom) { if isOpen { Rectangle().fill(Color(nsColor: PF.brand)).frame(height: 3) } }
                        .contentShape(.rect)
                }
                .buttonStyle(.plain).accessibilityAddTraits(isOpen ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain).accessibilityLabel("Pages of this bucket")
    }
}

/// Size, age and a map of one bucket.
struct OverviewView: View {
    @Environment(AppModel.self) private var app
    let browser: BrowserModel
    let model: ScanModel

    var body: some View {
        switch model.state {
        case .none:
            StateView(title: "Scan \(model.bucket)?", text: "The app must list all objects to show the size. A bucket with 1 million objects needs about 1,000 requests.", symbol: "chart.pie") {
                Button("Scan bucket") { model.start(app) }.buttonStyle(PFButtonStyle(isPrimary: true))
            }
        case .running:
            VStack(spacing: 16) {
                Text("\(counted(model.count, "object")), \(size(model.size)) at this time").font(.title3).monospacedDigit()
                ProgressView().progressViewStyle(.linear).frame(width: 320).accessibilityLabel("Scan of \(model.bucket)")
                Button("Stop") { model.stop() }
            }
        case .failed(let error) where model.scan == nil:
            ErrorView(error, connection: model.connection) { if $0 == .tryAgain { model.start(app) } }
        case .stopped where model.scan == nil:
            StateView(title: "You stopped the scan", text: "The app did not read any objects.") { Button("Scan bucket") { model.start(app) } }
        default:
            if let scan = model.scan { result(scan) }
        }
    }

    private func result(_ scan: BucketScan) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                card("Size", size(scan.size))
                card("Objects", scan.count.formatted())
                card("Newest object", scan.newest.map(age) ?? "None").help(scan.newest?.formatted(date: .long, time: .shortened) ?? "")
                if let count = model.unfinishedUploads {
                    card("Unfinished uploads", count.formatted()).help("Parts of these uploads use space, but no listing shows them.")
                }
            }
            if let note = incomplete { PFAlert(status: .warning, text: note) { EmptyView() } } else if let days = scan.silentDays() {
                PFAlert(status: .warning, text: "No new objects for \(days) days. Before that, this bucket got new objects each day.") { EmptyView() }
            }
            path(scan)
            DiskMap(model: model, scan: scan).frame(minHeight: 160, maxHeight: .infinity)
            HStack {
                Text("Scan of \(model.date.formatted(date: .long, time: .shortened)). The app keeps it until you quit.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Scan again") { model.start(app) }.controlSize(.small)
            }
        }
        .padding(20)
    }

    /// "9 days ago" says more here than "1 week ago".
    private func age(_ date: Date) -> String {
        let days = Int(Date.now.timeIntervalSince(date) / 86400)
        return (2...90).contains(days) ? "\(days) days ago" : date.formatted(.relative(presentation: .numeric))
    }

    private var incomplete: String? {
        switch model.state {
        case .stopped: "You stopped the scan. The numbers are only for the objects that the app read."
        case .failed(let error): "The scan did not finish. \(Explanation.reason(error, connection: model.connection)). The numbers are only for the objects that the app read."
        default: nil
        }
    }

    private func card(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.callout).foregroundStyle(.secondary)
            Text(value).font(.title3).lineLimit(1).minimumScaleFactor(0.7).monospacedDigit()
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: PF.page), in: .rect(cornerRadius: PF.smallRadius))
        .overlay { RoundedRectangle(cornerRadius: PF.smallRadius).strokeBorder(Color(nsColor: PF.border), lineWidth: 1) }
        .accessibilityElement(children: .combine)
    }

    private func path(_ scan: BucketScan) -> some View {
        HStack(spacing: 7) {
            ForEach(0...model.path.count, id: \.self) { level in
                let name = level == 0 ? model.bucket : model.path[level - 1].isEmpty ? "(no name)" : model.path[level - 1]
                if level > 0 { Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Color(nsColor: PF.icon)).accessibilityHidden(true) }
                if level == model.path.count { Text(name).font(.headline) } else {
                    Button { model.path = Array(model.path.prefix(level)) } label: { Text(name).foregroundStyle(Color(nsColor: PF.link)) }.buttonStyle(.plain).pointerStyle(.link)
                }
            }
            if let folder = scan.folder(at: model.path) { Text("\(size(folder.size)) in \(counted(folder.count, "object"))").foregroundStyle(.secondary).monospacedDigit() }
            Spacer()
            Button("Open folder") {
                browser.go(to: model.bucket, prefix: model.path.map { $0 + "/" }.joined())
                browser.page = .objects
            }
            .controlSize(.small)
        }
        .lineLimit(1)
    }
}

/// Larger folders have larger blocks. A click goes into a folder.
private struct DiskMap: View {
    let model: ScanModel, scan: BucketScan
    private static let limit = 24

    private struct Block: Identifiable { var id: Int, name: String, size: Int64, count: Int, folder: String? }

    private var blocks: [Block] {
        var blocks = scan.children(at: model.path).map { Block(id: 0, name: ($0.name.isEmpty ? "(no name)" : $0.name) + "/", size: $0.size, count: $0.count, folder: $0.name) }
        if let own = scan.folder(at: model.path), own.ownCount > 0 {
            blocks += own.largest.map { Block(id: 0, name: $0.key, size: $0.value, count: 1, folder: nil) }
            let rest = own.ownCount - own.largest.count
            if rest > 0 { blocks.append(Block(id: 0, name: counted(rest, own.largest.isEmpty ? "object" : "smaller object"), size: own.ownSize - own.largest.values.reduce(0, +), count: rest, folder: nil)) }
        }
        blocks.sort { ($0.size, $1.name) > ($1.size, $0.name) }
        if blocks.count > Self.limit {
            let rest = blocks[(Self.limit - 1)...]
            blocks = blocks.prefix(Self.limit - 1) + [Block(id: 0, name: counted(rest.count, "smaller item"), size: rest.reduce(0) { $0 + $1.size }, count: rest.reduce(0) { $0 + $1.count }, folder: nil)]
            blocks.sort { $0.size > $1.size }
        }
        return blocks.enumerated().map { index, block in
            var block = block
            block.id = index
            return block
        }
    }

    var body: some View {
        let blocks = blocks, total = max(1, blocks.reduce(0) { $0 + $1.size })
        GeometryReader { area in
            let places = Treemap.layout(blocks.map { Double($0.size) }, in: CGRect(origin: .zero, size: area.size))
            ZStack(alignment: .topLeading) {
                ForEach(blocks) { block in
                    let place = places[block.id].insetBy(dx: 1.5, dy: 1.5)
                    if place.width > 0, place.height > 0, !place.isInfinite {
                        face(block, place, share: Double(block.size) / Double(total)).offset(x: place.minX, y: place.minY)
                    }
                }
            }
        }
        .overlay { if blocks.allSatisfy({ $0.size == 0 }) { Text(blocks.isEmpty ? "This bucket is empty" : "All objects here are empty").foregroundStyle(.secondary) } }
        .accessibilityElement(children: .contain).accessibilityLabel("Map of the folders by size")
    }

    @ViewBuilder private func face(_ block: Block, _ place: CGRect, share: Double) -> some View {
        let text = "\(block.name)\n\(size(block.size)), \(share.formatted(.percent.precision(.fractionLength(0...1))))\n\(counted(block.count, "object"))"
        let label = VStack(alignment: .leading, spacing: 1) {
            if place.width > 54, place.height > 24 { Text(block.name).font(.headline).lineLimit(1).truncationMode(.middle) }
            if place.width > 54, place.height > 44 { Text(size(block.size)).font(.callout).lineLimit(1).monospacedDigit() }
        }
        .foregroundStyle(Color(nsColor: PF.text)).padding(7)
        .frame(width: place.width, height: place.height, alignment: .topLeading)
        .background(Color(nsColor: block.folder == nil ? PF.icon : PF.brand).opacity(0.14 + 0.4 * share.squareRoot()), in: .rect(cornerRadius: PF.smallRadius))
        .contentShape(.rect)
        if let folder = block.folder {
            Button { model.path.append(folder) } label: { label }.buttonStyle(.plain).pointerStyle(.link).help(text).accessibilityLabel(text)
        } else { label.help(text).accessibilityElement().accessibilityLabel(text) }
    }
}
