import SwiftUI

struct HomeView: View {
    @Environment(ShuffleController.self) private var controller
    @State private var showPicker = false
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if controller.data.sources.isEmpty {
                        Text("Add a playlist to get started.").foregroundStyle(.secondary)
                    }
                    ForEach(controller.data.sources) { src in
                        NavigationLink {
                            SourceDetailView(source: src)
                        } label: {
                            SourceRow(source: src, state: controller.data.state[src.key])
                        }
                    }
                    Button {
                        showPicker = true
                    } label: {
                        Label("Add a playlist", systemImage: "plus")
                    }
                } header: {
                    Text("Shuffled playlists")
                } footer: {
                    Text("In Spotify, play the \"Better Shuffle\" copy with shuffle turned off.")
                }

                Section {
                    Button {
                        Task { await controller.run(force: true, trigger: "Reshuffle now") }
                    } label: {
                        HStack {
                            Label("Reshuffle now", systemImage: "arrow.triangle.2.circlepath")
                            Spacer()
                            if controller.isBusy { ProgressView() }
                        }
                    }
                    .disabled(controller.isBusy || controller.data.sources.isEmpty)

                    if !controller.data.lastRunLog.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(controller.data.lastRunLog.enumerated()), id: \.offset) { item in
                                Text(item.element)
                                    .font(item.offset == 0 ? .footnote.bold() : .footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("Last run")
                }

                Section {
                    NavigationLink {
                        CarSetupView()
                    } label: {
                        Label("Set up the car trigger", systemImage: "car")
                    }
                } footer: {
                    Text("Reshuffles automatically when you get out of the car, so the next drive starts with songs you haven't heard.")
                }
            }
            .navigationTitle("Better Shuffle")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                }
            }
            .refreshable {
                await controller.run(force: false, trigger: "Pulled to refresh")
            }
            .sheet(isPresented: $showPicker) {
                PlaylistPickerView().environment(controller)
            }
            .sheet(isPresented: $showSettings) {
                SettingsView().environment(controller)
            }
        }
    }
}

struct SourceRow: View {
    let source: SourceConfig
    let state: SourceState?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(source.name).font(.headline)
            if let state, let summary = state.lastSummary {
                Text("Round \(state.cycle) · \(summary)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if let size = state.poolSize, size > 0 {
                    ProgressView(value: Double(size - min(size, Self.left(summary))), total: Double(size))
                        .tint(.green)
                }
            } else {
                Text("Not shuffled yet").font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    /// Pulls the "N" out of "N of M still to hear".
    private static func left(_ summary: String) -> Int {
        Int(summary.split(separator: " ").first ?? "") ?? 0
    }
}

struct SourceDetailView: View {
    @Environment(ShuffleController.self) private var controller
    @Environment(\.dismiss) private var dismiss
    let source: SourceConfig
    @State private var confirmReset = false
    @State private var confirmRemove = false
    @State private var stopError: String?

