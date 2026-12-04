import SwiftUI

#if DEBUG
struct RecentCallActivity: View {
    let trace: CallTrace
    let openFullTrace: () -> Void
    @ScaledMetric(relativeTo: .subheadline) private var rowHeight = 26
    @ScaledMetric(relativeTo: .caption) private var sourceWidth = 62

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Recent Activity")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Full Trace", action: openFullTrace)
                    .font(.subheadline)
                    .padding(.vertical, 6)
            }
            activity
                .frame(maxWidth: .infinity, minHeight: min(rowHeight * 5, 240),
                       maxHeight: min(rowHeight * 5, 240), alignment: .topLeading)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.regularMaterial)
        .overlay(alignment: .top) { Divider() }
    }

    @ViewBuilder
    private var activity: some View {
        if trace.recentEntries.isEmpty {
            Text("Call activity will appear here.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(trace.recentEntries) { entry in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text(entry.source.rawValue)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: sourceWidth, alignment: .leading)
                                Text(entry.detail)
                                    .font(.subheadline)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
                            .accessibilityElement(children: .combine)
                            .id(entry.id)
                        }
                    }
                }
                .onChange(of: trace.recentEntries.last?.id, initial: true) { _, latest in
                    if let latest { proxy.scrollTo(latest, anchor: .bottom) }
                }
            }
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
                    }
                    Button("Clear Trace", action: trace.clear)
                        .disabled(trace.entries.isEmpty)
                }
                Section {
                    if trace.entries.isEmpty {
                        Text("Call activity will appear here.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(trace.entries) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(entry.timestamp, format: .dateTime.hour().minute().second()) · \(entry.source.rawValue)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Text(entry.detail).font(.subheadline)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .navigationTitle("Debug Trace")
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
