import Foundation
import Testing
@testable import ForelCore

@Suite struct FreePlanTests {
    @Test func freeAllowsUnlimitedFoldersAndRules() throws {
        let db = try Database(path: ":memory:")
        let folders = (0..<12).map { WatchedFolder(path: "/tmp/folder\($0)", enabled: $0 % 3 != 0, priority: Int64($0)) }
        for folder in folders { try db.insertFolder(folder) }
        let last = try #require(folders.last)
        for index in 0..<50 {
            try db.insertRule(makeRule(folderId: last.id, name: "Rule \(index)", enabled: index % 2 == 0), isPro: false)
        }
        var edited = try #require(db.listRules(folderId: last.id).first)
        edited.name = "Edited in Free"
        try db.updateRule(edited, isPro: false)
        #expect(try db.listFolders().count == 12)
        #expect(try db.listRules(folderId: last.id).count == 50)
        #expect(try db.listRules(folderId: last.id).first?.name == "Edited in Free")
        #expect(try db.executionRules(folderID: last.id, isPro: false).count == 25)
    }

    @Test(arguments: [false, true])
    func sixthRuleRunsInBothPlansAcrossPreviewManualRunAndWatcher(isPro: Bool) throws {
        let dir = TempDir()
        let file = dir.file("input.txt")
        let db = try Database(path: ":memory:")
        let folder = WatchedFolder(path: dir.path)
        try db.insertFolder(folder)
        for index in 0..<6 {
            var rule = makeRule(folderId: folder.id, name: "Rule \(index)", enabled: index == 5)
            rule.priority = Int64(index)
            rule.conditions = [makeCondition(.name, .is, "input.txt", ruleId: rule.id)]
            rule.actions = [makeAction(.rename, .object(["pattern": .string("renamed.txt")]), position: 0, ruleId: rule.id)]
            try db.insertRule(rule, isPro: false)
        }
        let allowed = try db.executionRules(folderID: folder.id, isPro: isPro)
        #expect(allowed.count == 1)
        #expect(RuleEngine.previewFile(path: file, depth: 0, rules: allowed, isPro: isPro) != nil)
        let (_, history) = RuleEngine.run(path: file, depth: 0, rules: allowed, batchId: "manual", root: dir.path, isPro: isPro)
        #expect(history.count == 1)
        #expect(history.first?.status == .applied)
        #expect(!FileManager.default.fileExists(atPath: file))
        try FileManager.default.removeItem(atPath: dir.path + "/renamed.txt")
        _ = dir.file("input.txt")
        let watcher = WatcherCoordinator(db: db)
        watcher.setProAccess(isPro)
        watcher.handle(event: .rescanSubtree(dir.path))
        #expect(try db.listHistory().count == 1)
        #expect(try db.listHistory().first?.status == .applied)
        #expect(!FileManager.default.fileExists(atPath: file))
        #expect(try db.listRules(folderId: folder.id).count == 6)
        #expect(try db.listRules(folderId: folder.id).last?.enabled == true)
    }

    @Test(arguments: [false, true])
    func everyFolderRunsInBothPlansAcrossPreviewManualRunAndWatcher(isPro: Bool) throws {
        let db = try Database(path: ":memory:")
        let dir = TempDir()
        let roots = (0..<5).map { dir.dir("Folder\($0)") }
        for (index, path) in roots.enumerated() {
            try db.insertFolder(WatchedFolder(path: path, priority: Int64(index)))
        }
        let folders = try db.listFolders()
        let usage = MonthlyFileUsageStore()
        let watcher = WatcherCoordinator(db: db, monthlyUsage: usage)
        watcher.setProAccess(isPro)
        for (index, folder) in folders.enumerated() {
            var rule = makeRule(folderId: folder.id, name: "Rename \(index)")
            rule.conditions = [makeCondition(.name, .is, "input.txt", ruleId: rule.id)]
            rule.actions = [makeAction(.rename, .object(["pattern": .string("renamed.txt")]), position: 0, ruleId: rule.id)]
            try db.insertRule(rule, isPro: isPro)
            let allowed = try db.executionRules(folderID: folder.id, isPro: isPro)
            #expect(allowed.count == 1)

            // Dry Run
            let file = dir.file("Folder\(index)/input.txt")
            #expect(RuleEngine.previewFile(path: file, depth: 0, rules: allowed, root: folder.path, isPro: isPro) != nil)
            #expect(FileManager.default.fileExists(atPath: file))

            // Run Now
            let manual = try usage.runWithFreePlan(path: file, depth: 0, rules: allowed, batchId: "manual-\(index)",
                                                   root: folder.path, isPro: isPro)
            #expect(manual.history.first?.status == .applied)
            #expect(!FileManager.default.fileExists(atPath: file))
            try FileManager.default.removeItem(atPath: folder.path + "/renamed.txt")

            // Watcher
            let watched = dir.file("Folder\(index)/input.txt")
            watcher.handle(path: watched)
            #expect(!FileManager.default.fileExists(atPath: watched))
            #expect(FileManager.default.fileExists(atPath: folder.path + "/renamed.txt"))
        }
        #expect(try db.listHistory().count == folders.count)
        #expect(try db.listHistory().allSatisfy { $0.status == .applied })
    }

