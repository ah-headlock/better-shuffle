import SwiftUI

struct SettingsView: View {
    @Environment(ShuffleController.self) private var controller
    @Environment(\.dismiss) private var dismiss
    @State private var s = ShuffleSettings()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Stepper("Same artist: \(s.artistGap) songs apart", value: $s.artistGap, in: 0...10)
                    Stepper("Same album: \(s.albumGap) songs apart", value: $s.albumGap, in: 0...10)
                } header: {
                    Text("Spacing")
                } footer: {
                    Text("An artist who makes up a big share of the playlist gets a slightly smaller gap so they're spread through it rather than piled up at the end.")
                }

                Section {
                    sliderRow("New songs", value: $s.weights.freshBoost, range: 1...6, step: 0.5,
                              format: "%.1f×", help: "How much sooner songs added in the last \(Int(s.weights.freshDays)) days come up.")
                    sliderRow("Not heard in a while", value: $s.weights.stalenessBoost, range: 0...3, step: 0.25,
                              format: "+%.2f", help: "Extra pull for songs you haven't heard in about six months.")
                    sliderRow("Skip penalty", value: $s.weights.skipPenalty, range: 0...2, step: 0.1,
                              format: "%.1f", help: "How hard each skip pushes a song back.")
                    Stepper(value: $s.buryAfterNetSkips, in: 0...10) {
                        Text(s.buryAfterNetSkips == 0 ? "Never bury skipped songs" : "Bury after \(s.buryAfterNetSkips) net skips")
                    }
                } header: {
                    Text("Leaning")
                } footer: {
                    Text("A full listen cancels out half a skip.")
                }

                Section {
                    Stepper("Length: \(s.maxTracks) songs", value: $s.maxTracks, in: 100...2000, step: 100)
                    Toggle("Keep the song I stopped on at #1", isOn: $s.resumeAnchor)
                    Stepper("Wait \(s.quietMinutes) min after listening", value: $s.quietMinutes, in: 0...120, step: 5)
                } header: {
                    Text("Playlist")
                } footer: {
                    Text("The wait stops it reshuffling under you during a short stop. The car trigger ignores it, since you've definitely stopped.")
                }

                Section {
                    Button("Reset to defaults") { s = ShuffleSettings() }
                }

                Section {
                    Button("Disconnect Spotify", role: .destructive) {
                        controller.signOut()
                        dismiss()
                    }
                    Button("Use a different Client ID") {
                        controller.setClientID("")
                        dismiss()
                    }
                } header: {
                    Text("Account")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        controller.updateSettings(s)
                        dismiss()
                    }
                }
            }
            .onAppear { s = controller.data.settings }
        }
    }

    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>,
                           step: Double, format: String, help: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: format, value.wrappedValue)).foregroundStyle(.secondary).monospacedDigit()
            }
            Slider(value: value, in: range, step: step)
            Text(help).font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct CarSetupView: View {
    var body: some View {
        List {
            Section {
                Text("When you get out of the car, iOS runs Better Shuffle in the background. It records the drive, works out what you skipped and reshuffles, so the next drive starts with songs you haven't heard.")
            }
            Section {
                step(1, "Open the **Shortcuts** app and go to **Automation**.")
                step(2, "Tap **+**, then choose **CarPlay** (or **Bluetooth** and pick your car).")
                step(3, "Choose **Disconnects**, and set it to **Run Immediately**. Turn off **Notify When Run** if you don't want a banner.")
                step(4, "Tap **Next**, then **New Blank Automation** → **Add Action**.")
                step(5, "Search for **Better Shuffle** and choose **Reshuffle Playlists**. Tap **Done**.")
            } header: {
                Text("Set up once")
            }
            Section {
                Link(destination: URL(string: "shortcuts://")!) {
                    Label("Open Shortcuts", systemImage: "arrow.up.forward.app")
                }
            } footer: {
                Text("Use \"disconnects\", not \"connects\": Spotify starts playing the moment the car connects, which is too late to reshuffle.")
            }
        }
        .navigationTitle("Car trigger")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func step(_ n: Int, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(n)")
                .font(.footnote.bold())
                .frame(width: 22, height: 22)
                .background(Circle().fill(Color.green.opacity(0.2)))
            Text(text)
        }
        .padding(.vertical, 2)
    }
}
