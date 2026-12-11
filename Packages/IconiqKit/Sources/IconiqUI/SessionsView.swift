import SwiftUI
import IconiqCore

struct SessionsView: View {
    var app: any AppControlling
    var onClose: () -> Void
    var onOpen: (UUID) -> Void

    @State private var deleteCandidate: SessionMeta? = nil
    @State private var showDeleteConfirm = false

    var body: some View {
        ZStack {
            IQ.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                TopBarView(leftSystem: nil, leftLabel: nil, onLeft: nil,
                           title: "Sessions", rightSystem: "xmark", rightLabel: "Close", onRight: onClose)
                if app.isLoading {
                    VStack(spacing: 12) {
                        ProgressView().tint(IQ.orange)
                        Text("Loading sessions…").font(IQ.bodyBold).foregroundStyle(IQ.muted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if app.loadError != nil {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("The list could not be loaded.").font(IQ.bodyBold).foregroundStyle(IQ.softInk)
                        Text("Your recordings are safe. Tap Retry to load the list again.").font(IQ.caption).foregroundStyle(IQ.muted)
                        Button("Retry") { Task { await app.refresh() } }
                            .font(IQ.captionBold).padding(.horizontal, 14).padding(.vertical, 9)
                            .background(IQ.orange, in: Capsule()).foregroundStyle(IQ.orangeDark)
                    }
                    .padding(16)
                    .background(IQ.raised, in: RoundedRectangle(cornerRadius: IQ.radiusCard, style: .continuous))
                    .padding(18)
                    Spacer()
                } else if app.sessions.isEmpty {
                    VStack(spacing: 10) {
                        Text("No sessions yet").font(IQ.sheetTitle).foregroundStyle(IQ.cream)
                        Text("Tap Start on the home screen and your first lecture will appear here.")
                            .font(IQ.body).foregroundStyle(IQ.muted).multilineTextAlignment(.center)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityElement(children: .combine)
                } else {
                    List {
                        ForEach(SessionGrouping.sections(sessions: app.sessions), id: \.title) { section in
                            Section {
                                ForEach(section.items) { meta in
                                    Button { onOpen(meta.id) } label: {
                                        IQRow {
                                            IQRowText(title: meta.title, message: metaLine(meta))
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    .listRowBackground(Color.clear)
                                    .listRowSeparator(.hidden)
                                    .swipeActions(edge: .trailing) {
                                        Button(role: .destructive) {
                                            deleteCandidate = meta; showDeleteConfirm = true
                                        } label: { Label("Delete", systemImage: "trash") }
                                    }
                                    .accessibilityLabel("\(meta.title), \(metaLine(meta))")
                                }
                            } header: {
                                Text(section.title).font(IQ.captionBold).foregroundStyle(IQ.muted).textCase(nil)
                            }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .background(IQ.bg)
                }
            }
        }
        .confirmationDialog("Delete this session?", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let candidate = deleteCandidate { Task { await app.delete(candidate.id) } }
                deleteCandidate = nil
            }
            Button("Cancel", role: .cancel) { deleteCandidate = nil }
        } message: {
            Text("The transcript and notes on this phone will be deleted. Synced copies are not deleted.")
        }
        .task { if app.sessions.isEmpty && !app.isLoading { await app.refresh() } }
    }

    private func metaLine(_ meta: SessionMeta) -> String {
        var parts = [IQFormat.durationWords(meta.duration)]
        if let slot = meta.focusedSlot {
            parts.append(meta.speakers.first { $0.slot == slot }?.displayName ?? "Speaker \(slot + 1)")
        } else {
            parts.append("everyone")
        }
        if app.syncedSessions.contains(meta.id) { parts.append("synced") }
        else {
            switch meta.phase {
            case .needsNotes: parts.append("notes not finished")
            case .needsMedia: parts.append("making video")
            case .recording: parts.append("recording")
            case .ready: break
            }
        }
        return parts.joined(separator: " · ")
    }
}
