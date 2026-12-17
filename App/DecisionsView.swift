import AntispamCore
import SwiftUI

struct DecisionsView: View {
    private enum Source: String, CaseIterable {
        case newMail = "New mail"
        case junk = "Junk review"
    }

    let settings: SharedSettings

    @State private var source = Source.newMail
    @State private var records: [DecisionRecord] = []

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("Recent decisions").font(.headline)
                Picker("Recent decisions", selection: $source) {
                    ForEach(Source.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            Table(records) {
                TableColumn("Time") { Text($0.date, format: .dateTime.day().month().hour().minute()).foregroundStyle(Self.tint($0.outcome)) }
                    .width(110)
                TableColumn("From") { Text($0.from).foregroundStyle(Self.tint($0.outcome)) }
                TableColumn("Subject") { Text($0.subject).foregroundStyle(Self.tint($0.outcome)) }
                TableColumn("Result") { Text(Self.describe($0.outcome)).foregroundStyle(Self.tint($0.outcome)) }
            }
        }
        .padding()
        .task(id: source) {
            // The Mail extension and the junk review record decisions in the background; poll to show new rows.
            while !Task.isCancelled {
                records = switch source {
                case .newMail: await DecisionLog(fileURL: settings.decisionLogURL).records()
                case .junk: (try? await JunkLedger(fileURL: settings.junkLedgerURL).newestFirst()) ?? []
                }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private static func tint(_ outcome: DecisionRecord.Outcome) -> Color {
        switch outcome {
        case .failed: .red
        case .classified(_, .moveToJunk): .purple
        case .classified(_, .highlight): .yellow
        case .classified(_, .flagPromo): .blue
        case .classified(_, .suggestInbox), .classified(_, .movingToInbox), .classified(_, .moveToInbox): .green
        case .classified(_, .keepInJunk), .classified(_, .none): .primary
        }
    }

    private static func describe(_ outcome: DecisionRecord.Outcome) -> String {
        switch outcome {
        case let .classified(classification, action):
            "\(classification.category.rawValue) \(classification.confidence.formatted(.number.precision(.fractionLength(2)))) → \(action.rawValue)"
        case let .failed(reason):
            "error: \(reason)"
        }
    }
}
