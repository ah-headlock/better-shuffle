import AuthenticationServices
import SwiftUI
import UIKit

struct ContentView: View {
    @Environment(ShuffleController.self) private var controller

    var body: some View {
        if !controller.isConfigured {
            SetupView()
        } else if !controller.authorized {
            ConnectView()
        } else {
            HomeView()
        }
    }
}

/// First run: create a Spotify developer app and paste its Client ID.
/// Each user brings their own Client ID, which keeps the app clear of
/// Spotify's 5-users-per-app limit if it's ever shared.
struct SetupView: View {
    @Environment(ShuffleController.self) private var controller
    @State private var clientID = ""
    @State private var copied = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Better Shuffle talks to Spotify through a small developer app that you own. It's free and takes about five minutes. You need Spotify Premium.")
                }

                Section {
                    Link(destination: URL(string: "https://developer.spotify.com/dashboard")!) {
                        Label("Open the Spotify Developer Dashboard", systemImage: "safari")
                    }
                    Text("Log in, tap **Create app**, and give it any name, e.g. \"Better Shuffle\".")
                } header: {
                    Text("1. Create a Spotify app")
                }

                Section {
                    Text("Add this as the **Redirect URI**, exactly as shown:")
                    HStack {
                        Text(SpotifyClient.redirectURI)
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                        Spacer()
                        Button(copied ? "Copied" : "Copy") {
                            UIPasteboard.general.string = SpotifyClient.redirectURI
                            copied = true
                        }
                        .buttonStyle(.bordered)
                    }
                    Text("Tick **Web API**, agree to the terms and save.")
                } header: {
                    Text("2. Set it up")
                }

                Section {
                    TextField("Client ID", text: $clientID)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Continue") { controller.setClientID(clientID) }
                        .disabled(clientID.trimmingCharacters(in: .whitespacesAndNewlines).count < 20)
                } header: {
                    Text("3. Paste the Client ID")
                } footer: {
                    Text("It's on your app's Settings page. You don't need the client secret.")
                }
            }
            .navigationTitle("Better Shuffle")
        }
    }
}

struct ConnectView: View {
    @Environment(ShuffleController.self) private var controller
    @Environment(\.webAuthenticationSession) private var webAuth
    @State private var working = false

    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "shuffle.circle.fill")
                .font(.system(size: 80))
                .foregroundStyle(.green)
            Text("Connect Spotify").font(.title2.bold())
            Text("Better Shuffle reads your playlists and listening history and writes a shuffled copy of the playlists you choose.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button {
                Task { await connect() }
            } label: {
                Label("Connect Spotify", systemImage: "link")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(.green)
            .disabled(working)

            if let err = controller.lastError {
                Text(err).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
            }
            Spacer()
            Button("Use a different Client ID") { controller.setClientID("") }
                .font(.footnote)
        }
        .padding(32)
    }

    private func connect() async {
        working = true
        defer { working = false }
        let pending = controller.beginAuthorization()
        do {
            let callback = try await webAuth.authenticate(using: pending.url,
                                                          callbackURLScheme: SpotifyClient.callbackScheme)
            await controller.completeAuthorization(callback: callback, pending: pending)
        } catch {
            if (error as? ASWebAuthenticationSessionError)?.code != .canceledLogin {
                controller.lastError = error.localizedDescription
            }
        }
    }
}
