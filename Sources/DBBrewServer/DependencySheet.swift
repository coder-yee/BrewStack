import SwiftUI
import BrewCore

struct DependencyStatus: View {
    let report: DependencyReport
    let review: () -> Void

    private var message: String {
        if report.proxyIssue != nil { return tr("代理连接失败", "Proxy unavailable") }
        if !report.upgrades.isEmpty { return tr("依赖版本冲突，已保护现有版本", "Dependency conflict. Existing versions are unchanged.") }
        if report.needsInstall {
            let count = report.installs.count
            return tr("\(count) 项依赖待补齐", count == 1 ? "1 missing dependency" : "\(count) missing dependencies")
        }
        if !report.issues.isEmpty { return tr("部分服务依赖未能检测", "Some dependencies could not be checked") }
        if !report.reused.isEmpty { return tr("已复用本机依赖", "Using installed dependencies") }
        return tr("服务依赖已就绪", "Service dependencies are ready")
    }

    var body: some View {
        let warning = report.proxyIssue != nil || !report.upgrades.isEmpty
        HStack(spacing: 10) {
            Image(systemName: warning ? "exclamationmark.triangle" : "shippingbox")
                .foregroundStyle(warning ? Color.warning : Color.brew)
            Text(message).font(.uiBody.weight(.medium))
            Spacer()
            if warning || report.needsInstall || !report.issues.isEmpty || !report.reused.isEmpty {
                Button(tr("查看依赖", "Review Dependencies"), action: review).buttonStyle(ControlButton())
            }
        }.padding(.horizontal, 24).frame(height: 52).background(Color.panel)
    }
}

struct DependencySheet: View {
    let report: DependencyReport
    let install: () -> Void
    let recheck: () -> Void
    @Environment(\.dismiss) private var dismiss

    private var canInstall: Bool {
        report.needsInstall && report.proxyIssue == nil && report.upgrades.isEmpty
    }

    private var summary: String {
        if let issue = report.proxyIssue { return issue }
        if !report.upgrades.isEmpty {
            return tr("依赖版本冲突，已阻止安装。已有版本和软链接保持不变。",
                      "A version conflict blocked installation. Existing versions and symlinks are unchanged.")
        }
        if canInstall {
            if report.usesLocalRecipe {
                return tr("通过本机 Homebrew 的 dbbrew/local 配方从源码补齐缺少的组件，保留已有版本和软链接。",
                          "Build missing components with the dbbrew/local tap in your existing Homebrew. Existing versions and links stay in place.")
            }
            return tr("只补齐缺少的依赖，不更改已有版本和软链接。",
                      "Install only missing dependencies. Existing versions and symlinks stay unchanged.")
        }
        return report.issues.isEmpty
            ? tr("所有依赖均已就绪。", "All required dependencies are available.")
            : tr("请检查下列跳过的公式，然后重新检测。", "Review the skipped formulas below, then check again.")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 9) {
                    Image(systemName: "shippingbox").foregroundStyle(Color.brew).accessibilityHidden(true)
                    Text(tr("Homebrew 依赖", "Homebrew Dependencies"))
                }.font(.uiTitle).accessibilityAddTraits(.isHeader)
                Text(summary).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
            }.padding(.horizontal, 24).padding(.vertical, 20)
            if !report.installs.isEmpty || !report.upgrades.isEmpty || !report.reused.isEmpty || !report.issues.isEmpty {
                Rule()
                ViewThatFits(in: .vertical) {
                    details.fixedSize(horizontal: false, vertical: true)
                    ScrollView { details }.frame(height: 320)
                }.frame(maxHeight: 320)
            }
            Rule()
            HStack(spacing: 8) {
                Spacer()
                Button(tr("取消", "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction).buttonStyle(ControlButton())
                Button(tr("重新检测", "Recheck")) {
                    dismiss()
                    recheck()
                }.buttonStyle(ControlButton(primary: !canInstall))
                if canInstall {
                    Button(tr("补齐依赖", "Install Missing Dependencies")) {
                        dismiss()
                        install()
                    }.buttonStyle(ControlButton(primary: true))
                }
            }.padding(.horizontal, 24).frame(height: 60).background(Color.panel)
        }
        .frame(width: 516).fixedSize(horizontal: false, vertical: true)
        .font(.uiBody).foregroundStyle(Color.ink).background(Color.page)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 15) {
            group(tr("复用", "Reused"), icon: "checkmark.circle", values: report.reused)
            group(tr("缺少依赖", "Missing"), icon: "plus.circle", values: report.installs)
            group(tr("已保护", "Kept unchanged"), icon: "lock.shield", values: report.upgrades)
            group(tr("关联服务", "Required by"), icon: "link", values: report.affected)
            if !report.issues.isEmpty {
                if !report.affected.isEmpty || !report.reused.isEmpty || !report.installs.isEmpty || !report.upgrades.isEmpty { Rule() }
                group(tr("已跳过", "Skipped"), icon: "exclamationmark.triangle", values: report.issues, warning: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 24).padding(.vertical, 18)
    }

    @ViewBuilder private func group(_ title: String, icon: String, values: [String], warning: Bool = false) -> some View {
        if !values.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                HStack(spacing: 7) {
                    Image(systemName: icon).frame(width: 16).accessibilityHidden(true)
                        .foregroundStyle(warning ? Color.warning : Color.brew)
                    Text(title).font(.uiBody.weight(.semibold))
                }.frame(width: 136, alignment: .leading)
                Text(values.joined(separator: warning ? "\n" : tr("、", ", ")))
                    .font(warning ? .uiSmall : .uiBody.monospaced())
                    .foregroundStyle(warning ? Color.muted : Color.ink)
                    .lineSpacing(4).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
    }
}
