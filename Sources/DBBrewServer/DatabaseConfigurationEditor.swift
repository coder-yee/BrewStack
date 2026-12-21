import SwiftUI
import BrewCore

struct DatabaseConfigurationEditor: View {
    @ObservedObject var store: Store
    let item: Instance
    let file: DatabaseConfiguration
    @Environment(\.dismiss) private var dismiss
    @State private var original: String?
    @State private var text = ""
    @State private var error: String?
    @State private var options = false
    @State private var saving = false

    private var running: Bool { store.active.contains(item.id) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Mark(engine: item.engine)
                Text(file.file.lastPathComponent).font(.uiTitle)
                Text(item.name).lineLimit(1).foregroundStyle(Color.muted)
                Spacer()
                Button(tr("可用选项", "Options")) { options = true }
                    .buttonStyle(ControlButton())
                    .popover(isPresented: $options) {
                        ScrollView {
                            Text(file.supportedOptions.joined(separator: "\n"))
                                .font(.uiSmall.monospaced()).textSelection(.enabled).lineSpacing(5)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                        }.frame(width: 324, height: 280)
                    }
                MiniButton(icon: "folder", hint: tr("在 Finder 中显示", "Show in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([file.file])
                }.disabled(original == nil)
            }.padding(18)
            Rule()
            if original != nil {
                PlainConfigurationText(text: $text, editable: !saving)
            } else {
                Spacer()
                if error == nil { ProgressView().controlSize(.small) }
                Spacer()
            }
            Rule()
            HStack(spacing: 10) {
                Button(tr("恢复默认", "Defaults")) { text = file.defaults; error = nil }
                    .buttonStyle(ControlButton()).disabled(saving || original == nil || text == file.defaults)
                if saving {
                    ProgressView().controlSize(.small)
                    Text(store.busy ?? "").lineLimit(1)
                } else if let error {
                    ScrollView {
                        Text(error).font(.uiSmall).foregroundStyle(Color.warning)
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: 46)
                }
                Spacer(minLength: 0)
                Button(tr("取消", "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction).buttonStyle(ControlButton()).disabled(saving)
                Button(running ? tr("保存并重启", "Save & Restart") : tr("保存", "Save")) { save() }
                    .keyboardShortcut("s", modifiers: .command).buttonStyle(ControlButton(primary: true))
                    .disabled(original == nil || text == original || store.busy != nil || saving)
            }.padding(16)
        }
        .frame(width: 670, height: 460).font(.uiBody)
        .foregroundStyle(Color.ink).background(Color.page).interactiveDismissDisabled(saving)
        .task {
            guard original == nil else { return }
            do { text = try file.load(); original = text }
            catch { self.error = error.localizedDescription }
        }
    }

    private func save() {
        guard let original, !saving else { return }
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                try await store.saveDatabaseConfiguration(text, replacing: original, for: item)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
