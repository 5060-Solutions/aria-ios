import AriaKit
import SwiftUI

/// One voicemail: the transcript first, then Play, Call back and Delete.
/// Opening it marks it read.
struct VoicemailDetailView: View {
    let pbx: WatchPBX
    let model: VoicemailModel
    let messageId: String
    var sessionEnded: @MainActor () -> Void = { WatchState.shared.reload() }

    @Environment(\.dismiss) private var dismiss
    @State private var playback: VoicemailPlayback?
    @State private var confirmingDelete = false

    private var message: PbxApiClient.VoicemailMessage? {
        model.messages.first { $0.id == messageId }
    }

    var body: some View {
        TalkOnHost(pbx: pbx) { onCall, _ in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let message {
                        header(message)
                        if let transcript = message.transcription, !transcript.isEmpty {
                            Text(transcript)
                        } else {
                            Text("No transcript").foregroundStyle(.secondary)
                        }
                        playButton
                        if playback?.failed == true {
                            Text("Couldn't play this voicemail.").font(.footnote).foregroundStyle(.red)
                        }
                        if let error = model.error {
                            Text(error).font(.footnote).foregroundStyle(.red)
                        }
                        Button {
                            onCall(message.callerId)
                        } label: {
                            Label("Call back", systemImage: "phone.fill")
                        }
                        .disabled(message.callerId.trimmingCharacters(in: .whitespaces).isEmpty)
                        Button(role: .destructive) {
                            confirmingDelete = true
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Delete this voicemail?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                Task {
                    // Also cancels a download that is still running.
                    playback?.close()
                    if await model.delete(messageId) { dismiss() }
                }
            }
        }
        .task {
            if playback == nil {
                playback = VoicemailPlayback(
                    player: VoicemailPlayer(),
                    download: { [pbx, messageId] in try await pbx.downloadVoicemailAudio(id: messageId) },
                    sessionEnded: sessionEnded)
            }
            await model.open(messageId)
        }
        // Also fires when Talk on is pushed over this screen. Stopping the
        // audio then is intended: a call is starting. Play downloads again.
        .onDisappear { playback?.close() }
    }

    private func header(_ message: PbxApiClient.VoicemailMessage) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(message.callerId.isEmpty ? String(localized: "Unknown") : message.callerId)
                .font(.headline)
            Text(message.createdAt, format: .dateTime.month().day().hour().minute())
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var playButton: some View {
        if playback?.downloading == true {
            ProgressView()
                .accessibilityLabel(Text("Downloading"))
                .frame(maxWidth: .infinity)
        } else {
            Button {
                playback?.toggle()
            } label: {
                if playback?.isPlaying == true {
                    Label("Pause", systemImage: "pause.fill")
                } else {
                    Label("Play", systemImage: "play.fill")
                }
            }
        }
    }
}
