import AVFoundation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import VelaCore

enum PromptImport {
    enum Failure: Error {
        case tooMany, tooLarge, unreadable
    }

    static func file(_ url: URL) async throws -> T3Attachment {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey, .isRegularFileKey])
        guard info.isRegularFile == true else { throw Failure.unreadable }
        let mime = info.contentType?.preferredMIMEType ?? "application/octet-stream"
        let limit = T3Attachment.imageTypes.contains(mime) ? T3Attachment.maxImageBytes : T3Attachment.maxFileBytes
        guard (info.fileSize ?? 0) <= limit else { throw Failure.tooLarge }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let bytes = try handle.read(upToCount: limit + 1), !bytes.isEmpty else { throw Failure.unreadable }
        guard bytes.count <= limit else { throw Failure.tooLarge }
        return try T3Attachment(name: url.lastPathComponent, mimeType: mime, data: bytes)
    }

    static func photo(_ data: Data) async throws -> T3Attachment {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let identifier = CGImageSourceGetType(source),
              let type = UTType(identifier as String) else { throw Failure.unreadable }
        let name = "IMG_\(UUID().uuidString.prefix(6))"
        if let mime = type.preferredMIMEType, T3Attachment.imageTypes.contains(mime),
           let ext = type.preferredFilenameExtension, data.count <= T3Attachment.maxImageBytes {
            return try T3Attachment(name: "\(name).\(ext)", mimeType: mime, data: data)
        }
        // Handle HEIC and large camera originals without decoding a full-resolution bitmap.
        let bytes = NSMutableData()
        guard let image = thumbnail(source, size: 3072),
              let writer = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw Failure.unreadable }
        CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw Failure.unreadable }
        guard bytes.length <= T3Attachment.maxImageBytes else { throw Failure.tooLarge }
        return try T3Attachment(name: "\(name).jpg", mimeType: "image/jpeg", data: bytes as Data)
    }

    static func preview(_ url: URL) async -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return thumbnail(source, size: 120)
    }

    private static func thumbnail(_ source: CGImageSource, size: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: size
        ] as CFDictionary)
    }
}

struct AttachmentMenu<Options: View>: View {
    @Binding var attachments: [T3Attachment]
    @Binding var importing: Bool
    let daybook: Bool
    let hasModelOverride: Bool
    let modelOptions: Options?

    @State private var showCamera = false
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var capturedPhoto: UIImage?
    @State private var importCapture = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var files: [URL] = []
    @State private var failure: LocalizedStringKey?

    private var remaining: Int { T3Attachment.maxCount - attachments.count }

    var body: some View {
        Menu {
            Group {
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button("Take Photo", systemImage: "camera") {
                        Task { await openCamera() }
                    }
                }
                Button("Photos", systemImage: "photo.on.rectangle") { showPhotos = true }
                Button("Files", systemImage: "folder") { showFiles = true }
            }
            .disabled(remaining == 0)
            if let modelOptions {
                Divider()
                modelOptions
            }
        } label: {
            if daybook {
                let title: LocalizedStringKey = modelOptions == nil ? "Add attachment" : "Attachments and model"
                Label(title, systemImage: "plus")
                    .labelStyle(.iconOnly)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(AppTheme.ink)
                    .frame(width: 34, height: 34)
                    .background(AppTheme.surfaceSubtle, in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .overlay(alignment: .bottomTrailing) {
                        if hasModelOverride {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption2.bold())
                                .foregroundStyle(AppTheme.accent)
                                .padding(4)
                                .accessibilityHidden(true)
                        }
                    }
            } else {
                Label("Add attachment", systemImage: "plus")
                    .labelStyle(.iconOnly)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(AppTheme.supportingText)
                    .frame(width: 34, height: 34)
                    .background(AppTheme.surfaceSubtle, in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
        }
        .disabled(importing || (modelOptions == nil && remaining == 0))
        .fullScreenCover(isPresented: $showCamera, onDismiss: {
            importCapture = capturedPhoto != nil
        }) {
            PromptCamera { image in
                capturedPhoto = image
                showCamera = false
            }
            .ignoresSafeArea()
        }
        .photosPicker(isPresented: $showPhotos, selection: $photos, maxSelectionCount: max(1, remaining),
                      selectionBehavior: .ordered, matching: .images)
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let selection): files = selection
            case .failure(let error): if (error as? CocoaError)?.code != .userCancelled { failure = "Couldn’t open the selected files." }
            }
        }
        .task(id: photos) {
            guard !photos.isEmpty else { return }
            await add(photos) { item in
                guard let data = try await item.loadTransferable(type: Data.self) else { throw PromptImport.Failure.unreadable }
                return try await PromptImport.photo(data)
            }
            photos = []
        }
        .task(id: importCapture) {
            guard importCapture, let capturedPhoto else { return }
            await add([capturedPhoto]) { image in
                guard let data = image.jpegData(compressionQuality: 0.9) else {
                    throw PromptImport.Failure.unreadable
                }
                return try await PromptImport.photo(data)
            }
            self.capturedPhoto = nil
            importCapture = false
        }
        .task(id: files) {
            guard !files.isEmpty else { return }
            await add(files) { try await PromptImport.file($0) }
            files = []
        }
        .alert("Couldn’t add attachments", isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) {} message: {
            if let failure { Text(failure) }
        }
    }

    private func openCamera() async {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            showCamera = true
        case .notDetermined:
            if await AVCaptureDevice.requestAccess(for: .video) {
                showCamera = true
            } else {
                failure = "Allow camera access for Vela in Settings to take a photo."
            }
        case .denied:
            failure = "Allow camera access for Vela in Settings to take a photo."
        default:
            failure = "Camera access is unavailable on this device."
        }
    }

    private func add<Item: Sendable>(_ items: [Item], load: (Item) async throws -> T3Attachment) async {
        importing = true
        defer { importing = false }
        do {
            guard items.count <= remaining else { throw PromptImport.Failure.tooMany }
            var selected: [T3Attachment] = []
            for item in items {
                selected.append(try await load(item))
                try Task.checkCancellation()
            }
            attachments += selected
        } catch PromptImport.Failure.tooMany {
            failure = "Choose up to 8 attachments per message."
        } catch PromptImport.Failure.tooLarge {
            failure = "Images can be up to 10 MB and files up to 50 MB."
        } catch {
            if !Task.isCancelled { failure = "Choose a readable, nonempty file or photo and try again." }
        }
    }
}

private struct PromptCamera: UIViewControllerRepresentable {
    let onFinish: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier]
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onFinish: onFinish)
    }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onFinish: (UIImage?) -> Void

        init(onFinish: @escaping (UIImage?) -> Void) {
            self.onFinish = onFinish
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            onFinish(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onFinish(nil)
        }
    }
}

struct AttachmentChip: View {
    let file: T3Attachment
    let remove: () -> Void
    @State private var preview: CGImage?

    var body: some View {
        HStack(spacing: 6) {
            if let preview {
                Image(decorative: preview, scale: 1)
                    .resizable().scaledToFill().frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                Image(systemName: file.isImage ? "photo" : "doc").padding(.leading, 6)
            }
            Text(file.name).font(.footnote).lineLimit(1).truncationMode(.middle).frame(maxWidth: 140)
            Button(action: remove) {
                Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(Text("Remove \(file.name)"))
        }
        .padding(.leading, 4)
        .background(AppTheme.surfaceSubtle, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(AppTheme.cardBorder, lineWidth: 0.75)
        }
        .task(id: file.id) {
            if file.isImage { preview = await PromptImport.preview(file.fileURL) }
        }
    }
}