    @Test(arguments: [ActionKind.importToLibrary])
    func proActionsBlockTheWholeRuleAcrossAllPaths(kind: ActionKind) throws {
        let dir = TempDir()
        let file = dir.file("input.txt")
        let db = try Database(path: ":memory:")
        let folder = WatchedFolder(path: dir.path)
        try db.insertFolder(folder)
        var rule = makeRule(folderId: folder.id, name: "Pro action")
        rule.actions = [
            makeAction(.rename, .object(["pattern": .string("renamed.txt")]), position: 0, ruleId: rule.id),
            makeAction(kind, .object([:]), position: 1, ruleId: rule.id),
        ]
        let feature = try #require(FreePlan.requiredFeature(for: kind))
        #expect(throws: FreePlanError.feature(feature)) { try db.insertRule(rule, isPro: false) }
        try db.insertRule(rule, isPro: true)
        #expect(try db.executionRules(folderID: folder.id, isPro: false).isEmpty)
        #expect(RuleEngine.previewFile(path: file, depth: 0, rules: [rule], isPro: false) == nil)
        #expect(RuleEngine.run(path: file, depth: 0, rules: [rule], batchId: "free", isPro: false).history.isEmpty)
        let watcher = WatcherCoordinator(db: db)
        watcher.setProAccess(false)
        watcher.handle(path: file)
        watcher.handle(event: .rescanSubtree(dir.path))
        #expect(try db.listHistory().isEmpty)
        #expect(FileManager.default.fileExists(atPath: file))
        #expect(!FileManager.default.fileExists(atPath: dir.path + "/renamed.txt"))
        let restored = try #require(db.listRules(folderId: folder.id).first)
        #expect(restored.actions.map(\.kind) == rule.actions.map(\.kind))
        #expect(restored.enabled)
        #expect(throws: FreePlanError.feature(feature)) { try db.updateRule(restored, isPro: false) }
        var draft = restored
        draft.enabled = false
        try db.updateRule(draft, isPro: false)
        #expect(try db.listRules(folderId: folder.id).first?.actions.count == 2)
    }

    @Test(arguments: [false, true], [4, 12])
    func longActionChainsRunInBothPlansAcrossAllPaths(isPro: Bool, actionCount: Int) throws {
        let dir = TempDir()
        let db = try Database(path: ":memory:")
        let folder = WatchedFolder(path: dir.path)
        try db.insertFolder(folder)
        var rule = makeRule(folderId: folder.id, name: "Action chain")
        rule.conditions = [makeCondition(.name, .is, "input.txt", ruleId: rule.id)]
        rule.actions = (0..<actionCount).map { index in
            makeAction(.rename, .object(["pattern": .string("step\(index).txt")]), position: Int64(index), ruleId: rule.id)
        }
        try db.insertRule(rule, isPro: false)
        #expect(try db.executionRules(folderID: folder.id, isPro: isPro).count == 1)
        let file = dir.file("input.txt")
        let preview = try #require(RuleEngine.previewFile(path: file, depth: 0, rules: [rule], isPro: isPro))
        #expect(preview.rules.first?.actions.count == actionCount)
        #expect(FileManager.default.fileExists(atPath: file))
        let manual = RuleEngine.run(path: file, depth: 0, rules: [rule], batchId: "manual", root: dir.path, isPro: isPro)
        #expect(manual.history.count == actionCount)
        #expect(manual.history.allSatisfy { $0.status == .applied })
        try FileManager.default.removeItem(atPath: dir.path + "/step\(actionCount - 1).txt")
        _ = dir.file("input.txt")
        let watcher = WatcherCoordinator(db: db)
        watcher.setProAccess(isPro)
        watcher.handle(event: .rescanSubtree(dir.path))
        #expect(try db.listHistory().count == actionCount)
        #expect(try db.listHistory().allSatisfy { $0.status == .applied })
        #expect(try db.listRules(folderId: folder.id).first?.actions.count == actionCount)
    }

