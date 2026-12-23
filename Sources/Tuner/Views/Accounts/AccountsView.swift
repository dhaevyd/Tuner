import SwiftUI
import TunerCore

struct AccountsView: View {
    @Environment(AppState.self) private var state
    @State private var editingAccount: XtreamAccount?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Xtream Codes Accounts")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button {
                    state.isAddAccountSheetPresented = true
                } label: {
                    Label("Add Account", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)

            Divider()

            ScrollView {
                VStack(spacing: 14) {
                    ForEach(state.accounts) { account in
                        accountCard(account)
                    }
                }
                .padding(22)
            }
        }
        .sheet(item: $editingAccount) { account in
            EditAccountSheet(account: account)
                .environment(state)
        }
    }

    private func accountCard(_ account: XtreamAccount) -> some View {
        let isActive = state.activeAccount?.id == account.id
        let info = account.accountInfo

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(isActive ? Color.accentColor.opacity(0.22) : Color.white.opacity(0.06))
                        .frame(width: 44, height: 44)
                    Image(systemName: "server.rack")
                        .font(.title3)
                        .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(account.name)
                            .font(.headline)
                        if isActive {
                            Text("ACTIVE")
                                .font(.system(size: 9, weight: .bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.25), in: Capsule())
                        }
                        if let info {
                            Text(info.status.uppercased())
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(info.isActive ? Color.green : Color.red)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background((info.isActive ? Color.green : Color.red).opacity(0.15), in: Capsule())
                        }
                    }
                    Text("\(account.username) @ \(account.serverURL)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if !isActive {
                    Button("Set Active") {
                        state.selectAccount(account.id, autoSync: true)
                    }
                    .buttonStyle(.bordered)
                }

                Button("Edit") {
                    editingAccount = account
                }
                .buttonStyle(.bordered)

                Button(role: .destructive) {
                    state.deleteAccount(account)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.bordered)
            }

            Divider()

            HStack(spacing: 24) {
                metric("Live Channels", "\(account.liveCount)")
                metric("Movies", "\(account.movieCount)")
                metric("Series", "\(account.seriesCount)")
                metric("Format", account.effectiveFormat(defaultFormat: state.settings.defaultStreamFormat).shortName)
                if let info {
                    metric("Connections", "\(info.activeConnections) / \(info.maxConnections)")
                    metric("Expires", info.expirationDate.map(formatDate) ?? "Never")
                }
                Spacer()
                if let synced = account.lastSyncedAt {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("Last Synced")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(synced, style: .relative)
                            .font(.caption.monospacedDigit())
                    }
                }
            }
        }
        .padding(16)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(isActive ? Color.accentColor.opacity(0.45) : Color.white.opacity(0.08))
        )
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout.weight(.semibold).monospacedDigit())
        }
    }

    private func formatDate(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateStyle = .medium
        return fmt.string(from: date)
    }
}

struct AddAccountSheet: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var serverURL = ""
    @State private var username = ""
    @State private var password = ""
    @State private var streamFormat: XtreamStreamFormat = .m3u8
    @State private var userAgent = ""
    @State private var isTesting = false
    @State private var isSaving = false
    @State private var testResult: XtreamAccountInfo?
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add Xtream Codes Account")
                .font(.title2.bold())
            Text("Credentials are stored securely in macOS Keychain.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Form {
                TextField("Display Name", text: $name, prompt: Text("Home IPTV"))
                TextField("Server URL", text: $serverURL, prompt: Text("http://provider.example:8080"))
                TextField("Username", text: $username)
                SecureField("Password", text: $password)
                Picker("Stream Format", selection: $streamFormat) {
                    ForEach(XtreamStreamFormat.allCases) { format in
                        Text(format.displayName).tag(format)
                    }
                }
                TextField("Custom User-Agent (optional)", text: $userAgent, prompt: Text("Blank = Native AVPlayer"))
            }
            .formStyle(.grouped)

            if let info = testResult {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Connected — \(info.status)")
                            .font(.callout.weight(.semibold))
                        Text("Connections: \(info.activeConnections)/\(info.maxConnections) · Formats: \(info.allowedFormats.joined(separator: ", "))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }

            if let errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button {
                    Task { await runTest() }
                } label: {
                    if isTesting {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Test Connection")
                    }
                }
                .disabled(!canSubmit || isTesting || isSaving)

                Button {
                    Task { await save() }
                } label: {
                    if isSaving {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Save & Sync")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit || isSaving || isTesting)
            }
        }
        .padding(22)
        .frame(width: 520)
    }

    private var canSubmit: Bool {
        !serverURL.trimmingCharacters(in: .whitespaces).isEmpty &&
        !username.trimmingCharacters(in: .whitespaces).isEmpty &&
        !password.isEmpty
    }

    private func runTest() async {
        errorText = nil
        testResult = nil
        isTesting = true
        do {
            testResult = try await state.testConnection(
                serverURL: serverURL,
                username: username,
                password: password,
                userAgent: userAgent.nilIfBlank
            )
        } catch {
            errorText = error.localizedDescription
        }
        isTesting = false
    }

    private func save() async {
        errorText = nil
        isSaving = true
        do {
            try await state.addAccount(
                name: name,
                serverURL: serverURL,
                username: username,
                password: password,
                streamFormat: streamFormat,
                userAgent: userAgent.nilIfBlank
            )
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
        isSaving = false
    }
}

struct EditAccountSheet: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let account: XtreamAccount

    @State private var name: String = ""
    @State private var serverURL: String = ""
    @State private var username: String = ""
    @State private var newPassword: String = ""
    @State private var streamFormat: XtreamStreamFormat = .m3u8
    @State private var userAgent: String = ""
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Edit Xtream Account")
                .font(.title2.bold())

            Form {
                TextField("Display Name", text: $name)
                TextField("Server URL", text: $serverURL)
                TextField("Username", text: $username)
                SecureField("New Password (leave blank to keep)", text: $newPassword)
                Picker("Stream Format", selection: $streamFormat) {
                    ForEach(XtreamStreamFormat.allCases) { format in
                        Text(format.displayName).tag(format)
                    }
                }
                TextField("Custom User-Agent (optional)", text: $userAgent)
            }
            .formStyle(.grouped)

            if let errorText {
                Text(errorText).font(.caption).foregroundStyle(.red)
            }

            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Save Changes") {
                    var updated = account
                    updated.name = name.nilIfBlank ?? account.name
                    updated.serverURL = XtreamAccount.normalizeServerURLString(serverURL)
                    updated.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
                    updated.streamFormat = streamFormat
                    updated.userAgent = userAgent.nilIfBlank
                    do {
                        try state.updateAccount(updated, newPassword: newPassword.isEmpty ? nil : newPassword)
                        dismiss()
                    } catch {
                        errorText = error.localizedDescription
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 500)
        .onAppear {
            name = account.name
            serverURL = account.serverURL
            username = account.username
            streamFormat = account.streamFormat ?? state.settings.defaultStreamFormat
            userAgent = account.userAgent ?? ""
        }
    }
}
