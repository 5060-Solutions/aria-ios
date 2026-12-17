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

    @State private var isExpanded: Bool
    @State private var confirmRemoval = false

    init(expanded: Bool = false) {
        _isExpanded = State(initialValue: expanded)
    }

    static func isShown(directory: CompanyDirectory) -> Bool {
        directory.isAvailable && !directory.photoRouteMissing && directory.ownEntry != nil
    }

    var body: some View {
        if Self.isShown(directory: directory), let own = directory.ownEntry {
            DisclosureGroup(isExpanded: $isExpanded) {
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text("Your colleagues see it in their directory and when you call.")
                        .ariaFont(.bodySmall)
                        .foregroundStyle(AriaColor.onSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                    PhotosPicker(selection: $item, matching: .images, photoLibrary: .shared()) {
                        Label(own.photo == nil ? "Choose Photo" : "Change Photo", systemImage: "photo")
                            .frame(minHeight: ComponentSize.iconButton)
                    }
                    .accessibilityIdentifier("settings.photo.choose")
                    if own.photo != nil {
                        Button(role: .destructive) {
                            confirmRemoval = true
                        } label: {
                            Label("Remove", systemImage: "trash")
                                .frame(minHeight: ComponentSize.iconButton)
                        }
                        .accessibilityIdentifier("settings.photo.remove")
                        .confirmationDialog("Remove your photo?", isPresented: $confirmRemoval,
                                            titleVisibility: .visible) {
                            Button("Remove", role: .destructive) { Task { await remove() } }
                                .accessibilityIdentifier("settings.photo.confirmRemove")
                            Button("Cancel", role: .cancel) {}
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, Space.xs)
                .ariaFont(.body)
                .buttonStyle(.borderless)
                .disabled(isWorking)
            } label: {
                HStack(spacing: Space.s) {
                    Label("Your Photo", systemImage: "camera")
                        .ariaFont(.body)
                        .foregroundStyle(AriaColor.onSurface)
                    if isWorking { ProgressView() }
                }
                .frame(minHeight: ComponentSize.row)
                .accessibilityIdentifier("settings.photo.edit")
            }
            .tint(AriaColor.primary)
            .onChange(of: item) { _, picked in
                guard let picked else { return }
                Task { await upload(picked) }
            }
            if let errorMessage {
                Banner(message: .error(errorMessage))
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
