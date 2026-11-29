import RepoKit
import ShelfCore
import SourceKit
import SwiftUI

/// A search in one source, opened by a link or a pinned source's row.
struct SourceQueryRoute: Hashable {
    let source: InstalledSource
    let query: String
}

/// A self-hosted server source's settings screen.
struct ServerRoute: Hashable {
    let source: InstalledSource
}

extension AppModel {
    /// The browser check to pop up by itself for `error`: nil when it isn't one, or when
    /// the person asked not to be interrupted for that site.
    func verificationToShow(for error: Error) -> VerificationRequest? {
        guard let request = error.verification, !isVerificationMuted(request.host) else { return nil }
        return request
    }
}

/// Address, sign-in and a connection check for a self-hosted server source (Komga, Kavita).
@MainActor
struct ServerSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let source: InstalledSource
    @State private var values: [String: String] = [:]
    @State private var secrets: [String: String] = [:]
    @State private var checking = false
    @State private var result: Result<String, Error>?
    @State private var confirmingForget = false
    @FocusState private var focused: String?

    private var server: ServerConfig? { source.manifest.server }

    var body: some View {
        Form {
            if let server {
                Section {
                    ForEach(server.fields) { field in
                        fieldRow(field)
                    }
                } header: {
                    Text("Server")
                } footer: {
                    if let help = server.help { Text(help) }
                }
                Section {
                    Button {
                        Task { await saveAndCheck() }
                    } label: {
                        HStack {
                            Text(model.isServerConfigured(source.id) ? "Save and check connection" : "Connect")
                            Spacer()
                            if checking { ProgressView() }
                        }
                    }
                    .disabled(checking || !canSave(server))
                    if let result {
                        switch result {
                        case let .success(line):
                            Label(line, systemImage: "checkmark.circle.fill").foregroundStyle(Color.shelfAccent)
                        case let .failure(error):
                            Label(error.readable, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        }
                    }
                } footer: {
                    if source.manifest.has(.progress) {
                        Text("Chapters you read here are marked read on the server too, and pages read on the server show up here.")
                    }
                }
                if model.isServerConfigured(source.id) {
                    Section {
                        Button("Forget this server", role: .destructive) { confirmingForget = true }
                    }
                }
            } else {
                Text("This source has no server settings.").foregroundStyle(.secondary)
            }
        }
        .navigationTitle(source.manifest.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: load)
        .confirmationDialog("Forget \(source.manifest.name)'s address and key?", isPresented: $confirmingForget, titleVisibility: .visible) {
            Button("Forget server", role: .destructive) {
                model.forgetServer(source.id)
                load()
                result = nil
            }
        } message: {
            Text("Works from it stay in your library, but can't load until you connect again.")
        }
    }

    @ViewBuilder
    private func fieldRow(_ field: ServerConfig.Field) -> some View {
        switch field.type {
        case .secret:
            SecureField(field.label, text: binding(for: field.id, in: $secrets),
                        prompt: Text(model.hasSecret(field.id, for: source.id) ? "Saved" : (field.placeholder ?? field.label)))
                .textContentType(.password)
                .focused($focused, equals: field.id)
        case .url:
            TextField(field.label, text: binding(for: field.id, in: $values), prompt: Text(field.placeholder ?? "https://"))
                .keyboardType(.URL)
                .textContentType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focused, equals: field.id)
        case .text:
            TextField(field.label, text: binding(for: field.id, in: $values), prompt: field.placeholder.map { Text($0) })
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focused, equals: field.id)
        }
    }

    private func binding(for id: String, in store: Binding<[String: String]>) -> Binding<String> {
        Binding(get: { store.wrappedValue[id] ?? "" }, set: { store.wrappedValue[id] = $0 })
    }

    private func load() {
        guard let server else { return }
        var loaded: [String: String] = [:]
        for field in server.fields where field.type != .secret { loaded[field.id] = model.serverValue(field.id, for: source.id) }
        values = loaded
        secrets = [:]
    }

    /// Required fields are filled in, or a saved secret stands for an empty one.
    private func canSave(_ server: ServerConfig) -> Bool {
        server.fields.allSatisfy { field in
            guard field.required ?? (field.type == .url) else { return true }
            if field.type == .secret {
                return !(secrets[field.id] ?? "").isEmpty || model.hasSecret(field.id, for: source.id)
            }
            let value = (values[field.id] ?? "").trimmingCharacters(in: .whitespaces)
            return field.type == .url ? ServerConfig.host(of: value) != nil : !value.isEmpty
        }
    }

    private func saveAndCheck() async {
        focused = nil
        model.saveServer(source.id, values: values, secrets: secrets)
        secrets = [:]
        checking = true
        defer { checking = false }
        do {
            let line = try await model.checkServer(source.id)
            result = .success(line)
            UIAccessibility.post(notification: .announcement, argument: line)
            Haptics.success()
        } catch {
            result = .failure(error)
            UIAccessibility.post(notification: .announcement, argument: error.readable)
        }
    }
}

/// Sites whose browser checks don't pop up by themselves, with a way to check now or
/// let them ask again.
@MainActor
struct MutedSitesSection: View {
    @Environment(AppModel.self) private var model
    @State private var verifying: VerificationRequest?

    var body: some View {
        let hosts = model.settings.mutedVerificationHosts
        if !hosts.isEmpty {
            Section {
                ForEach(hosts, id: \.self) { host in
                    HStack {
                        Text(host)
                        Spacer()
                        if let url = URL(string: "https://\(host)") {
                            Button("Check now") { verifying = VerificationRequest(url: url) }
                                .buttonStyle(.borderless)
                        }
                    }
                    .swipeActions {
                        Button("Ask again") { model.setVerificationMuted(host, false) }.tint(.shelfAccent)
                    }
                    .accessibilityAction(named: "Ask again") { model.setVerificationMuted(host, false) }
                }
            } header: {
                Text("Quiet browser checks")
            } footer: {
                Text("These sites don't open their check or send a notification by themselves. Swipe a site to let it ask again.")
            }
            .browserVerification($verifying)
        }
    }
}

/// Pin, server settings and update, for a source's row.
@MainActor
struct SourceActions: View {
    @Environment(AppModel.self) private var model
    let source: InstalledSource
    /// Opens the server settings. Nil where they're a row of their own.
    let openServer: (() -> Void)?

    init(source: InstalledSource, openServer: (() -> Void)? = nil) {
        self.source = source
        self.openServer = openServer
    }

    var body: some View {
        Button { model.togglePin(source.id) } label: {
            if model.isPinned(source.id) {
                Label("Unpin", systemImage: "pin.slash")
            } else {
                Label("Pin to the top", systemImage: "pin")
            }
        }
        if source.manifest.server != nil, let openServer {
            Button(action: openServer) { Label("Server settings", systemImage: "server.rack") }
        }
        if model.sourceUpdates[source.id] != nil {
            Button { Task { await model.updateSource(source.id) } } label: {
                Label("Update", systemImage: "arrow.down.circle")
            }
        }
    }
}
