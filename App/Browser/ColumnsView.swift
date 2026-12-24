import S3Core
import SwiftUI

/// Folders side by side, as in Finder. The last column can be the reason why there is nothing to list,
/// or the details of the selected object.
struct ColumnsView<StateContent: View>: View {
    @Environment(AppModel.self) private var app
    let browser: BrowserModel
    let showsState: Bool
    @ViewBuilder let state: StateContent
    @AppStorage("columnWidth") private var width = 240.0
    @State private var startWidth: Double?

    private var tables: [Listing] { showsState ? browser.ancestors : browser.columns }
    private var showsDetails: Bool { !showsState && !browser.showsInspector && browser.selection.count == 1 && browser.selectedObjects.count == 1 }

    var body: some View {
        GeometryReader { space in
            ScrollViewReader { scroll in
                ScrollView(.horizontal) {
                    HStack(spacing: 0) {
                        ForEach(tables) { listing in
                            column(listing).frame(width: width)
                            edge
                        }
                        if showsState { state.frame(width: rest(space.size.width)) }
                        if showsDetails { InspectorView(browser: browser, isColumn: true).frame(width: min(420, rest(space.size.width))) }
                        Color.clear.frame(width: 0).id("end")
                    }
                    .frame(height: space.size.height)
                }
                .onChange(of: [tables.count, showsState ? 1 : 0, showsDetails ? 1 : 0], initial: true) {
                    withAnimation(.easeOut(duration: 0.15)) { scroll.scrollTo("end", anchor: .trailing) }
                }
            }
        }
    }

    /// What the columns leave free, but enough to read a message.
    private func rest(_ total: Double) -> Double { max(400, total - Double(tables.count) * (width + 1)) }

    private func column(_ listing: Listing) -> some View {
        VStack(spacing: 0) {
            if !listing.filter.isEmpty, listing !== browser.listing {
                Text("Only “\(listing.filter)”").font(.callout).foregroundStyle(.secondary).lineLimit(1).padding(.vertical, 5)
                Divider()
            }
            ObjectTable(browser: browser, listing: listing, isColumn: true)
            // The open folder has its own messages. These are for the ones before it.
            if listing !== browser.listing, let problem = problem(of: listing), let connection = browser.connection {
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    Text(Explanation(problem, connection: connection).title).foregroundStyle(.secondary)
                    Button("Try again") { if listing.moreProblem == nil { listing.load() } else { listing.retryMore() } }.controlSize(.small)
                }
                .font(.callout).padding(10).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func problem(of listing: Listing) -> (any Error)? {
        if case .failed(let error) = listing.phase { return error }
        return listing.moreProblem
    }

    private var edge: some View {
        Divider().overlay {
            Color.clear.frame(width: 9).contentShape(.rect).pointerStyle(.columnResize)
                .gesture(DragGesture(coordinateSpace: .global).onChanged { drag in
                    let start = startWidth ?? width
                    startWidth = start
                    width = min(max(start + drag.translation.width, 140), 600)
                }.onEnded { _ in startWidth = nil })
        }
        .zIndex(1)
    }
}
