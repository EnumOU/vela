import Foundation

/// A snapshot of the selection. Keep the same bytes across picker dismissal, edits and retries.
public final class T3Attachment: Identifiable, Sendable {
    public static let maxCount = 8
    public static let maxImageBytes = 10 * 1024 * 1024
    public static let maxFileBytes = 50 * 1024 * 1024
    public static let imageTypes: Set<String> = ["image/jpeg", "image/png", "image/gif", "image/webp"]

    public let id = UUID()
    public let name: String
    public let mimeType: String
    public let sizeBytes: Int
    public var isImage: Bool { Self.imageTypes.contains(mimeType) }
    public let fileURL: URL

    public init(name: String, mimeType: String, data: Data) throws {
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.mimeType = mimeType.lowercased()
        sizeBytes = data.count
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("vela-\(id)")
        guard !self.name.isEmpty, self.name.utf16.count <= 255, !data.isEmpty,
              sizeBytes <= (isImage ? Self.maxImageBytes : Self.maxFileBytes) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try data.write(to: fileURL, options: .atomic)
    }

    deinit { try? FileManager.default.removeItem(at: fileURL) }

    var metadata: [String: Any] {
        ["name": name, "type": isImage ? "image" : "file", "mimeType": mimeType, "sizeBytes": sizeBytes]
    }
}

public struct T3UploadedAttachment: Sendable {
    let id: String
    let attachment: T3Attachment

    var descriptor: [String: Any] {
        var result = attachment.metadata
        result["id"] = id
        return result
    }
}

/// A signed upload URL is only valid on the selected host. Never redirect the file body.
final class AttachmentUploadDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
