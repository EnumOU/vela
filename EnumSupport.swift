import Foundation
import SwiftUI
#if os(iOS)
import StoreKit
import UIKit
#elseif os(macOS)
import AppKit
#endif

enum EnumSupport {
    static let app = "Vela"
    static let slug = app.lowercased()
    static let address = "support@enum.ee"
    static let help = URL(string: "https://enum.ee/support.html?app=\(slug)")!
    static let endpoint = URL(string: "https://feedback.enum.ee/v1/feedback")!
    static var details: String {
        #if os(watchOS)
        let platform = "watchOS"
        #elseif os(macOS)
        let platform = "macOS"
        #else
        let platform = "iOS"
        #endif
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version) · \(platform) \(os.majorVersion).\(os.minorVersion)"
    }
    static var mail: URL {
        var url = URLComponents(string: "mailto:\(address)")!
        url.queryItems = [URLQueryItem(name: "subject", value: "\(app) — Support"),
                          URLQueryItem(name: "body", value: "\n\n\(app) \(details)")]
        return url.url!
    }

    // Only the fields visible on the form can leave the app.
    static func send(_ payload: [String: String]) async throws {
        var request = URLRequest(url: endpoint, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(payload)
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 202,
              try JSONDecoder().decode([String: Bool].self, from: data)["accepted"] == true
        else { throw URLError(.badServerResponse) }
    }
}

struct EnumHelpLinks: View {
    var body: some View {
        NavigationLink {
            Form {
                #if !os(watchOS)
                Link("Email us", destination: EnumSupport.mail)
                Link("Support page", destination: EnumSupport.help)
                #endif
                Text(verbatim: EnumSupport.address)
                    #if !os(watchOS)
                    .textSelection(.enabled)
                    #endif
            }
            .navigationTitle("Get help")
        } label: { Label("Get help", systemImage: "questionmark.circle") }
        NavigationLink {
            EnumFeedbackForm()
        } label: { Label("Send feedback", systemImage: "bubble.left") }
    }
}

private struct EnumFeedbackForm: View {
    @Environment(\.dismiss) private var dismiss
    @State private var message = ""
    @State private var email = ""
    @State private var category = "other"
    @State private var includeDetails = true
    @State private var lastRequest = [String: String]()
    @State private var sending = false
    @State private var sent = false
    @State private var failed = false

    private var trimmed: String { message.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var reply: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var validEmail: Bool {
        reply.isEmpty || (reply.utf16.count <= 254 &&
            reply.range(of: #"^[^\s@<>]+@[^\s@<>]+\.[^\s@<>]+$"#, options: .regularExpression) != nil)
    }

    var body: some View {
        Form {
            if sent {
                Label("Thanks for your feedback", systemImage: "checkmark.circle")
                Button("Done") { dismiss() }
            } else {
                Section {
                    Picker("Category", selection: $category) {
                        Text("Idea").tag("idea")
                        Text("Bug").tag("bug")
                        Text("Other").tag("other")
                    }
                    #if os(watchOS)
                    TextField("Message", text: $message)
                    if !message.isEmpty { Text(verbatim: message) }
                    #else
                    TextField("Message", text: $message, axis: .vertical)
                        .lineLimit(4...12)
                    #endif
                    if trimmed.utf16.count > 4000 { Text("Please shorten your message.") }
                    TextField("Reply email (optional)", text: $email)
                        #if os(iOS)
                        .keyboardType(.emailAddress).textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                    if !validEmail { Text("Check your email address.") }
                    Toggle(isOn: $includeDetails) { Text(verbatim: EnumSupport.details) }
                } header: {
                    Text(verbatim: EnumSupport.app)
                } footer: {
                    Text("Sent privately to Enum. Leave out sensitive information.")
                }
                .disabled(sending)
                if failed {
                    Section {
                        Text("Couldn’t confirm delivery. Retry or email us.")
                        Text(verbatim: EnumSupport.address)
                        #if !os(watchOS)
                        Button("Copy message") {
                            #if os(iOS)
                            UIPasteboard.general.string = message
                            #else
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(message, forType: .string)
                            #endif
                        }
                        Link("Email us", destination: EnumSupport.mail)
                        #endif
                    }
                }
                Button {
                    sending = true
                    Task { await submit() }
                } label: {
                    if sending { ProgressView() }
                    else { Text(failed ? LocalizedStringKey("Retry") : "Send feedback") }
                }
                .disabled(sending || trimmed.isEmpty || trimmed.utf16.count > 4000 || !validEmail)
            }
        }
        .navigationTitle("Send feedback")
    }

    private func submit() async {
        defer { sending = false }
        let fields = ["app": EnumSupport.slug, "message": trimmed, "email": reply,
                      "category": category, "details": includeDetails ? EnumSupport.details : ""]
        if lastRequest.filter({ $0.key != "id" }) != fields {
            lastRequest = fields
            lastRequest["id"] = UUID().uuidString
        }
        do {
            try await EnumSupport.send(lastRequest)
            sent = true
        } catch { failed = true }
    }
}

#if !os(watchOS)
struct EnumSupportSections: View {
    #if os(iOS)
    static let productID = "enum.tips.\(EnumSupport.slug)"
    @State private var tip: Product?
    @State private var purchasing = false
    @State private var result: LocalizedStringKey?

    static func observeTips() async {
        for await update in Transaction.updates {
            if case .verified(let transaction) = update, transaction.productID == productID {
                await transaction.finish()
            }
        }
    }

    private func purchase(_ product: Product) async {
        defer { purchasing = false }
        result = nil
        do {
            switch try await product.purchase() {
            case .success(.verified(let transaction)) where transaction.productID == Self.productID:
                await transaction.finish()
                result = "Thank you for supporting us!"
            case .pending: result = "Pending approval"
            case .userCancelled: break
            default: result = "Couldn’t verify purchase."
            }
        } catch { result = "Purchase failed. Try again later." }
    }
    #else
    var directDownload = false
    #endif

    var body: some View {
        Section("Help & feedback") { EnumHelpLinks() }
            #if os(iOS)
            .task {
                tip = try? await Product.products(for: [Self.productID]).first { $0.type == .consumable }
            }
            #endif
        #if os(iOS)
        if let tip {
            Section {
                Button {
                    purchasing = true
                    Task { await purchase(tip) }
                } label: {
                    HStack { Label("Leave a tip", systemImage: "heart"); Spacer(); Text(verbatim: tip.displayPrice) }
                }
                .disabled(purchasing)
                if let result { Text(result) }
            } header: { Text("Support our work") }
            footer: { Text("Tips are optional and don’t change features or support.") }
        }
        #else
        if directDownload {
            Section {
                Link(destination: URL(string: "https://enum.ee/contribute.html")!) {
                    Label("Support our work", systemImage: "heart")
                }
            }
        }
        #endif
    }
}
#endif
