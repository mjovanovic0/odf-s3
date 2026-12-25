import S3Core
import SwiftUI

struct RequestLogView: View {
    @Environment(AppModel.self) private var app
    @State private var selection: RequestLogEntry.ID?

    private var selected: RequestLogEntry? { app.allRequests.first { $0.id == selection } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Request log").font(.headline)
                Text("Keys and signatures are never shown").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Copy as AWS CLI") { if let selected { Clipboard.copy(selected.awsCLI) } }
                    .disabled(selected == nil)
                    .help("Copies the selected request as a command, without keys")
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            Table(app.allRequests, selection: $selection) {
                TableColumn("Time") { cell($0, $0.date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))) }.width(70)
                TableColumn("From") { entry in
                    PFLabel(text: entry.isFromAssistant ? "Assistant" : "App", color: Color(nsColor: entry.isFromAssistant ? PF.brand : PF.icon))
                }.width(85)
                TableColumn("Connection") { cell($0, $0.connection) }.width(min: 60, ideal: 120)
                TableColumn("Operation") { cell($0, $0.call.operation) }.width(min: 80, ideal: 130)
                TableColumn("Target") { cell($0, [$0.call.bucket, $0.call.target].compactMap { $0 }.joined(separator: "/")) }.width(min: 100, ideal: 380)
                TableColumn("Status") { PFLabel(text: $0.statusText, color: Color(nsColor: $0.isError ? PF.danger : PF.success)) }.width(min: 80, ideal: 150)
                TableColumn("Duration") { entry in
                    cell(entry, "\(Int(entry.duration / .milliseconds(1))) ms").frame(maxWidth: .infinity, alignment: .trailing)
                }.width(70)
            }
            .alternatingRowBackgrounds(.disabled)
            .overlay { if app.allRequests.isEmpty { Text("No requests yet").foregroundStyle(.secondary) } }
        }
        .scrollContentBackground(.hidden)
        .task {
            while !Task.isCancelled {
                app.readAssistantRequests()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func cell(_ entry: RequestLogEntry, _ text: String) -> some View {
        Text(text).font(.custom("RedHatMono-Regular", size: 12)).lineLimit(1).truncationMode(.middle)
            .foregroundStyle(entry.isError ? AnyShapeStyle(.red) : AnyShapeStyle(.primary)).help(text)
    }
}
