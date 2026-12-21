import SwiftUI
import BrewCore

struct DatabaseAccountEditor: View {
    @ObservedObject var store: Store
    let item: Instance
    let original: DatabaseLogin
    private let supportsNamedLogin: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var mode = DatabaseLogin.Mode.disabled
    @State private var username = ""
    @State private var currentPassword = ""
    @State private var password = ""
    @State private var confirmation = ""
    @State private var reveal = false
    @State private var saving = false
    @State private var error: String?
    @State private var confirm = false
    @State private var copied = false

    init(store: Store, item: Instance, login: DatabaseLogin) {
        self.store = store
        self.item = item
        self.original = login
        supportsNamedLogin = item.engine != .redis ||
            store.paths[item.formula].map(DatabaseProfile.supportsRedisACL) != false
        let switchable = [Engine.mongodb, .memcached, .redis].contains(item.engine)
        _mode = State(initialValue: switchable ? login.mode : .account)
        _username = State(initialValue: login.username.isEmpty ? "admin" : login.username)
    }

    private var running: Bool { store.active.contains(item.id) }
    private var mongo: Bool { item.engine == .mongodb }
    private var cache: Bool { item.engine == .memcached }
    private var redis: Bool { item.engine == .redis }
    private var switchable: Bool { mongo || cache || redis }
    private var requiresCurrent: Bool {
        mongo && !original.username.isEmpty && (mode != .disabled || original.mode == .account)
    }
    private var canReusePassword: Bool {
        mongo && mode == .account && original.mode == .disabled && !original.username.isEmpty && original.username == username
    }
    private var newPassword: String {
        if mode == .disabled { return "" }
        return canReusePassword && password.isEmpty && confirmation.isEmpty ? currentPassword : password
    }
    private var next: DatabaseLogin {
        let name = mode == .account ? username : (mongo ? original.username : "")
        return DatabaseLogin(mode: mode, username: name)
    }
    private var defaultName: String {
        let name = DatabaseLogin.initial(item.engine).username
        return name.isEmpty ? "admin" : name
    }
    private var restarting: Bool {
        running && (!mongo || original.mode != mode)
    }
    private var canSave: Bool {
        guard !saving, store.busy == nil, !requiresCurrent || !currentPassword.isEmpty else { return false }
        if mode == .disabled { return original.mode != .disabled }
        if canReusePassword && password.isEmpty && confirmation.isEmpty { return true }
        return !password.isEmpty && !confirmation.isEmpty && (mode != .account || !username.isEmpty)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Mark(engine: item.engine)
                Text(tr("账户与密码", "Account and Password")).font(.uiTitle)
                Spacer()
                Text(item.name).lineLimit(1).foregroundStyle(Color.muted)
            }.padding(20)
            Rule()
            VStack(alignment: .leading, spacing: 12) {
                if redis {
                    FieldRow(tr("认证模式", "Access")) {
                        Picker("", selection: $mode) {
                            Text(tr("无认证", "None")).tag(DatabaseLogin.Mode.disabled)
                            Text(tr("仅密码", "Password")).tag(DatabaseLogin.Mode.password)
                            if supportsNamedLogin {
                                Text(tr("账户和密码", "User & Password")).tag(DatabaseLogin.Mode.account)
                            }
                        }.pickerStyle(.segmented).labelsHidden()
                    }
                } else if switchable {
                    FieldRow(tr("启用认证", "Require login")) {
                        HStack {
                            Toggle("", isOn: Binding(get: { mode == .account },
                                                     set: { mode = $0 ? .account : .disabled }))
                                .toggleStyle(.switch).controlSize(.small).labelsHidden()
                            if mongo { Text(tr("认证库 admin", "Auth database  admin")).font(.uiSmall).foregroundStyle(Color.muted) }
                            Spacer()
                        }
                    }
                }
                if requiresCurrent {
                    FieldRow(tr("当前密码", "Current")) {
                        SecureField(tr("当前密码", "Current password"), text: $currentPassword,
                                    prompt: Text(tr("验证 \(original.username)", "Verify \(original.username)"))).textFieldStyle(.plain).fieldFrame()
                    }
                }
                if mode == .account {
                    FieldRow(tr("账户", "Username")) {
                        HStack(spacing: 8) {
                            ValueField(label: tr("账户", "Username"), value: $username)
                            MiniButton(icon: "arrow.counterclockwise", hint: tr("恢复默认账户名", "Reset username")) {
                                username = defaultName
                            }.disabled(username == defaultName)
                        }
                    }
                }
                if mode != .disabled {
                    FieldRow(tr("新密码", "Password")) {
                        HStack(spacing: 8) {
                            HStack(spacing: 6) {
                                let hint = canReusePassword ? tr("留空沿用当前密码", "Leave blank to keep password") : tr("新密码", "New password")
                                Group {
                                    if reveal { TextField(hint, text: $password) }
                                    else { SecureField(hint, text: $password) }
                                }.textFieldStyle(.plain).autocorrectionDisabled()
                                Button { reveal.toggle() } label: {
                                    Image(systemName: reveal ? "eye.slash" : "eye")
                                        .foregroundStyle(Color.muted).frame(width: 20)
                                }.buttonStyle(.plain).help(tr("显示或隐藏密码", "Show or hide password"))
                            }.fieldFrame()
                            MiniButton(icon: copied ? "checkmark" : "doc.on.doc", hint: tr("复制新密码", "Copy new password")) {
                                let pasteboard = NSPasteboard.general
                                pasteboard.clearContents()
                                pasteboard.setString(password, forType: .string)
                                pasteboard.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
                                copied = true
                            }.disabled(password.isEmpty)
                        }
                    }
                    FieldRow(tr("确认密码", "Confirm")) {
                        SecureField(tr("再次输入新密码", "Repeat new password"), text: $confirmation)
                            .textFieldStyle(.plain).fieldFrame()
                    }
                }
                if cache {
                    Text(tr("ASCII 认证，凭据保存为仅当前用户可读的文件。重启会清空缓存。",
                            "ASCII authentication uses a private credentials file. Restarting clears the cache."))
                        .font(.uiSmall).foregroundStyle(Color.muted)
                } else if mongo && mode == .disabled && !original.username.isEmpty {
                    Text(tr("关闭认证后保留管理员，重新启用时需验证当前密码。",
                            "The administrator is retained. Re-enabling access control requires its password."))
                        .font(.uiSmall).foregroundStyle(Color.muted)
                }
                if let error {
                    Text(error).foregroundStyle(Color.warning).font(.uiSmall)
                        .lineLimit(4).textSelection(.enabled).help(error)
                }
            }.padding(22).disabled(saving)
            Rule()
            HStack(spacing: 8) {
                if saving {
                    ProgressView().controlSize(.small)
                    Text(store.busy ?? "").lineLimit(1)
                } else if mode != .disabled {
                    Button(tr("重置密码", "Reset Password")) { generate() }
                        .buttonStyle(ControlButton()).help(tr("生成随机密码，保存后生效", "Generate a random password. Save to apply."))
                }
                Spacer()
                Button(tr("取消", "Cancel")) { dismiss() }.disabled(saving)
                    .buttonStyle(ControlButton()).keyboardShortcut(.cancelAction)
                Button(restarting ? tr("保存并重启", "Save & Restart") : tr("保存", "Save")) { review() }
                    .buttonStyle(ControlButton(primary: true)).keyboardShortcut(.defaultAction).disabled(!canSave)
            }.padding(16)
        }.frame(width: 490).fixedSize(horizontal: false, vertical: true)
        .font(.uiBody).foregroundStyle(Color.ink).background(Color.page)
        .interactiveDismissDisabled(saving)
        .onChange(of: password) { _ in copied = false }
        .alert(tr("确认更改 \(item.name)？", "Update \(item.name)?"), isPresented: $confirm) {
            Button(tr("取消", "Cancel"), role: .cancel) {}
            Button(tr("确认", "Confirm")) { save() }
        } message: {
            Text(warning)
        }
    }

    private var warning: String {
        var lines: [String] = []
        if mode == .disabled { lines.append(tr("本机连接将无需密码。", "Local connections will no longer require a password.")) }
        if mode == .account, !original.username.isEmpty && original.username != username {
            lines.append(tr("管理员将由 \(original.username) 改为 \(username)。", "The administrator will change from \(original.username) to \(username)."))
        }
        if cache && running { lines.append(tr("重启将清空 Memcached 缓存。", "Restarting will clear the Memcached cache.")) }
        return lines.joined(separator: "\n")
    }

    private func generate() {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789_-")
        var generator = SystemRandomNumberGenerator()
        let value = String((0..<24).map { _ in alphabet.randomElement(using: &generator)! })
        password = value
        confirmation = value
        reveal = true
        error = nil
    }

    private func review() {
        do {
            if mode != .disabled, !password.utf8.elementsEqual(confirmation.utf8) {
                throw Problem(tr("两次输入的密码不一致。", "Passwords do not match."))
            }
            try next.validate(engine: item.engine, password: newPassword)
            if warning.isEmpty { save() } else { confirm = true }
        } catch { self.error = error.localizedDescription }
    }

    private func save() {
        guard canSave else { return }
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                try await store.saveDatabaseLogin(next, replacing: original, password: newPassword,
                                                  currentPassword: currentPassword, for: item)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
