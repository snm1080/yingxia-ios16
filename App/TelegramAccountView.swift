#if os(iOS)
import SwiftUI
import Perception
import TVCore
import UniformTypeIdentifiers

struct TelegramAccountView: View {
    @Environment(\.dismiss) private var dismiss
    private let library = TelegramLibrary.shared
    @State private var authorized = false
    @State private var displayName = ""
    @State private var state = "idle"
    @State private var qrURL: String?
    @State private var password = ""
    @State private var sessionInput = ""
    @State private var importingSession = false
    @State private var error: String?
    @State private var busy = false
    @State private var channels: [Channel] = []
    @State private var selected = Set<String>()
    @State private var task: Task<Void, Never>?
    @State private var generation: UUID?
    @State private var operation = UUID()
    @State private var initialLoaded = false
    @State private var ownsLogin = false
    @State private var message: String?
    private struct Channel: Identifiable {
        let id: String
        let username: String
        let title: String
    }

    var body: some View {
        WithPerceptionTracking {
            Form {
                if authorized {
                    Section("已登录") {
                        Label(displayName.isEmpty ? "Telegram 账号" : displayName, systemImage: "checkmark.circle.fill")
                        Button("退出登录", role: .destructive, action: logout).disabled(busy)
                    }
                    Section {
                        Button("读取已加入的频道", action: loadChannels).disabled(busy)
                        if !channels.isEmpty {
                            Button(selected.count == channels.count ? "取消全选" : "全选") {
                                selected = selected.count == channels.count ? [] : Set(channels.map(\.id))
                            }
                            ForEach(channels) { channel in
                                Button {
                                    if selected.contains(channel.id) { selected.remove(channel.id) } else { selected.insert(channel.id) }
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(channel.title).foregroundStyle(.primary)
                                            Text(channel.username.isEmpty ? "私密频道" : "@" + channel.username).font(.caption).foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Image(systemName: selected.contains(channel.id) ? "checkmark.circle.fill" : "circle")
                                    }
                                }
                            }
                            Button("导入所选频道（\(selected.count)）", action: importChannels).disabled(selected.isEmpty || busy)
                        }
                    } header: { Text("账号频道") } footer: { Text("仅列出此账号已加入且有权访问的频道。退出登录后，私密频道需要重新登录才能读取。") }
                } else {
                    Section {
                        if let qrURL, state == "qr", let image = QRCode.image(qrURL, scale: 8) {
                            Image(image, scale: 1, label: Text("Telegram 登录二维码")).interpolation(.none).resizable().scaledToFit()
                                .frame(maxWidth: 260).padding(12).background(.white).frame(maxWidth: .infinity)
                            Text("在另一台已登录设备的 Telegram 中打开“设置 → 设备 → 连接桌面设备”，扫描二维码并确认。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        if state == "password" {
                            SecureField("Telegram 两步验证密码", text: $password).textContentType(.password)
                                .submitLabel(.go).onSubmit(submitPassword)
                            Button("验证密码", action: submitPassword).disabled(password.isEmpty || busy)
                        } else {
                            Button(state == "qr" ? "刷新登录二维码" : "扫码登录 Telegram", action: login).disabled(busy)
                        }
                    } header: { Text("账号登录") } footer: { Text("登录授权直接通过 Telegram 完成。登录后可读取已加入的私密频道；验证码和两步验证密码不会写入备份。") }
                    Section {
                        SecureField("会话 Token 或 session.json 内容", text: $sessionInput)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().disabled(busy)
                            .submitLabel(.go).onSubmit(submitSession)
                        Button("使用 Token 登录", action: submitSession)
                            .disabled(busy || sessionInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Button("导入 session.json") { importingSession = true }.disabled(busy)
                    } header: { Text("复用已有登录") } footer: {
                        Text("可粘贴 Telegram StringSession，或导入映匣会话备份 session.json。验证成功后保存在本机。")
                    }
                }
                if busy { ProgressView("正在连接 Telegram…") }
                if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            }
            .navigationTitle("Telegram 账号").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } } }
            .fileImporter(isPresented: $importingSession, allowedContentTypes: [.json, .plainText]) { result in
                do {
                    let url = try result.get(), scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let file = try FileHandle(forReadingFrom: url)
                    defer { try? file.close() }
                    let bytes = try file.read(upToCount: 8193) ?? Data()
                    guard bytes.count <= 8192, let text = String(data: bytes, encoding: .utf8) else {
                        throw TVError.unsupported("请选择有效的 session.json 会话文件。")
                    }
                    importSession(text)
                } catch { self.error = error.localizedDescription }
            }
            .task {
                guard !initialLoaded else { return }
                initialLoaded = true; generation = library.migrationGeneration
                await refreshStatus()
            }
            .onReceive(NotificationCenter.default.publisher(for: LocalBackupReload.changed)) { notification in
                guard LocalBackupReload.includes(notification, [.telegram]) else { return }
                operation = UUID(); task?.cancel(); task = nil; authorized = false; channels = []; selected = []; qrURL = nil; password = ""; sessionInput = ""
                state = "idle"; busy = false; ownsLogin = false; generation = library.migrationGeneration
                task = Task { await refreshStatus() }
            }
            .onDisappear {
                operation = UUID(); task?.cancel(); password = ""; sessionInput = ""
                if ownsLogin { Task { _ = try? await TelegramAccount.call("login.cancel") } }
            }
        }
    }
    private var current: Bool { generation.map(library.accepts) == true }
    private func accepts(_ request: UUID?, operation token: UUID) -> Bool { operation == token && request == generation && request.map(library.accepts) == true }
    private func apply(_ value: JSONValue, request: UUID?, operation token: UUID) {
        guard accepts(request, operation: token), let object = value.object else { return }
        if let remoteState = object["state"]?.string { state = remoteState }
        else if case .bool(let value) = object["authorized"] { state = value ? "authorized" : "idle" }
        let previous = authorized
        if case .bool(let value) = object["authorized"] { authorized = value }
        if state == "authorized" { ownsLogin = false; authorized = true; password = ""; sessionInput = "" }
        if authorized != previous { library.accountChanged() }
        qrURL = authorized ? nil : object["url"]?.string ?? qrURL
        displayName = object["displayName"]?.string ?? displayName
        error = object["error"]?.string
    }
    private func refreshStatus() async {
        let request = generation, token = operation
        busy = true
        defer { if accepts(request, operation: token) { busy = false } }
        do { let value = try await TelegramAccount.call("status"); try Task.checkCancellation(); apply(value, request: request, operation: token) }
        catch is CancellationError {} catch { if accepts(request, operation: token) { self.error = error.localizedDescription } }
    }
    private func login() {
        operation = UUID(); task?.cancel(); busy = true; error = nil; message = nil; qrURL = nil; ownsLogin = true
        let request = generation, token = operation
        task = Task {
            defer { if accepts(request, operation: token) { busy = false } }
            do {
                let value = try await TelegramAccount.call("login.start")
                try Task.checkCancellation(); guard accepts(request, operation: token) else { return }; apply(value, request: request, operation: token); busy = false
                while !Task.isCancelled && accepts(request, operation: token) && !authorized && state != "error" {
                    try await Task.sleep(for: .seconds(2))
                    let value = try await TelegramAccount.call("login.status")
                    try Task.checkCancellation(); apply(value, request: request, operation: token)
                }
            } catch is CancellationError {} catch { if accepts(request, operation: token) { self.error = error.localizedDescription; state = "error" } }
        }
    }
    private func submitSession() {
        guard !busy, !sessionInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        dismissAppKeyboard()
        importSession(sessionInput)
    }

    private func importSession(_ input: String) {
        operation = UUID(); task?.cancel(); sessionInput = ""; busy = true; error = nil; message = nil; qrURL = nil; ownsLogin = true
        let request = generation, token = operation
        task = Task {
            defer { if accepts(request, operation: token) { busy = false } }
            do {
                let value = try await TelegramAccount.call("login.import", ["session": .string(input)])
                try Task.checkCancellation(); apply(value, request: request, operation: token)
            } catch is CancellationError {} catch {
                if accepts(request, operation: token) { self.error = error.localizedDescription; state = "error"; ownsLogin = false }
            }
        }
    }
    private func submitPassword() {
        guard !busy, !password.isEmpty else { return }
        dismissAppKeyboard()
        let input = password; password = ""; busy = true; error = nil
        let request = generation, token = operation
        Task {
            defer { if accepts(request, operation: token) { busy = false } }
            do { let value = try await TelegramAccount.call("login.password", ["password": .string(input)]); try Task.checkCancellation(); apply(value, request: request, operation: token) }
            catch is CancellationError {} catch { if accepts(request, operation: token) { self.error = error.localizedDescription } }
        }
    }
    private func logout() {
        ownsLogin = false
        operation = UUID(); task?.cancel(); busy = true
        let request = generation, token = operation
        task = Task {
            defer { if accepts(request, operation: token) { busy = false } }
            do {
                _ = try await TelegramAccount.call("logout"); try Task.checkCancellation(); guard accepts(request, operation: token) else { return }
                authorized = false; displayName = ""; channels = []; selected = []; qrURL = nil; state = "idle"; library.accountChanged()
            } catch is CancellationError {} catch { if accepts(request, operation: token) { self.error = error.localizedDescription } }
        }
    }
    private func loadChannels() {
        operation = UUID(); task?.cancel(); busy = true; error = nil
        let request = generation, token = operation
        task = Task {
            defer { if accepts(request, operation: token) { busy = false } }
            do {
                let value = try await TelegramAccount.call("channels"); try Task.checkCancellation(); guard accepts(request, operation: token) else { return }
                channels = (value.array ?? []).compactMap { value in
                    guard let row = value.object, let id = row["id"]?.string, let title = row["title"]?.string else { return nil }
                    return Channel(id: id, username: row["username"]?.string ?? "", title: title)
                }
                selected = []; message = channels.isEmpty ? "当前账号没有已加入的频道。" : nil
            } catch is CancellationError {} catch { if accepts(request, operation: token) { self.error = error.localizedDescription } }
        }
    }
    private func importChannels() {
        guard current, let generation else { return }
        do {
            for channel in channels where selected.contains(channel.id) {
                try library.saveAccount(peerID: channel.id, username: channel.username, title: channel.title, generation: generation)
            }
            message = "已导入 \(selected.count) 个频道。"; selected = []; error = nil
        } catch { self.error = error.localizedDescription }
    }
}
#endif
