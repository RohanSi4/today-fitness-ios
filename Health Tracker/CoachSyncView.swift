import SwiftUI

struct CoachSyncView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var service: CoachSyncService
    @ObservedObject var store: TodayStore

    @State private var pairingCode = ""
    @State private var errorMessage: String?
    @State private var refreshing = false
    @State private var confirmingDisconnect = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: service.state.symbol)
                            .font(.title2)
                            .foregroundStyle(statusColor)
                            .frame(width: 34)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(service.state.title).font(.headline)
                            Text(statusDetail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Coach connection")
                }

                if service.isConnected {
                    Section {
                        if let last = service.lastSyncedAt {
                            LabeledContent("Last upload", value: last.formatted(date: .abbreviated, time: .shortened))
                        }
                        LabeledContent("Latest weight", value: entryDate(store.latestWeight?.date))
                        LabeledContent("Latest lift", value: entryDate(store.workouts.compactMap(\.endedAt).max()))
                        if let problem = archiveProblem {
                            Text(problem).font(.footnote).foregroundStyle(.secondary)
                        }
                        Button(action: syncNow) {
                            Label(refreshing ? "Refreshing…" : "Sync now", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(refreshing || service.state == .syncing)
                    } header: {
                        Text("On this iPhone")
                    } footer: {
                        Text("Today uploads saved changes automatically and retries when you open the app or iOS grants background time. Each upload includes weight, strength and any recovery data you enable.")
                    }

                    RecoverySharingSection()

                    Section {
                        Label("Weight, lift details and shared recovery are encrypted on this iPhone.", systemImage: "lock.shield")
                        Label("The public summary includes lift type, duration, working sets and muscle groups.", systemImage: "chart.bar")
                        Label("Swims, rides and runs reach the coach separately through HealthFit, Zwift and Garmin.", systemImage: "figure.outdoor.cycle")
                    } header: {
                        Text("What syncs")
                    }
                    .font(.subheadline)

                    Section {
                        Button("Disconnect", role: .destructive) { confirmingDisconnect = true }
                            .confirmationDialog("Disconnect the coach?", isPresented: $confirmingDisconnect) {
                                Button("Disconnect", role: .destructive) { service.disconnect() }
                            } message: {
                                Text("Your history stays on this phone. You’ll need a connection code to resume uploads.")
                            }
                    }
                } else {
                    Section {
                        SecureField("Paste connection code", text: $pairingCode)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.footnote.monospaced())

                        if let errorMessage {
                            Text(errorMessage).foregroundStyle(.red)
                        }

                        Button("Connect to coach") {
                            connect()
                        }
                        .disabled(pairingCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    } header: {
                        Text("Pairing")
                    } footer: {
                        Text("Generate a code from the private coach repo. Today stores the key in this phone’s Keychain and encrypts weight and strength before uploading. The fitness page receives a summary of each lift.")
                    }
                }
            }
            .navigationTitle("Coach sync")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func entryDate(_ date: Date?) -> String {
        date?.formatted(date: .abbreviated, time: .omitted) ?? "None"
    }

    private var archiveProblem: String? {
        if !store.hasReliableData || store.hasUnsavedChanges {
            return "Sync paused until Today can read and save your history. Unlock your phone and try again."
        }
        return store.canUploadArchive ? nil : "Your first saved weight or lift will start uploads."
    }

    private var statusColor: Color {
        switch service.state {
        case .synced: .green
        case .failed: .orange
        default: TodayPalette.accent
        }
    }

    private var statusDetail: String {
        switch service.state {
        case .notConnected:
            "Pair once to keep the coach current."
        case .ready:
            "There are changes waiting to upload."
        case .syncing:
            "Encrypting and sending the latest snapshot."
        case .synced:
            "The server accepted the encrypted history."
        case .failed(let message):
            message
        }
    }

    private func connect() {
        do {
            try service.connect(pairingCode: pairingCode)
            pairingCode = ""
            errorMessage = nil
            syncNow()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func syncNow() {
        refreshing = true
        Task {
            defer { refreshing = false }
            await CoachRefresh.perform(store: store, service: service, force: true)
        }
    }
}
