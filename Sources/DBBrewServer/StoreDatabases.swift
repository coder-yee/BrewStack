import Foundation
import BrewCore

extension Store {
    func databaseProfile(_ item: Instance) -> DatabaseProfile {
        DatabaseProfile(item: item, runtime: runtime(item))
    }

    private func databaseJob(_ item: Instance, title: String,
                             _ work: (DatabaseProfile, Bool) async throws -> Void) async throws {
        guard busy == nil, item.engine.isDatabase, workspace.services.contains(item) else {
            throw Problem(tr("数据库状态已变化，请重新打开。", "The database changed. Reopen the settings."))
        }
        try workspace.validate()
        busy = title
        defer {
            active = visibleProcesses
            busy = nil
            refresh()
        }
        try await work(databaseProfile(item), runner.active.contains(item.id))
    }

    func saveDatabaseConfiguration(_ text: String, replacing old: String, for item: Instance) async throws {
        try await databaseJob(item, title: tr("正在应用配置…", "Applying configuration…")) { profile, running in
            guard let file = profile.config else {
                throw Problem(tr("该数据库没有配置文件。", "This database has no configuration file."))
            }
            guard text != old else { return }
            try file.validate(text)
            try file.replace(text, expecting: old)
            guard running else { return }
            do {
                try await runner.stop(item)
                try await launch(item)
            } catch {
                let failure = error
                do {
                    try file.replace(old, expecting: text)
                    if !runner.active.contains(item.id) { try await launch(item) }
                } catch {
                    throw Problem(tr("未能恢复服务，请检查配置和日志。", "Could not restore service. Check the configuration and log.")
                                  + "\n" + error.localizedDescription)
                }
                throw Problem(tr("未应用新配置，已恢复原文件。", "Original configuration restored.") + "\n" + failure.localizedDescription)
            }
        }
    }

    func saveDatabaseLogin(_ next: DatabaseLogin, replacing old: DatabaseLogin,
                           password: String, currentPassword: String = "", for item: Instance) async throws {
        try await databaseJob(item, title: tr("正在更新账户…", "Updating account…")) { profile, running in
            guard let brew, let prefix = brew.installed(item.formula) else {
                throw Problem(tr("请先安装 \(item.formula)。", "Install \(item.formula) first."))
            }
            try next.validate(engine: item.engine, password: password)
            guard try profile.login() == old else {
                throw Problem(tr("账户已在其他位置修改，请重新打开。", "The account changed. Reopen the settings."))
            }
            if next.mode == .disabled {
                guard old.mode != .disabled else { return }
                guard next.username == (item.engine == .mongodb ? old.username : "") else {
                    throw Problem(tr("账户信息不匹配。", "Account mismatch."))
                }
            }
            let sqlKind = item.engine.databaseKind.flatMap { kind -> DatabaseKind? in
                [.mysql, .mariadb, .postgresql].contains(kind) ? kind : nil
            }
            if let sqlKind {
                try SQLAccount.validate(kind: sqlKind, currentUser: old.username, username: next.username, password: password)
            }
            if !running { try await ServiceGuard.waitForPreviousRun(log: log(item)) }
            // An occupied port must never be mistaken for the temporary MongoDB server.
            if item.engine == .mongodb && !running { try Loopback.check(item.listeningPorts) }
            // Prepare checks the app's data marker before any maintenance task.
            let plan = try profile.prepare(prefix: prefix)
            if item.engine == .mongodb {
                try await changeMongo(profile, plan: plan, running: running, prefix: prefix, brew: brew,
                                      old: old, next: next, currentPassword: currentPassword, password: password)
                return
            }
            if running { try await runner.stop(item) }
            var changes = [DatabaseProfile.Change]()
            var nativeChangeCommitted = false
            do {
                for command in plan.setup { try await runner.execute(command, log: log(item), brew: brew) }
                changes = try profile.record(next, password: password, prefix: prefix, expecting: old)
                if let sqlKind {
                    try await SQLAccount.change(kind: sqlKind, plan: plan, currentUser: old.username,
                                                username: next.username, password: password, runtime: profile.runtime)
                    nativeChangeCommitted = true
                }
                // Materialize the access rules even when the server was idle.
                _ = try profile.prepare(prefix: prefix)
                if running { try await launch(item) }
            } catch {
                if nativeChangeCommitted {
                    throw Problem(tr("账户已更新，启动未完成，请检查运行日志。", "The account was updated. Check the log before starting.")
                                  + "\n" + error.localizedDescription)
                }
                let failure = error
                for change in changes.reversed() { try change.rollback() }
                if running && !runner.active.contains(item.id) { try await launch(item) }
                throw failure
            }
        }
    }

    private func changeMongo(_ profile: DatabaseProfile, plan: LaunchPlan, running: Bool,
                             prefix: URL, brew: Brew, old: DatabaseLogin, next: DatabaseLogin,
                             currentPassword: String, password: String) async throws {
        let item = profile.item
        if !old.username.isEmpty && currentPassword.isEmpty {
            throw Problem(tr("请输入当前 MongoDB 管理员密码。", "Enter the current MongoDB administrator password."))
        }
        // Create the first admin under MongoDB's localhost exception. Passwords
        // are never sent to a server running with access control disabled.
        let temporary = !running || old.mode == .disabled
        if temporary {
            if running {
                try await runner.stop(item)
                try Loopback.check(item.listeningPorts)
            }
            let args = plan.run.arguments + (old.mode == .disabled ? ["--auth"] : [])
            let secured = LaunchPlan(run: Command(plan.run.executable, args))
            do {
                try await runner.start(item, plan: secured, log: log(item), brew: brew)
            } catch {
                try await runner.stop(item)
                throw error
            }
        }
        do {
            if next.mode == .disabled {
                try await MongoAccount.verify(port: item.port, username: old.username, password: currentPassword)
                try await runner.stop(item)
                let changes = try profile.record(next, password: "", prefix: prefix, expecting: old)
                if running {
                    do { try await launch(item) }
                    catch {
                        for change in changes.reversed() { try change.rollback() }
                        throw error
                    }
                }
                return
            }
            let changes = try profile.record(next, password: password, prefix: prefix, expecting: old)
            do {
                if old.mode == .disabled && old.username == next.username && password.utf8.elementsEqual(currentPassword.utf8) {
                    try await MongoAccount.verify(port: item.port, username: old.username, password: currentPassword)
                } else {
                    try await MongoAccount.change(port: item.port, currentUser: old.username.isEmpty ? nil : old.username,
                                                  currentPassword: currentPassword, username: next.username, password: password)
                }
            } catch {
                for change in changes.reversed() { try change.rollback() }
                throw error
            }
            if !running { try await runner.stop(item) }
        } catch {
            if temporary { try await runner.stop(item) }
            if running && old.mode == .account && !runner.active.contains(item.id) { try await launch(item) }
            if running && old.mode == .disabled {
                throw Problem(error.localizedDescription + "\n" + tr("MongoDB 已停止，未自动恢复免密访问。",
                                                                  "MongoDB stopped. Unauthenticated access was not restarted automatically."))
            }
            throw error
        }
    }
}
