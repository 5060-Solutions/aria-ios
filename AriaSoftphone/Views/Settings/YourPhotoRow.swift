import AriaKit
import PhotosUI
import SwiftUI

/// Settings > Account > Your Photo: the picture colleagues see in the
/// company directory and on their calls from you. Shown only when the PBX
/// has the directory and lists this extension in it.
struct YourPhotoRow: View {
    @ObservedObject private var directory = CompanyDirectory.shared
    @State private var item: PhotosPickerItem?
    @State private var isWorking = false
    @State private var errorMessage: String?

    static func isShown(directory: CompanyDirectory) -> Bool {
        directory.isAvailable && !directory.photoRouteMissing && directory.ownEntry != nil
    }

    var body: some View {
        if Self.isShown(directory: directory), let own = directory.ownEntry {
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack(spacing: Space.s) {
                    VStack(alignment: .leading, spacing: Space.hairline) {
                        Text("Your Photo")
                            .ariaFont(.body)
                            .foregroundStyle(AriaColor.onSurface)
                        Text("Your colleagues see it in their directory and when you call.")
                            .ariaFont(.bodySmall)
                            .foregroundStyle(AriaColor.onSurfaceVariant)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if isWorking {
                        ProgressView()
                    }
                }
                HStack(spacing: Space.s) {
                    PhotosPicker(selection: $item, matching: .images, photoLibrary: .shared()) {
                        Label(own.photo == nil ? "Choose Photo" : "Change Photo", systemImage: "photo")
                    }
                    .disabled(isWorking)
                    .accessibilityIdentifier("settings.photo.choose")
                    if own.photo != nil {
                        Button(role: .destructive) {
                            Task { await remove() }
                        } label: {
                            Text("Remove")
                        }
                        .disabled(isWorking)
                    }
                }
                .ariaFont(.body)
                .buttonStyle(.borderless)
                if let errorMessage {
                    Banner(message: .error(errorMessage))
                }
            }
            .padding(.vertical, Space.s)
            .onChange(of: item) { _, picked in
                guard let picked else { return }
                Task { await upload(picked) }
            }
            RowDivider()
        }
    }

    private func upload(_ picked: PhotosPickerItem) async {
        isWorking = true
        errorMessage = nil
        defer {
            isWorking = false
            item = nil
        }
        do {
            guard let data = try await picked.loadTransferable(type: Data.self) else {
                throw OwnPhotoError.unreadable
            }
            try await directory.uploadOwnPhoto(data)
        } catch OwnPhotoError.unavailable {
            // The row hides itself.
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func remove() async {
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        do {
            try await directory.removeOwnPhoto()
        } catch OwnPhotoError.unavailable {
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
