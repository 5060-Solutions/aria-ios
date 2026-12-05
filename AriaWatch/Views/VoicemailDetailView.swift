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
    @State private var player = VoicemailPlayer()
    @State private var audioURL: URL?
    @State private var downloading = false
    @State private var playbackFailed = false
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
                        if playbackFailed {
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
                    player.stop()
                    if await model.delete(messageId) { dismiss() }
                }
            }
        }
        .task { await model.open(messageId) }
        .onDisappear {
            player.stop()
            if let audioURL { try? FileManager.default.removeItem(at: audioURL) }
            audioURL = nil
        }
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
        if downloading {
            ProgressView().frame(maxWidth: .infinity)
        } else {
            Button {
                Task { await togglePlayback() }
            } label: {
                if player.isPlaying {
                    Label("Pause", systemImage: "pause.fill")
                } else {
                    Label("Play", systemImage: "play.fill")
                }
            }
        }
    }

    private func togglePlayback() async {
        playbackFailed = false
        if player.isPlaying {
            player.pause()
            return
        }
        do {
            if audioURL == nil {
                downloading = true
                defer { downloading = false }
                audioURL = try await pbx.downloadVoicemailAudio(id: messageId)
            }
            if let audioURL { try player.play(audioURL) }
        } catch {
            if case PbxSessionError.notSignedIn = error { sessionEnded() }
            playbackFailed = true
        }
    }
}
