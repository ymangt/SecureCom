import SwiftUI

#if DEBUG || SC_DEVELOPER_UI
struct RecentCallActivity: View {
    let trace: CallTrace
    let openFullTrace: () -> Void

    var body: some View {
        Section {
            Button(action: openFullTrace) {
                HStack {
                    Image(systemName: "list.bullet.rectangle").accessibilityHidden(true)
                    Text("Full Trace").fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityHint("Shows all available events for this session.")
            .accessibilityIdentifier("full-trace")
            if trace.recentEntries.isEmpty {
                Text("Call activity will appear here.")
                    .font(.subheadline)
                    .foregroundStyle(.primary.opacity(0.78))
            }
            ForEach(trace.recentEntries) { entry in
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.source.rawValue)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary.opacity(0.78))
                    Text(entry.detail).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        } header: {
            Text("Recent Activity").foregroundStyle(Color.primary)
        }
    }
}

struct FullCallTrace: View {
    let trace: CallTrace
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let fingerprint = trace.fingerprint {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("ML-DSA-65 fingerprint").font(.caption)
                            Text(fingerprint).font(.footnote.monospaced())
                        }
                        .textSelection(.enabled)
                        .privacySensitive()
                        .accessibilityElement(children: .combine)
                    }
                    Button("Clear Trace", role: .destructive, action: trace.clear)
                        .accessibilityHint("Clears this view’s history. Saved logs are kept.")
                        .disabled(trace.entries.isEmpty)
                }
                Section {
                    if trace.entries.isEmpty {
                        Text("Call activity will appear here.")
                            .foregroundStyle(.primary.opacity(0.78))
                    }
                    ForEach(trace.entries) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(entry.timestamp, format: .dateTime.hour().minute().second()) · \(entry.source.rawValue)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.primary.opacity(0.78))
                            Text(entry.detail).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .navigationTitle(Diagnostics.current?.finished == false ? "Trace · log active" : "Debug Trace")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
#endif