    var body: some View {
        let state = controller.data.state[source.key]
        List {
            Section {
                if let tid = state?.targetID, let url = URL(string: "https://open.spotify.com/playlist/\(tid)") {
                    Link(destination: url) {
                        Label("Open \"\(source.targetName)\" in Spotify", systemImage: "play.circle")
                    }
                } else {
                    Text("The shuffled copy is created the first time it reshuffles.")
                        .foregroundStyle(.secondary)
                }
            }

            if let state {
                Section("Progress") {
                    LabeledContent("Round", value: "\(state.cycle)")
                    if let summary = state.lastSummary { LabeledContent("Status", value: summary) }
                    if let buried = state.buriedCount, buried > 0 {
                        LabeledContent("Buried at the end", value: "\(buried) songs")
                    }
                    if let last = state.builds.last?.builtAt {
                        LabeledContent("Last reshuffled", value: last.formatted(date: .abbreviated, time: .shortened))
                    }
                }
            }

            let skipped = controller.mostSkipped(in: source.key)
            if !skipped.isEmpty {
                Section {
                    ForEach(Array(skipped.enumerated()), id: \.offset) { item in
                        HStack {
                            Text(item.element.name).lineLimit(1)
                            Spacer()
                            Text("\(item.element.skips) skips").foregroundStyle(.secondary).font(.footnote)
                        }
                    }
                } header: {
                    Text("Most skipped")
                } footer: {
                    Text("Songs reaching \(controller.data.settings.buryAfterNetSkips) net skips go to the end. If you never want them, remove them from \"\(source.name)\".")
                }
            }

            Section {
                Button("Start a fresh round") { confirmReset = true }
                Button("Stop shuffling this playlist", role: .destructive) { confirmRemove = true }
                    .disabled(controller.isBusy)
            } footer: {
                Text("When you stop, you can choose to delete the shuffled copy too. Your original playlist is never changed.")
            }
        }
        .navigationTitle(source.name)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Start a fresh round?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Start fresh round") {
                controller.resetCycle(source.key)
                Task { await controller.run(force: true, trigger: "New round") }
            }
        } message: {
            Text("Every song counts as unheard again.")
        }
        .confirmationDialog("Stop shuffling \"\(source.name)\"?", isPresented: $confirmRemove, titleVisibility: .visible) {
            if state?.targetURI != nil {
                Button("Stop and delete the copy", role: .destructive) { stop(deleteCopy: true) }
                Button("Stop but keep the copy") { stop(deleteCopy: false) }
            } else {
                Button("Stop shuffling", role: .destructive) { stop(deleteCopy: false) }
            }
        } message: {
            Text("Its listening progress will be forgotten. Your original playlist isn't touched.")
        }
        .alert("Couldn't stop shuffling", isPresented: Binding(
            get: { stopError != nil }, set: { if !$0 { stopError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(stopError ?? "")
        }
    }

    private func stop(deleteCopy: Bool) {
        Task {
            if let message = await controller.stopShuffling(source.key, deleteCopy: deleteCopy) {
                stopError = message
            } else {
                dismiss()
            }
        }
    }
}

struct PlaylistPickerView: View {
    @Environment(ShuffleController.self) private var controller
    @Environment(\.dismiss) private var dismiss
    @State private var playlists: [PlaylistSummary] = []
    @State private var meID = ""
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if let error {
                    Text(error).foregroundStyle(.red)
                }
                Section {
                    row(title: "Liked Songs", subtitle: nil, source: .liked(), enabled: true)
                }
                Section {
                    if loading {
                        ProgressView()
                    }
                    ForEach(playlists.filter { !isOurCopy($0) }) { p in
                        let mine = p.ownerID == meID || p.collaborative
                        row(title: p.name,
                            subtitle: mine ? nil : "Not yours. Copy its songs into a playlist of your own first.",
                            source: .playlist(id: p.id, name: p.name),
                            enabled: mine)
                    }
                } header: {
                    Text("Your playlists")
                }
            }
            .navigationTitle("Add a playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task { await load() }
        }
    }

    @ViewBuilder
    private func row(title: String, subtitle: String?, source: SourceConfig, enabled: Bool) -> some View {
        let added = controller.data.sources.contains { $0.key == source.key }
        Button {
            controller.addSource(source)
            dismiss()
            Task { await controller.run(force: true, trigger: "Added \(source.name)") }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(enabled ? Color.primary : Color.secondary)
                    if let subtitle {
                        Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if added {
                    Image(systemName: "checkmark").foregroundStyle(.green)
                }
            }
        }
        .disabled(!enabled || added)
    }

    private func isOurCopy(_ p: PlaylistSummary) -> Bool {
        controller.data.state.values.contains { $0.targetID == p.id }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let result = try await controller.myPlaylists()
            playlists = result.playlists
            meID = result.meID
        } catch {
            self.error = error.localizedDescription
        }
    }
}