    @Test(arguments: [false, true])
    func scriptsRunInBothPlansAcrossPreviewManualRunAndWatcher(isPro: Bool) throws {
        let dir = TempDir()
        let db = try Database(path: ":memory:")
        let folder = WatchedFolder(path: dir.path)
        try db.insertFolder(folder)
        var rule = makeRule(folderId: folder.id, name: "Script")
        rule.conditions = [makeCondition(.name, .is, "input.txt", ruleId: rule.id)]
        rule.actions = [makeAction(.runScript, .object(["script": .string("printf done > \"$FOREL_FILE.marker\"")]), ruleId: rule.id)]
        try db.insertRule(rule, isPro: isPro)
        rule.name = "Edited script"
        try db.updateRule(rule, isPro: isPro)
        #expect(FreePlan.requiredFeature(for: rule) == nil)
        #expect(try db.executionRules(folderID: folder.id, isPro: isPro).first?.name == rule.name)
        let usage = MonthlyFileUsageStore()
        let file = dir.file("input.txt")
        let marker = file + ".marker"
        #expect(RuleEngine.previewFile(path: file, depth: 0, rules: [rule], isPro: isPro) != nil)
        #expect(!FileManager.default.fileExists(atPath: marker))
        #expect(usage.monthlyFileUsage().processed == 0)
        let manual = try usage.runWithFreePlan(path: file, depth: 0, rules: [rule], batchId: "manual", isPro: isPro)
        #expect(manual.history.first?.status == .applied)
        #expect(FileManager.default.fileExists(atPath: marker))
        #expect(usage.monthlyFileUsage().processed == (isPro ? 0 : 1))
        try FileManager.default.removeItem(atPath: marker)
        let watcher = WatcherCoordinator(db: db, monthlyUsage: usage)
        watcher.setProAccess(isPro)
        watcher.handle(path: file)
        #expect(FileManager.default.fileExists(atPath: marker))
        #expect(try db.listHistory().first?.status == .applied)
        #expect(usage.monthlyFileUsage().processed == (isPro ? 0 : 2))
    }

    @Test(arguments: [false, true])
    func shortcutsAreIncludedInBothPlansAcrossPersistencePreviewAndExecution(isPro: Bool) throws {
        let dir = TempDir()
        let db = try Database(path: ":memory:")
        let folder = WatchedFolder(path: dir.path)
        try db.insertFolder(folder)
        var rule = makeRule(folderId: folder.id, name: "Shortcut")
        rule.actions = [makeAction(.runShortcut, .object([ActionParam.shortcutName: .string("Archive Invoice")]), ruleId: rule.id)]
        try db.insertRule(rule, isPro: isPro)
        #expect(FreePlan.requiredFeature(for: rule) == nil)
        #expect(try db.executionRules(folderID: folder.id, isPro: isPro).first?.actions == rule.actions)
        let file = dir.file("input.txt")
        let preview = try #require(RuleEngine.previewFile(path: file, depth: 0, rules: [rule], isPro: isPro))
        #expect(preview.rules.first?.actions.first?.status == .wouldRun)

        // An unconfigured shortcut is skipped. Exercise execution without
        // launching any of the user's installed Shortcuts.
        rule.actions[0].params = .object([ActionParam.shortcutName: .string("")])
        try db.updateRule(rule, isPro: isPro)
        let manual = RuleEngine.run(path: file, depth: 0, rules: [rule], batchId: "manual", isPro: isPro)
        #expect(manual.matched == [rule.name])
        #expect(manual.history.first?.actionKind == .runShortcut)
        #expect(manual.history.first?.status == .skipped)
        let watcher = WatcherCoordinator(db: db)
        watcher.setProAccess(isPro)
        watcher.handle(path: file)
        #expect(try db.listHistory().first?.actionKind == .runShortcut)
        #expect(try db.listHistory().first?.status == .skipped)
        #expect(FileManager.default.fileExists(atPath: file))
    }

}
