import SwiftUI
import BrewCore

struct PHPIniEditor: View {
    @ObservedObject var store: Store
    let php: PHPVersion
    #if DEBUG
    var sample = false
    #endif
    @Environment(\.dismiss) private var dismiss
    @State private var original: String?
    @State private var text = ""
    @State private var message: String?
    @State private var saving = false

    var body: some View {
        let profile = store.profile(for: php)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("php.ini").font(.uiTitle)
                Text(php.title).foregroundStyle(Color.muted)
                Spacer()
                MiniButton(icon: "folder", hint: tr("在 Finder 中显示", "Show in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([profile.ini])
                }.disabled(original == nil)
            }.padding(18)
            Rule()
            if original != nil {
                PlainConfigurationText(text: $text, editable: !saving)
            } else {
                Spacer()
                if message == nil { ProgressView().controlSize(.small) }
                Spacer()
            }
            Rule()
            HStack(spacing: 10) {
                if saving {
                    ProgressView().controlSize(.small)
                    Text(store.busy ?? "").lineLimit(1)
                } else if let message {
                    ScrollView {
                        Text(message).foregroundStyle(Color.warning).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: 46)
                } else {
                    Text(displayPath(profile))
                        .font(.uiSmall).foregroundStyle(Color.muted).lineLimit(1)
                        .truncationMode(.middle).help(profile.ini.path).textSelection(.enabled)
                }
                Spacer(minLength: 0)
                Button(tr("取消", "Cancel")) { dismiss() }
                    .buttonStyle(ControlButton()).keyboardShortcut(.cancelAction).disabled(saving)
                Button(tr("保存", "Save")) { save() }
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(ControlButton(primary: true))
                    .disabled(original == nil || text == original || store.busy != nil || saving)
            }.padding(16)
        }
        .frame(width: 670, height: 470).font(.uiBody)
        .foregroundStyle(Color.ink).background(Color.page).interactiveDismissDisabled(saving)
        .task {
            #if DEBUG
            if sample {
                text = "[PHP]\n\nmemory_limit = 256M\nupload_max_filesize = 64M\npost_max_size = 64M\nmax_execution_time = 60\n\n[Date]\ndate.timezone = Asia/Shanghai\n"
                original = ""
                return
            }
            #endif
            guard original == nil else { return }
            do {
                let value = try await profile.load()
                text = value
                original = value
            } catch { message = error.localizedDescription }
        }
    }

    private func displayPath(_ profile: PHPProfile) -> String {
        #if DEBUG
        if sample { return "~/Library/Application Support/DBBrewServer/PHP/\(php.formula)/\(php.version)/php.ini" }
        #endif
        return (profile.ini.path as NSString).abbreviatingWithTildeInPath
    }

    private func save() {
        guard let original, !saving else { return }
        saving = true
        message = nil
        Task {
            defer { saving = false }
            do {
                try await store.savePHPIni(text, replacing: original, for: php)
                dismiss()
            } catch { message = error.localizedDescription }
        }
    }
}
