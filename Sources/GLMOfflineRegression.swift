import Cocoa
import CryptoKit
import SQLite3
import Security
import LocalAuthentication

enum GLMOfflineRegression {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private static func expect(_ value: @autoclosure () -> Bool, _ message: String) throws {
        if !value() { throw Failure(description: message) }
    }

    static func run() -> Int32 {
        let root = GLMPreviewMode.scratchDirectory
            .appendingPathComponent("GlmUsage-self-test-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            try testResetCardPresentation(now: now)
            try testFlowDesign()
            try testFlowTransitions(at: now)
            try testUnifiedUsage(root: root)
            try testTransportBoundaries(now: now)

            for flag in ["--preview", "--preview-screenshot", "--preview-update-test", "--preview-quota-history",
                         "--preview-background=solid", "--preview-future"] {
                try expect(GLMPreviewMode(arguments: [flag]).enabled, "standalone preview flag must stay offline")
            }
            let historyPreview = GLMPreviewMode(arguments: ["--preview-quota-history-test"])
            try expect(historyPreview.enabled && historyPreview.testingPopover && historyPreview.autoOpen && historyPreview.popover
                       && historyPreview.testsKeyboard && !GLMPreviewMode(arguments: ["--preview-popover"]).testsKeyboard
                       && !GLMPreviewMode(arguments: []).testsKeyboard,
                       "popover tests must start offline and auto-open")
            try expect(!GLMPreviewMode(arguments: ["--once"]).enabled && GLMPreviewMode(arguments: [], previewBundle: true).enabled,
                       "production and preview bundle modes")
            let refreshPreview = GLMPreviewMode(arguments: ["--preview-refresh-test"])
            try expect(refreshPreview.enabled && refreshPreview.testingPopover && refreshPreview.autoOpen && !refreshPreview.testsKeyboard,
                       "refresh preview must be an offline auto-open popover test")

            let interactionSuite = "GLMInteractionTest.\(UUID().uuidString)"
            let interactionDefaults = UserDefaults(suiteName: interactionSuite)!
            defer { interactionDefaults.removePersistentDomain(forName: interactionSuite) }
            try expect(GLMPanelHoverPreference.load(from: interactionDefaults)
                       && GLMHoverPrivacyPreference.load(from: interactionDefaults),
                       "hover and privacy preferences must both default on")
            interactionDefaults.set(false, forKey: GLMHoverPrivacyPreference.defaultsKey)
            try expect(!GLMHoverPrivacyPreference.load(from: interactionDefaults)
                       && GLMPanelHoverPreference.load(from: interactionDefaults),
                       "privacy preference must be independent of hover activation")
            interactionDefaults.set(false, forKey: GLMPanelHoverPreference.defaultsKey)
            try expect(!GLMPanelHoverPreference.load(from: interactionDefaults)
                       && !GLMHoverPrivacyPreference.load(from: interactionDefaults),
                       "hover preference round trip")

            var manualState = GLMManualRefreshState()
            let manualFirst = manualState.begin()
            try expect(manualState.isActive && !manualState.showsBusy && manualState.pending == [.quota, .slow],
                       "manual refresh must lock immediately without an immediate spinner")
            try expect(manualState.revealBusy(token: manualFirst)
                       && !manualState.complete(.quota, token: manualFirst) && manualState.isActive,
                       "busy delay or dual-channel completion")
            try expect(!manualState.complete(.slow, token: manualFirst + 100)
                       && manualState.complete(.slow, token: manualFirst)
                       && !manualState.isActive && !manualState.showsBusy,
                       "stale completion or dual-channel release")
            let manualSecond = manualState.begin()
            try expect(!manualState.revealBusy(token: manualFirst)
                       && !manualState.timeout(token: manualFirst)
                       && manualState.activeToken == manualSecond,
                       "old busy/timeout task touched the replacement session")
            try expect(manualState.timeout(token: manualSecond) && !manualState.isActive
                       && manualState.pending.isEmpty && !manualState.showsBusy,
                       "timeout must only release state")
            let manualThird = manualState.begin()
            manualState.invalidate()
            try expect(!manualState.complete(.quota, token: manualThird) && !manualState.isActive,
                       "invalidated manual callback remained effective")

            let receiptReset = now.addingTimeInterval(3_600)
            func receiptBaseline(_ connection: UInt64, _ five: Double?, _ week: Double?) -> GLMRefreshQuotaBaseline {
                GLMRefreshQuotaBaseline(connection: connection,
                    fiveHour: five.map { GLMRefreshQuotaWindow(percentText: Fmt.pct($0 / 100), resetAt: receiptReset, limit: 100) },
                    week: week.map { GLMRefreshQuotaWindow(percentText: Fmt.pct($0 / 100), resetAt: receiptReset, limit: 100) })
            }
            let receiptBefore = receiptBaseline(3, 80, 60)
            try expect(GLMRefreshReceipt.comparing(before: receiptBefore,
                       after: receiptBaseline(3, 75, 60), hasFailures: false)?.text == "5H 80% → 75%"
                       && GLMRefreshReceipt.comparing(before: receiptBefore,
                       after: receiptBaseline(3, 80, 55), hasFailures: false)?.text == "7D 60% → 55%",
                       "single-window refresh receipts")
            try expect(GLMRefreshReceipt.comparing(before: receiptBefore, after: receiptBefore,
                       hasFailures: false)?.text == "额度无变化"
                       && GLMRefreshReceipt.comparing(before: receiptBefore,
                       after: receiptBaseline(3, 75, 55), hasFailures: false)?.text == "额度已更新",
                       "unchanged and multi-window receipts")
            try expect(GLMRefreshReceipt.comparing(before: receiptBefore,
                       after: receiptBaseline(4, 75, 60), hasFailures: false) == nil
                       && GLMRefreshReceipt.comparing(before: receiptBefore,
                       after: receiptBaseline(3, nil, 60), hasFailures: false) == nil
                       && GLMRefreshReceipt.comparing(before: receiptBefore,
                       after: receiptBaseline(3, 75, 60), hasFailures: true) == nil,
                       "receipt must require same connection, valid windows and no failures")
            let tiny = receiptBaseline(3, 0.2, 0.9)
            try expect(GLMRefreshReceipt.comparing(before: tiny,
                       after: receiptBaseline(3, 0, 0.9), hasFailures: false)?.text == "5H <1% → 0%"
                       && GLMRefreshReceipt.comparing(before: tiny,
                       after: receiptBaseline(3, 0.2, 0), hasFailures: false)?.text == "7D <1% → 0%"
                       && GLMRefreshReceipt.comparing(before: tiny,
                       after: receiptBaseline(3, 0.8, 0.9), hasFailures: false)?.text == "额度无变化",
                       "refresh receipts must distinguish <1% from 0% without inventing changes within <1%")
            try expect(GLMRefreshReceipt.comparing(before: receiptBefore,
                       after: receiptBaseline(3, 75, 55), hasFailures: false)?.changedWindows == [.fiveHour, .sevenDay],
                       "both changed percentages must be emphasized")
            let sensitiveFailure = GLMRefreshFailureItem(category: "5H 额度",
                error: "Authorization: Bearer fixture-secret", lastSuccess: "12:00")
            let ordinaryFailure = GLMRefreshFailureItem(category: "MCP", error: "模拟失败", lastSuccess: nil)
            let failureSummary = GLMRefreshFailureSummary(items: [sensitiveFailure, sensitiveFailure, ordinaryFailure])
            try expect(failureSummary?.items.count == 2
                       && failureSummary?.details.contains("敏感详情已隐藏") == true
                       && failureSummary?.details.contains("fixture-secret") == false
                       && failureSummary?.details.contains("Bearer") == false
                       && failureSummary?.details.contains("最后成功 从未") == true
                       && GLMRefreshFailureSummary(items: [ordinaryFailure]) == nil,
                       "failure summary deduplication, sanitization and single-item boundary")

            try expect(GLMHistoryAdapter.operationResult(.init(used: true, error: nil, retryable: false)) == .confirmedUsed &&
                       GLMHistoryAdapter.operationResult(.init(used: false, error: nil, retryable: true)) == .unknown &&
                       GLMHistoryAdapter.operationResult(.init(used: false, error: nil, retryable: false)) == .rejected,
                       "reset evidence mapping must preserve existing protocol")
            let typedFixture = CredStore.resolvePlanCredentialTyped(envValue: "fixture-key", record: [:])
            try expect(typedFixture.key == "fixture-key" && typedFixture.mode == .apiKey,
                       "environment credential must be an API Key")
            let fakeWeek = LimitEntry(label: "7D", isFiveHour: false, limit: 10000, used: 4300,
                                      remaining: 5700, usedRatio: 0.43, reset: now.addingTimeInterval(1000))
            var historyFresh = UsageData()
            try expect(GLMHistoryAdapter.observation(historyFresh, requestStartedAt: now, observedAt: now) == nil,
                       "missing fresh week must not sample")
            historyFresh.week = fakeWeek; historyFresh.weekWarning = "fixture warning"
            try expect(GLMHistoryAdapter.observation(historyFresh, requestStartedAt: now, observedAt: now) == nil,
                       "warning week must not sample")
            historyFresh.weekWarning = nil
            try expect(GLMHistoryAdapter.observation(historyFresh, requestStartedAt: now, observedAt: now)?.remainingCredits == 5700,
                       "valid week not captured")

            let heartbeatDelivery = DispatchQueue(label: "GlmUsage.self-test.history-delivery")
            var heartbeatSnapshots: [GLMQuotaCycleSnapshot] = []
            var heartbeatWrites = 0
            let heartbeatCoordinator = GLMQuotaCycleCoordinator(
                root: root.appendingPathComponent("history-heartbeat"),
                writer: { _, _ in heartbeatWrites += 1 }, deliveryQueue: heartbeatDelivery,
                deliver: { heartbeatSnapshots.append($0) })
            heartbeatCoordinator.activate(.apiKey("fixture-heartbeat"))
            func observeHeartbeat(_ seconds: Double, resetJitter: Double = 0) {
                let time = now.addingTimeInterval(seconds)
                let observation = GLMQuotaObservation(requestStartedAt: time.addingTimeInterval(-1),
                    observedAt: time, limitCredits: 10000, reportedUsedCredits: 4300,
                    remainingCredits: 5700, resetAt: now.addingTimeInterval(604800 + resetJitter), planLevel: "PRO")
                let token = heartbeatCoordinator.capture(requestStartedAt: observation.requestStartedAt)!
                heartbeatCoordinator.observe(observation, token: token)
                heartbeatCoordinator.drain(); heartbeatDelivery.sync {}
            }
            observeHeartbeat(0)
            observeHeartbeat(10, resetJitter: 1)
            try expect(heartbeatWrites == 1, "reset jitter alone must not force history writes")
            observeHeartbeat(300)
            let lastHeartbeat = heartbeatDelivery.sync { heartbeatSnapshots.last?.state.current?.lastObservation.observedAt }
            try expect(heartbeatWrites == 2 && lastHeartbeat == now.addingTimeInterval(300),
                       "unchanged quota heartbeat must update the UI observation timestamp")

            let recoveryCases: [(String?, String?, GLMConnectionRecovery.Action)] = [
                (nil, nil, .none), ("HTTP 500", nil, .none), ("request timed out", nil, .none),
                (CredStore.keychainUnavailableMessage, nil, .unlock),
                (CredStore.v2LockedMessage, nil, .unlock), (nil, CredStore.v2LockedMessage, .unlock),
                (CredStore.missingPlanMessage, nil, .settings), (CredStore.newCredentialMessage, nil, .settings),
                ("HTTP 401", nil, .settings), ("HTTP 403", nil, .settings)]
            for (quota, reset, action) in recoveryCases {
                try expect(GLMConnectionRecovery.action(quotaError: quota, resetError: reset) == action,
                           "connection recovery route must distinguish authorization from transient failures")
            }

            try expect(GLMNumber.finite(nil) == nil, "missing numeric value became zero")
            try expect(GLMNumber.finite(true) == nil, "boolean numeric value was accepted")
            try expect(GLMNumber.finite(Double.nan) == nil && GLMNumber.finite(Double.infinity) == nil,
                       "non-finite numeric value was accepted")
            try expect(GLMNumber.integer(2.5) == nil && GLMNumber.integer("9223372036854775808") == nil,
                       "fractional or out-of-range integer was accepted")

            let quotaFixture: [String: Any] = ["level": "pro", "limits": [
                ["type": "CREDIT_LIMIT", "unit": 3, "number": 5, "usage": 100,
                 "currentValue": "NaN", "remaining": 50, "percentage": 50],
                ["type": "CREDIT_LIMIT", "unit": 6, "number": 7, "usage": 400,
                 "currentValue": 100, "remaining": 300, "percentage": 25,
                 "nextResetTime": now.addingTimeInterval(3_600).timeIntervalSince1970 * 1000]
            ]]
            let fixtureURL = root.appendingPathComponent("quota.json")
            try JSONSerialization.data(withJSONObject: quotaFixture).write(to: fixtureURL)
            let decoded = try JSONSerialization.jsonObject(with: Data(contentsOf: fixtureURL)) as! [String: Any]
            let partial = Fetcher.parseQuota(decoded, error: nil, now: now)
            try expect(partial.fiveHour == nil && partial.fiveHourError != nil,
                       "invalid 5H quota was not rejected")
            try expect(partial.week?.used == 100 && partial.weekError == nil,
                       "valid 7D quota was discarded with invalid 5H")
            // 超额用尽（currentValue > usage）是服务端合法状态：应保留窗口并显示 100% 已用
            // （周窗 number==1 是真实接口实测值，见下方 roundedQuotaJSON 注释）
            let overUsed = Fetcher.parseQuota(["limits": [
                ["type": "CREDIT_LIMIT", "unit": 6, "number": 1, "usage": 60_000,
                 "currentValue": 60_004, "remaining": 0, "percentage": 100]
            ]], error: nil, now: now)
            try expect(overUsed.week?.usedRatio == 1 && overUsed.week?.remaining == 0
                       && overUsed.weekError == nil,
                       "over-quota (currentValue > usage) window was rejected")

            let badReset = Fetcher.parseQuota(["limits": [
                ["type": "CREDIT_LIMIT", "unit": 3, "number": 5, "usage": 100,
                 "currentValue": 20, "remaining": 80, "percentage": 20, "nextResetTime": "bad"],
                ["type": "CREDIT_LIMIT", "unit": 6, "number": 7, "usage": 400,
                 "currentValue": 100, "remaining": 300, "percentage": 25]
            ]], error: nil, now: now)
            try expect(badReset.fiveHour?.remaining == 80 && badReset.fiveHour?.reset == nil
                       && (badReset.fiveHourWarning?.contains("nextResetTime") ?? false)
                       && badReset.fiveHourError == nil && badReset.weekError == nil && badReset.weekWarning == nil, "bad reset suppressed quota or contaminated other window")
            let warningFresh = GLMFreshness.apply(fresh: badReset.fiveHour, failure: badReset.fiveHourError,
                old: nil, oldLastOK: nil, oldError: "previous failure", now: now)
            try expect(warningFresh.value != nil && warningFresh.lastOK == now && warningFresh.error == nil,
                       "valid quota with reset warning was treated as a failed refresh")
            // 2026-11-04 实际接口的脱敏额度字段：两窗口均有效，不应出现橙色异常提示。
            let roundedQuotaJSON = """
            {"limits":[
              {"type":"CREDIT_LIMIT","unit":3,"number":5,"usage":2000,
               "currentValue":0,"remaining":1999,"percentage":1},
              {"type":"CREDIT_LIMIT","unit":6,"number":1,"usage":10000,
               "currentValue":2961,"remaining":7038,"percentage":29}
            ]}
            """
            let roundedQuota = try JSONSerialization.jsonObject(with: Data(roundedQuotaJSON.utf8)) as! [String: Any]
            let rounded = Fetcher.parseQuota(roundedQuota, error: nil, now: now)
            try expect(rounded.fiveHour?.remaining == 1999 && rounded.week?.remaining == 7038
                       && rounded.fiveHourWarning == nil && rounded.weekWarning == nil
                       && rounded.fiveHourError == nil && rounded.weekError == nil,
                       "server-rounded 5H/7D quota fields caused false warnings")
            try expect(abs((rounded.fiveHour?.usedRemainingRatio ?? -1) - 0.9995) < 0.000001
                       && abs((rounded.week?.usedRemainingRatio ?? -1) - 0.7038) < 0.000001,
                       "rounded quota did not preserve remaining-credit progress")
            // limits 里的非对象行不能拖累有效窗口；缺失窗口仍保留上次成功值，不产生新历史。
            do {
                guard let rows = roundedQuota["limits"] as? [[String: Any]], rows.count == 2 else {
                    throw Failure(description: "invalid quota test fixture")
                }
                let mixed = Fetcher.parseQuota(["limits": [rows[0], NSNull(), rows[1]]],
                                               error: nil, now: now)
                try expect(mixed.fiveHour?.remaining == 1999 && mixed.week?.remaining == 7038
                           && mixed.fiveHourError == nil && mixed.weekError == nil && mixed.quotaError == nil,
                           "a malformed extra row discarded valid quota windows")
                let fiveOnly = Fetcher.parseQuota(["limits": [NSNull(), rows[0]]], error: nil, now: now)
                let lastWeekOK = now.addingTimeInterval(-120)
                let retainedWeek = GLMFreshness.apply(fresh: fiveOnly.week, failure: fiveOnly.weekError,
                    old: fakeWeek, oldLastOK: lastWeekOK, oldError: nil, now: now)
                try expect(fiveOnly.fiveHour?.remaining == 1999 && fiveOnly.fiveHourError == nil
                           && fiveOnly.week == nil && fiveOnly.weekError != nil && fiveOnly.quotaError == nil
                           && retainedWeek.value?.remaining == fakeWeek.remaining && retainedWeek.lastOK == lastWeekOK
                           && retainedWeek.error != nil
                           && GLMHistoryAdapter.observation(fiveOnly, requestStartedAt: now, observedAt: now) == nil,
                           "missing week was treated as a fresh quota or affected the 5H window")
                var validWeek = rows[1]
                validWeek["nextResetTime"] = now.addingTimeInterval(3_600).timeIntervalSince1970 * 1_000
                let weekOnly = Fetcher.parseQuota(["limits": [validWeek, NSNull()]], error: nil, now: now)
                try expect(weekOnly.fiveHour == nil && weekOnly.fiveHourError != nil && weekOnly.weekError == nil
                           && GLMHistoryAdapter.observation(weekOnly, requestStartedAt: now, observedAt: now)?.remainingCredits == 7038,
                           "malformed sibling prevented a valid weekly history sample")
                let invalidList = Fetcher.parseQuota(["limits": [NSNull(), "bad"]], error: nil, now: now)
                try expect(invalidList.fiveHour == nil && invalidList.week == nil && invalidList.quotaError != nil,
                           "a quota response with no valid row was accepted")
            }
            for (remaining, percentage, warned) in [(80.0, 20.0, false), (79.0, 20.4, false),
                                                      (80.0, 19.0, false), (80.0, 21.0, false),
                                                      (80.0, 18.99, true), (80.0, 21.01, true),
                                                      (10.0, 20.0, true), (80.0, 80.0, true)] {
                let value = Fetcher.parseQuota(["limits": [["type": "CREDIT_LIMIT", "unit": 3, "number": 5,
                    "usage": 100, "currentValue": 20, "remaining": remaining, "percentage": percentage]]], error: nil, now: now)
                let ratioMatches = value.fiveHour.map { abs($0.usedRemainingRatio - remaining / 100) < 0.000001 } ?? false
                let hasWarning = value.fiveHourWarning?.contains("inconsistent") ?? false
                try expect(ratioMatches && value.fiveHourError == nil && hasWarning == warned,
                           "quota rounding tolerance hid an inconsistency or raised a false warning")
            }
            let reverse = Fetcher.parseQuota(["limits": [
                ["type": "CREDIT_LIMIT", "unit": 3, "number": 5, "usage": 100,
                 "currentValue": 0, "remaining": 100, "percentage": 0],
                ["type": "CREDIT_LIMIT", "unit": 6, "number": 7, "usage": 400,
                 "currentValue": 10, "remaining": 390, "percentage": true]
            ]], error: nil, now: now)
            try expect(reverse.fiveHour?.usedRatio == 0, "valid zero-use quota was rejected")
            try expect(reverse.week == nil && reverse.weekError != nil,
                       "invalid percentage was treated as zero")
            let missing = Fetcher.parseQuota([:], error: nil, now: now)
            try expect(missing.fiveHour == nil && missing.week == nil
                       && missing.fiveHourError != nil && missing.weekError != nil,
                       "missing quota windows were reported as success")
            for field in ["usage", "currentValue", "remaining"] {
                var row: [String: Any] = ["type": "CREDIT_LIMIT", "unit": 3, "number": 5,
                    "usage": 100, "currentValue": 20, "remaining": 80, "percentage": 20]
                row[field] = 1e100
                let oversized = Fetcher.parseQuota(["limits": [row]], error: nil, now: now)
                try expect(oversized.fiveHour == nil && oversized.fiveHourError != nil,
                           "oversized quota \(field) was accepted")
            }
            try expect(Fmt.credits(1e100) == "超出范围"
                       && Fmt.credits(Double(Int.max)) == "超出范围"
                       && Fmt.credits(1234) != "超出范围"
                       && Fmt.count(1e100) == "超出范围",
                       "credit/count formatting overflowed or changed normal values")

            try expect(Fetcher.parseModelUsage(["totalUsage": ["totalTokensUsage": 0,
                "totalModelCallCount": 0]])?.totalTokens == 0,
                "valid zero model usage was rejected")
            try expect(Fetcher.parseModelUsage(["totalUsage": ["totalTokensUsage": true,
                "totalModelCallCount": 2]]) == nil, "invalid model token count became zero")
            try expect(Fetcher.parseModelUsage(["totalUsage": ["totalTokensUsage": 10]]) == nil,
                       "missing model call count became zero")
            for count: Any in [1e100, Double(Int.max), 1.5] {
                try expect(Fetcher.parseModelUsage(["totalUsage": ["totalTokensUsage": 10,
                    "totalModelCallCount": count]]) == nil,
                    "oversized or fractional model call count was accepted")
            }
            try expect(Fetcher.parseModelUsage(["totalUsage": ["totalTokensUsage": 10,
                "totalModelCallCount": 3]])?.totalCalls == 3,
                "valid model call count changed")
            // 重名模型行 = 协议异常：与 parseTimeline 同口径整体拒绝，不双计展示
            try expect(Fetcher.parseModelUsage([
                "totalUsage": ["totalTokensUsage": 10, "totalModelCallCount": 3],
                "modelSummaryList": [["modelName": "glm-a", "totalTokens": 5],
                                     ["modelName": "glm-a", "totalTokens": 7]]
            ]) == nil, "duplicate model rows were accepted in modelSummaryList")

            // 临时 SQLite 覆盖真实读取 → 周期总量/模型合并 → 日图的整条补统计路径。
            let startPlanPath = root.appendingPathComponent("zcode.sqlite").path
            var fixtureDB: OpaquePointer?
            try expect(sqlite3_open(startPlanPath, &fixtureDB) == SQLITE_OK, "cannot create usage fixture")
            defer { sqlite3_close(fixtureDB) }
            let calendar = Calendar.current
            let todayStart = calendar.startOfDay(for: now)
            let yesterdayStart = calendar.date(byAdding: .day, value: -1, to: todayStart)!
            let sevenStart = GLMLocalModelStats.Period.sevenDays.windowStart(now: now)
            let thirtyStart = GLMLocalModelStats.Period.thirtyDays.windowStart(now: now)
            func insertUsage(_ id: Int, _ date: Date, _ provider: String, _ model: String,
                             _ status: String, _ reported: String, _ computed: Int) throws {
                let sql = """
                    INSERT INTO model_usage VALUES (\(id), \(Int64(date.timeIntervalSince1970 * 1_000)),
                    '\(provider)', '\(model)', '\(status)', \(reported), \(computed));
                    """
                try expect(sqlite3_exec(fixtureDB, sql, nil, nil, nil) == SQLITE_OK, "cannot insert usage fixture")
            }
            try expect(sqlite3_exec(fixtureDB, """
                CREATE TABLE model_usage (id INTEGER PRIMARY KEY, started_at INTEGER, provider_id TEXT,
                    model_id TEXT, status TEXT, provider_total_tokens INTEGER, computed_total_tokens INTEGER);
                """, nil, nil, nil) == SQLITE_OK, "cannot create usage table")
            try insertUsage(1, todayStart, "account:bigmodel-start-plan", "glm-5.3-flash", "completed", "100", 900)
            try insertUsage(2, now, "builtin:bigmodel-start-plan", "GLM-5.3-Flash", "error", "NULL", 40)
            try insertUsage(3, yesterdayStart, "account:bigmodel-start-plan", "GLM-5.3-Flash", "completed", "200", 200)
            try insertUsage(4, sevenStart.addingTimeInterval(-1), "account:bigmodel-start-plan", "GLM-5.3", "completed", "300", 300)
            try insertUsage(5, thirtyStart.addingTimeInterval(-1), "account:bigmodel-start-plan", "GLM-5.3", "completed", "400", 400)
            try insertUsage(6, now, "account:bigmodel-individual-coding-plan", "GLM-5.3-Flash", "completed", "9999", 9999)
            try insertUsage(7, now, "account:zai-start-plan", "GLM-5.3-Flash", "completed", "9999", 9999)
            try insertUsage(8, now, "account:bigmodel-start-plan", "GLM-5.3-Flash", "running", "9999", 9999)
            try insertUsage(9, now, "account:bigmodel-start-plan", "GLM-5.3-Flash", "cancelled", "NULL", 0)
            try insertUsage(10, now.addingTimeInterval(1), "account:bigmodel-start-plan", "GLM-5.3-Flash", "completed", "9999", 9999)
            let startPlan = try GLMStartPlanUsage.load(from: thirtyStart, to: now, databasePath: startPlanPath)
            let officialUsage = ModelUsage(totalTokens: 10, totalCalls: 1, byModel: [("GLM-5.3-Flash", 10)])
            let mergedToday = startPlan.merging(officialUsage, from: todayStart, to: now)
            try expect(mergedToday.totalTokens == 150 && mergedToday.totalCalls == 3
                       && mergedToday.byModel.count == 1 && mergedToday.byModel[0].name == "GLM-5.3-Flash"
                       && mergedToday.byModel[0].tokens == 150,
                       "Start Plan today/provider filtering/cache accounting/model merge changed")
            let mergedSeven = startPlan.merging(officialUsage, from: sevenStart, to: now)
            let mergedThirty = startPlan.merging(officialUsage, from: thirtyStart, to: now)
            try expect(mergedSeven.totalTokens == 350 && mergedSeven.totalCalls == 4
                       && mergedThirty.totalTokens == 650 && mergedThirty.totalCalls == 5,
                       "Start Plan rolling window boundaries changed")
            try expect(startPlan.merging(officialUsage, from: todayStart, to: now).totalTokens == 150,
                       "refresh counted Start Plan more than once")
            let mergedDays = startPlan.merging([GLMDayBucket(day: yesterdayStart, tokens: 20),
                                                GLMDayBucket(day: todayStart, tokens: nil)])
            try expect(mergedDays[0].tokens == 220 && mergedDays[1].tokens == nil,
                       "Start Plan daily merge lost a day or fabricated complete missing data")
            let oldestDay = calendar.startOfDay(for: thirtyStart)
            try expect(startPlan.merging([GLMDayBucket(day: oldestDay, tokens: 0)])[0].tokens == 0,
                       "start of a 30-day calendar window included the preceding day")
            let missingStartPlan = try GLMStartPlanUsage.load(from: thirtyStart, to: now,
                databasePath: root.appendingPathComponent("missing.sqlite").path)
            try expect(missingStartPlan.records.isEmpty, "missing optional ZCode database was rejected")
            try expect(sqlite3_exec(fixtureDB, "DROP TABLE model_usage", nil, nil, nil) == SQLITE_OK,
                       "cannot prepare older ZCode fixture")
            let olderStartPlan = try GLMStartPlanUsage.load(from: thirtyStart, to: now, databasePath: startPlanPath)
            try expect(olderStartPlan.records.isEmpty, "older ZCode broke existing server usage")
            try expect(sqlite3_exec(fixtureDB, "CREATE TABLE model_usage (unrecognized TEXT)", nil, nil, nil) == SQLITE_OK,
                       "cannot prepare incompatible ZCode fixture")
            var rejectedStartPlanSchema = false
            do { _ = try GLMStartPlanUsage.load(from: thirtyStart, to: now, databasePath: startPlanPath) }
            catch { rejectedStartPlanSchema = true }
            try expect(rejectedStartPlanSchema, "unreadable Start Plan silently became zero")

            // ---- 本机模型速度/缓存命中（GLMLocalModelStats）：计划口径 11 项回归，fixture 全在临时目录 ----
            // 数据事实与口径见 GLMLocalModelStats 头注（docs/plans/2026-11-15-speed-cache-cards.md）。
            // 11 项断言对照：
            //  1 加权 decode tps 精确（毫秒→秒换算）          6 命中率加权精确（Σcache_read/Σinput）
            //  2 cancelled/running 行不进样本与分母           7 input≤0 行不进分母（含 cache_read>0 的负 input 行）
            //  3 first_token NULL 行只计请求数               8 无缓存活动 → nil（—）而非 0%；全窗无活动 → 整体也 nil
            //  4 completed≤first 行剔除、不产生除零          9 缺 cache 列 → 抛错；缺表/缺库 → 空快照
            //  5 大小写模型合并、显示名保留首现              10 毫秒时间戳与 startOfDay 日界、周期外行不进统计
            //  11 单连接批量读三周期与逐周期独立 load 逐字节一致（口径红线）
            // 固定 UTC 时间可能正好落在本地午夜，导致日内样本晚于查询截止时间。
            let statsNow = todayStart.addingTimeInterval(12 * 3600)
            let statsPath = root.appendingPathComponent("local-stats.sqlite").path
            var statsFixtureDB: OpaquePointer?
            try expect(sqlite3_open(statsPath, &statsFixtureDB) == SQLITE_OK, "cannot create local stats fixture")
            defer { sqlite3_close(statsFixtureDB) }
            try expect(sqlite3_exec(statsFixtureDB, """
                CREATE TABLE model_usage (id INTEGER PRIMARY KEY, started_at INTEGER, model_id TEXT, status TEXT,
                    cancelled_by_user INTEGER, output_tokens INTEGER, first_token_at INTEGER, completed_at INTEGER,
                    time_to_first_token_ms INTEGER, input_tokens INTEGER,
                    cache_read_input_tokens INTEGER, cache_creation_input_tokens INTEGER, provider_id TEXT);
                """, nil, nil, nil) == SQLITE_OK, "cannot create local stats table")
            func insertStats(_ id: Int, _ startedAt: Date, _ model: String, _ status: String, _ cancelled: Int,
                             _ output: Int, _ firstToken: Date?, _ completed: Date?, _ ttft: Int?,
                             _ input: Int, _ cacheRead: Int, _ cacheCreation: Int) throws {
                func ms(_ date: Date?) -> String { date.map { String(Int64($0.timeIntervalSince1970 * 1000)) } ?? "NULL" }
                let sql = """
                    INSERT INTO model_usage VALUES (\(id), \(Int64(startedAt.timeIntervalSince1970 * 1000)),
                        '\(model)', '\(status)', \(cancelled), \(output), \(ms(firstToken)), \(ms(completed)),
                        \(ttft.map(String.init) ?? "NULL"), \(input), \(cacheRead), \(cacheCreation), 'account:bigmodel-start-plan');
                    """
                try expect(sqlite3_exec(statsFixtureDB, sql, nil, nil, nil) == SQLITE_OK,
                           "cannot insert local stats row \(id)")
            }
            // 全部行落在今天自然日内（相对 todayStart 秒级偏移），保证与机器时区无关
            let statsT0 = todayStart.addingTimeInterval(60)
            // 1：speed-a 两行 1000tok/10000ms + 640tok/6000ms → 1000×1640/16000 = 102.5（单请求平均同为 90/102.5 混淆，用 5 继续区分）
            try insertStats(1, statsT0, "speed-a", "completed", 0, 1000, statsT0, statsT0.addingTimeInterval(10), 2300, 400, 384, 0)
            try insertStats(2, statsT0.addingTimeInterval(10), "speed-a", "completed", 0, 640, statsT0, statsT0.addingTimeInterval(6), 3900, 160, 0, 0)
            // 5：GLM-5.3（首现）+ glm-5.3 合并；1000tok/10s 与 480tok/6s → 加权 92.5 ≠ 单请求平均 90
            try insertStats(3, statsT0.addingTimeInterval(20), "GLM-5.3", "completed", 0, 1000, statsT0, statsT0.addingTimeInterval(10), 2300, 400, 384, 0)
            try insertStats(4, statsT0.addingTimeInterval(30), "glm-5.3", "completed", 0, 480, statsT0, statsT0.addingTimeInterval(6), 500, 60, 0, 0)
            // 2：cancelled_by_user=1 与 status='running' 行（999/888 不得进任何合计）
            try insertStats(5, statsT0.addingTimeInterval(40), "GLM-5.3", "completed", 1, 999, statsT0, statsT0.addingTimeInterval(1), 100, 999, 999, 0)
            try insertStats(6, statsT0.addingTimeInterval(50), "GLM-5.3", "running", 0, 888, statsT0, statsT0.addingTimeInterval(1), 100, 888, 0, 0)
            // 3：first_token NULL 只计请求；4：completed==first 与 completed<first 剔除（ttft 0/负值也不进均值）
            try insertStats(7, statsT0.addingTimeInterval(60), "k3.1-pro", "completed", 0, 200, nil, nil, nil, 100, 0, 0)
            try insertStats(8, statsT0.addingTimeInterval(70), "k3.1-pro", "completed", 0, 300, statsT0, statsT0, 0, 0, 0, 0)
            try insertStats(9, statsT0.addingTimeInterval(80), "k3.1-pro", "completed", 0, 50, statsT0.addingTimeInterval(2), statsT0.addingTimeInterval(1), -5, 0, 0, 0)
            // 6/7：claude 命中率 760/1000=0.76；input=0 与 input=-5（带 cache_read 44）的行不进分母/分子
            try insertStats(10, statsT0.addingTimeInterval(90), "claude-sonnet-5-5", "completed", 0, 800, statsT0, statsT0.addingTimeInterval(8), 6400, 1000, 760, 40)
            try insertStats(11, statsT0.addingTimeInterval(100), "claude-sonnet-5-5", "completed", 0, 10, statsT0, statsT0.addingTimeInterval(0.1), 10, 0, 0, 0)
            try insertStats(12, statsT0.addingTimeInterval(110), "claude-sonnet-5-5", "completed", 0, 0, nil, nil, nil, -5, 44, 0)
            // 8：deepseek 整窗无缓存活动 → 命中率 nil；creation-only 模型是真实 0%（与 — 严格区分）
            try insertStats(13, statsT0.addingTimeInterval(120), "deepseek-flash", "completed", 0, 0, nil, nil, nil, 284_000, 0, 0)
            try insertStats(14, statsT0.addingTimeInterval(130), "creation-only", "completed", 0, 0, nil, nil, nil, 70, 0, 15)
            // 10：todayStart 整点行准入、todayStart−1ms 行只进滚动 7 天窗；now 整点行准入（to 边界含端点）
            try insertStats(15, todayStart, "boundary-model", "completed", 0, 10, todayStart, todayStart.addingTimeInterval(1), 100, 20, 0, 0)
            try insertStats(16, todayStart.addingTimeInterval(-0.001), "boundary-model", "completed", 0, 20,
                            todayStart.addingTimeInterval(-1), todayStart.addingTimeInterval(-0.5), 200, 30, 0, 0)
            try insertStats(17, statsNow, "GLM-5.3", "completed", 0, 0, nil, nil, nil, 0, 0, 0)

            let todayStats = try GLMLocalModelStats.load(from: todayStart, to: statsNow, databasePath: statsPath, calendar: calendar)
            try expect(todayStats.rows.count == 7, "local stats model grouping changed")
            let speedA = todayStats.rows.first { $0.name == "speed-a" }
            // 1. 已知两组行 → decode tps 精确等于 1000×1640/16000 = 102.5（毫秒→秒换算正确），TTFT 均值 3100ms
            try expect(speedA?.requests == 2 && speedA?.decodeSamples == 2 && speedA?.decodeTps == 102.5
                       && speedA?.avgTtftMs == 3100,
                       "local stats weighted decode tps/ttft changed")
            for badSpeed in [Double.infinity, .nan, .greatestFiniteMagnitude] {
                let invalid = GLMLocalModelStats.ModelRow(name: "invalid", requests: 1, decodeSamples: 1,
                    decodeTps: badSpeed, avgTtftMs: nil, outputTokens: 1, inputTokens: 0, cacheReadTokens: 0, cacheHitRate: nil)
                try expect(GLMLocalModelStats.speedStat(invalid).speed == "—", "invalid speed must not trap")
            }
            let glmMerged = todayStats.rows.first { $0.name == "GLM-5.3" }
            // 2. cancelled_by_user=1 与 running 行不进样本与分母（999/888 未计入任何合计）
            // 5. GLM-5.3 与 glm-5.3 合并一组，显示名保留先出现者；加权 1000×1480/16000 = 92.5 ≠ 平均 90
            try expect(glmMerged?.name == "GLM-5.3" && glmMerged?.requests == 3 && glmMerged?.decodeSamples == 2
                       && glmMerged?.decodeTps == 92.5 && glmMerged?.avgTtftMs == 1400
                       && glmMerged?.inputTokens == 460 && glmMerged?.cacheReadTokens == 384,
                       "cancelled/running rows leaked into local stats or the case-insensitive model merge broke")
            let k3 = todayStats.rows.first { $0.name == "k3.1-pro" }
            // 3/4. first_token NULL 行只计请求数不进样本；completed≤first 行被剔除，不产生除零（tps/ttft 均 nil）
            try expect(k3?.requests == 3 && k3?.decodeSamples == 0 && k3?.decodeTps == nil
                       && k3?.avgTtftMs == nil && k3?.outputTokens == 550,
                       "first_token NULL or completed<=first rows broke the sample guards")
            let claude = todayStats.rows.first { $0.name == "claude-sonnet-5-5" }
            // 6. 加权命中率精确 = 760/1000；7. input=0 与 input=-5 行不进任何分母/分子
            try expect(claude?.requests == 3 && claude?.decodeTps == 100 && claude?.avgTtftMs == 3205
                       && claude?.inputTokens == 1000 && claude?.cacheReadTokens == 760
                       && claude?.cacheHitRate == 0.76,
                       "cache hit rate weighting or the input<=0 denominator guard changed")
            let deepseek = todayStats.rows.first { $0.name == "deepseek-flash" }
            // 8a. 整窗无任何 cache_read>0/cache_creation>0 → 命中率 nil（显示 —），不是 0%
            try expect(deepseek?.cacheHitRate == nil && deepseek?.inputTokens == 284_000,
                       "cache-free model must keep hit rate nil (—), not 0%")
            let creationOnly = todayStats.rows.first { $0.name == "creation-only" }
            // 8b. 仅有 cache_creation>0 的模型有缓存活动 → 真实 0%，与 — 严格区分
            try expect(creationOnly?.cacheHitRate == 0.0 && creationOnly?.inputTokens == 70,
                       "creation-only cache activity must be a real 0%, distinct from —")
            let boundaryToday = todayStats.rows.first { $0.name == "boundary-model" }
            // 10a. todayStart 整点行（from 边界含端点）准入；todayStart−1ms 行不进今天窗口
            try expect(boundaryToday?.requests == 1 && boundaryToday?.decodeSamples == 1
                       && boundaryToday?.decodeTps == 10,
                       "millisecond day boundary or window filtering changed")
            // 整体行 = 全模型合计比值（加权，非平均）：1528/286210
            try expect(todayStats.overall?.requests == 14 && todayStats.overall?.inputTokens == 286_210
                       && todayStats.overall?.cacheReadTokens == 1528
                       && todayStats.overall?.cacheHitRate == 1528.0 / 286_210.0,
                       "overall cache hit rate must be the all-model weighted ratio")
            let sevenStats = try GLMLocalModelStats.load(from: GLMLocalModelStats.Period.sevenDays.windowStart(now: statsNow), to: statsNow,
                                                         databasePath: statsPath, calendar: calendar)
            let boundarySeven = sevenStats.rows.first { $0.name == "boundary-model" }
            // 10b. 滚动 7 天窗含昨日尾行（todayStart−1ms）：两行 30tok/1500ms → 20.0，TTFT 均值 150ms
            try expect(boundarySeven?.requests == 2 && boundarySeven?.decodeSamples == 2
                       && boundarySeven?.decodeTps == 20 && boundarySeven?.avgTtftMs == 150,
                       "rolling 7-day window lost the previous day's tail")
            // 11. 单次 SQL 扫描批量读三周期（生产 planWindows 路径）：与逐周期独立 load
            //     逐字节一致（同库同查询同累计，口径红线）
            let batchedStats = try GLMLocalModelStats.loadAll(now: statsNow, databasePath: statsPath, calendar: calendar)
            let thirtyStats = try GLMLocalModelStats.load(from: GLMLocalModelStats.Period.thirtyDays.windowStart(now: statsNow), to: statsNow,
                                                          databasePath: statsPath, calendar: calendar)
            try expect(batchedStats.count == 3 && batchedStats[.today] == todayStats
                       && batchedStats[.sevenDays] == sevenStats && batchedStats[.thirtyDays] == thirtyStats,
                       "single-connection batched stats must match per-period loads byte for byte")
            // 11b. 跨周期大小写首现不同 + 边界时间戳精确匹配（独立 fixture，证明三累加器互不污染 order/displayName）
            let multiPeriodPath = root.appendingPathComponent("local-stats-multi-period.sqlite").path
            var multiPeriodDB: OpaquePointer?
            try expect(sqlite3_open(multiPeriodPath, &multiPeriodDB) == SQLITE_OK, "cannot create multi-period stats fixture")
            defer { sqlite3_close(multiPeriodDB) }
            try expect(sqlite3_exec(multiPeriodDB, """
                CREATE TABLE model_usage (id INTEGER PRIMARY KEY, started_at INTEGER, model_id TEXT, status TEXT,
                    cancelled_by_user INTEGER, output_tokens INTEGER, first_token_at INTEGER, completed_at INTEGER,
                    time_to_first_token_ms INTEGER, input_tokens INTEGER,
                    cache_read_input_tokens INTEGER, cache_creation_input_tokens INTEGER, provider_id TEXT);
                """, nil, nil, nil) == SQLITE_OK, "cannot create multi-period stats table")
            func insertMulti(_ id: Int, _ startedAt: Date, _ model: String, _ output: Int, _ input: Int) throws {
                let ts = Int64(startedAt.timeIntervalSince1970 * 1000)
                let sql = """
                    INSERT INTO model_usage VALUES (\(id), \(ts), '\(model)', 'completed', 0, \(output),
                        \(ts), \(ts + 1000), 500, \(input), \(input / 2), 0, 'account:bigmodel-start-plan');
                    """
                try expect(sqlite3_exec(multiPeriodDB, sql, nil, nil, nil) == SQLITE_OK, "cannot insert multi-period row \(id)")
            }
            let sevenStartDay = calendar.startOfDay(for: GLMLocalModelStats.Period.sevenDays.windowStart(now: statsNow, calendar: calendar))
            let thirtyStartDay = calendar.startOfDay(for: GLMLocalModelStats.Period.thirtyDays.windowStart(now: statsNow, calendar: calendar))
            // 30d 边界外（-1ms）与边界整点（首现 lowercase "glm-5"）
            try insertMulti(1, thirtyStartDay.addingTimeInterval(-0.001), "out-of-window", 50, 100)
            try insertMulti(2, thirtyStartDay, "glm-5", 100, 200)
            // 7d 边界外（-1ms，仅进 30d）与边界整点（7d 首现 Title Case "Glm-5"）
            try insertMulti(3, sevenStartDay.addingTimeInterval(-0.001), "edge-30d-only", 60, 120)
            try insertMulti(4, sevenStartDay, "Glm-5", 200, 400)
            // today 边界外（-1ms，进 7d/30d）与边界整点（today 首现 UPPER "GLM-5"）
            try insertMulti(5, todayStart.addingTimeInterval(-0.001), "edge-7d-only", 70, 140)
            try insertMulti(6, todayStart, "GLM-5", 300, 600)
            let multiBatch = try GLMLocalModelStats.loadAll(now: statsNow, databasePath: multiPeriodPath, calendar: calendar)
            let multiToday = try GLMLocalModelStats.load(from: GLMLocalModelStats.Period.today.windowStart(now: statsNow, calendar: calendar), to: statsNow, databasePath: multiPeriodPath, calendar: calendar)
            let multiSeven = try GLMLocalModelStats.load(from: GLMLocalModelStats.Period.sevenDays.windowStart(now: statsNow, calendar: calendar), to: statsNow, databasePath: multiPeriodPath, calendar: calendar)
            let multiThirty = try GLMLocalModelStats.load(from: GLMLocalModelStats.Period.thirtyDays.windowStart(now: statsNow, calendar: calendar), to: statsNow, databasePath: multiPeriodPath, calendar: calendar)
            try expect(multiBatch[.today] == multiToday
                       && multiBatch[.sevenDays] == multiSeven
                       && multiBatch[.thirtyDays] == multiThirty,
                       "single-scan loadAll diverged from independent load on cross-period case/boundary fixture")
            try expect(multiBatch[.thirtyDays]?.rows.first(where: { $0.name.lowercased() == "glm-5" })?.name == "glm-5"
                       && multiBatch[.sevenDays]?.rows.first(where: { $0.name.lowercased() == "glm-5" })?.name == "Glm-5"
                       && multiBatch[.today]?.rows.first(where: { $0.name.lowercased() == "glm-5" })?.name == "GLM-5",
                       "each period must preserve its own first-seen model displayName casing")
            try expect(multiBatch[.thirtyDays]?.rows.contains(where: { $0.name == "out-of-window" }) == false
                       && multiBatch[.sevenDays]?.rows.contains(where: { $0.name == "edge-30d-only" }) == false
                       && multiBatch[.today]?.rows.contains(where: { $0.name == "edge-7d-only" }) == false,
                       "period lower-bound timestamps leaked across windows")
            // 8c. 全部模型无缓存活动 → 整体行命中率也为 nil（独立 fixture 库）
            let overallNilPath = root.appendingPathComponent("local-stats-overall-nil.sqlite").path
            var overallNilDB: OpaquePointer?
            try expect(sqlite3_open(overallNilPath, &overallNilDB) == SQLITE_OK, "cannot create overall-nil fixture")
            defer { sqlite3_close(overallNilDB) }
            let overallNilMs = Int64(todayStart.timeIntervalSince1970 * 1000)
            try expect(sqlite3_exec(overallNilDB, """
                CREATE TABLE model_usage (id INTEGER PRIMARY KEY, started_at INTEGER, model_id TEXT, status TEXT,
                    cancelled_by_user INTEGER, output_tokens INTEGER, first_token_at INTEGER, completed_at INTEGER,
                    time_to_first_token_ms INTEGER, input_tokens INTEGER,
                    cache_read_input_tokens INTEGER, cache_creation_input_tokens INTEGER, provider_id TEXT);
                INSERT INTO model_usage VALUES (1, \(overallNilMs), 'm-x', 'completed', 0, 0, NULL, NULL, NULL, 80, 0, 0, 'account:bigmodel-start-plan'),
                                               (2, \(overallNilMs), 'm-y', 'completed', 0, 0, NULL, NULL, NULL, 40, 0, 0, 'account:bigmodel-start-plan');
                """, nil, nil, nil) == SQLITE_OK, "cannot seed overall-nil fixture")
            let overallNilStats = try GLMLocalModelStats.load(from: todayStart, to: statsNow, databasePath: overallNilPath, calendar: calendar)
            try expect(overallNilStats.rows.allSatisfy { $0.cacheHitRate == nil }
                       && overallNilStats.overall?.cacheHitRate == nil
                       && overallNilStats.overall?.inputTokens == 120,
                       "a cache-free window must keep the overall hit rate nil")
            // 9. 缺 cache 列的 fixture → 抛错（不静默置零）；缺表/缺库 → 空快照
            try expect(sqlite3_exec(statsFixtureDB, "DROP TABLE model_usage", nil, nil, nil) == SQLITE_OK,
                       "cannot prepare missing-table local stats fixture")
            let missingTableStats = try GLMLocalModelStats.load(from: todayStart, to: statsNow, databasePath: statsPath, calendar: calendar)
            try expect(missingTableStats.rows.isEmpty && missingTableStats.overall == nil,
                       "missing local stats table must be an empty snapshot")
            let missingTableBatch = try GLMLocalModelStats.loadAll(now: statsNow, databasePath: statsPath, calendar: calendar)
            try expect(missingTableBatch.count == 3
                       && missingTableBatch.values.allSatisfy { $0.rows.isEmpty && $0.overall == nil },
                       "missing local stats table must batch-load as empty snapshots")
            try expect(sqlite3_exec(statsFixtureDB, "CREATE TABLE model_usage (unrecognized TEXT)", nil, nil, nil) == SQLITE_OK,
                       "cannot prepare incompatible local stats fixture")
            var rejectedStatsSchema = false
            do { _ = try GLMLocalModelStats.load(from: todayStart, to: statsNow, databasePath: statsPath, calendar: calendar) }
            catch { rejectedStatsSchema = true }
            try expect(rejectedStatsSchema, "unreadable local stats silently became zero")
            var rejectedBatchSchema = false
            do { _ = try GLMLocalModelStats.loadAll(now: statsNow, databasePath: statsPath, calendar: calendar) }
            catch { rejectedBatchSchema = true }
            try expect(rejectedBatchSchema, "unreadable local stats silently became zero (batched)")
            let missingStatsFile = try GLMLocalModelStats.load(from: todayStart, to: statsNow,
                databasePath: root.appendingPathComponent("missing-local-stats.sqlite").path, calendar: calendar)
            try expect(missingStatsFile.rows.isEmpty, "missing local stats database was rejected")
            let missingStatsBatch = try GLMLocalModelStats.loadAll(now: statsNow,
                databasePath: root.appendingPathComponent("missing-local-stats.sqlite").path, calendar: calendar)
            try expect(missingStatsBatch.count == 3 && missingStatsBatch.values.allSatisfy { $0.rows.isEmpty },
                       "missing local stats database must batch-load as empty snapshots")

            // ---- status.json 写盘器（GLMStatusWriter）：临时根 + 注入时钟/写入器，不读真实 status.json ----
            // 断言对照：原子替换、心跳窗口内内容去重、内容变化立即写、≥60s 心跳必写并刷新时间戳、
            // 写盘异常不崩不污染指纹、写盘进行中新快照合并为「待写最新」不排队多次。
            // 等待排空必须用 waitForIdle：排空块在提交块内异步排期，直接 queue.sync 会排在它之前。
            var statusClock = Date(timeIntervalSince1970: 1_800_000_000)
            func statusPayload(updatedAt: String, marker: String) -> [String: Any] {
                ["updatedAt": updatedAt, "lastAttemptAt": updatedAt, "line1": "5H 42%", "marker": marker,
                 "lastSuccess": ["fiveHour": updatedAt, "week": updatedAt, "tools30d": "fixed"],
                 "stale": ["fiveHour": false, "week": false],
                 "resetCards": ["5h:2026-01-02 00:00"], "pendingResets": ["k2", "k1"]]
            }
            var statusWrites: [(updatedAt: String, lastAttemptAt: String, marker: String)] = []
            let statusWriter = GLMStatusWriter(directory: root.appendingPathComponent("status-writer").path,
                queue: DispatchQueue(label: "GlmUsage.self-test.status"), clock: { statusClock },
                performWrite: { data, _ in
                    let json = (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
                    statusWrites.append((json["updatedAt"] as? String ?? "",
                                         json["lastAttemptAt"] as? String ?? "", json["marker"] as? String ?? ""))
                })
            // 1. 首次提交即写盘
            statusWriter.submit(.init(payload: statusPayload(updatedAt: "T0", marker: "a")))
            try expect(statusWriter.waitForIdle() && statusWrites.count == 1,
                       "status writer must persist the first submission")
            // 2. 心跳窗口内余额未变，尝试时间和两个额度窗口的成功时间同步推进。
            statusClock = statusClock.addingTimeInterval(10)
            statusWriter.submit(.init(payload: statusPayload(updatedAt: "T10", marker: "a")))
            try expect(statusWriter.waitForIdle() && statusWrites.count == 1,
                       "unchanged status payload within the heartbeat window must be deduplicated")
            let healthy = statusPayload(updatedAt: "T10", marker: "a")
            for field in [["fiveHour": "", "week": "T10", "tools30d": "fixed"],
                          ["fiveHour": "T10", "week": "T10", "tools30d": "new"]] {
                var changed = healthy
                changed["lastSuccess"] = field
                try expect(GLMStatusWriter.normalizedData(of: changed) != GLMStatusWriter.normalizedData(of: healthy),
                           "loss of quota success or slow refresh must be persisted")
            }
            var failedStatus = healthy
            failedStatus["errors"] = ["week": "HTTP 503"]
            var otherFailure = failedStatus
            otherFailure["lastSuccess"] = ["fiveHour": "T10", "week": "T8", "tools30d": "fixed"]
            try expect(GLMStatusWriter.normalizedData(of: failedStatus) != GLMStatusWriter.normalizedData(of: otherFailure),
                       "the real last success of an errored quota must remain observable")
            // 3. 内容变化 → 立即写
            statusWriter.submit(.init(payload: statusPayload(updatedAt: "T10", marker: "b")))
            try expect(statusWriter.waitForIdle() && statusWrites.count == 2
                       && statusWrites[1].marker == "b" && statusWrites[1].updatedAt == "T10",
                       "changed status payload must write immediately")
            // 4. 距上次成功写盘 ≥60s 心跳必写，并以最新快照刷新时间戳字段
            statusClock = statusClock.addingTimeInterval(61)
            statusWriter.submit(.init(payload: statusPayload(updatedAt: "T72", marker: "b")))
            try expect(statusWriter.waitForIdle() && statusWrites.count == 3 && statusWrites[2].updatedAt == "T72"
                       && statusWrites[2].lastAttemptAt == "T72",
                       "60s heartbeat must rewrite the timestamp fields for liveness")
            // 5. 心跳后窗口内再次去重（心跳时刻按成功写盘重置）
            statusClock = statusClock.addingTimeInterval(5)
            statusWriter.submit(.init(payload: statusPayload(updatedAt: "T77", marker: "b")))
            try expect(statusWriter.waitForIdle() && statusWrites.count == 3,
                       "post-heartbeat unchanged payload must be deduplicated again")
            let releaseWrite = DispatchSemaphore(value: 0)
            let writing = DispatchSemaphore(value: 0)
            let blockedWriter = GLMStatusWriter(directory: root.path, performWrite: { _, _ in
                writing.signal()
                _ = releaseWrite.wait(timeout: .now() + 2)
            })
            blockedWriter.submit(.init(payload: healthy))
            try expect(writing.wait(timeout: .now() + 3) == .success, "blocked write did not start")
            let earlyCompletion = blockedWriter.waitForIdle(timeout: 0.02)
            releaseWrite.signal()
            try expect(!earlyCompletion && blockedWriter.waitForIdle(), "shutdown must time out without blocking on disk")
            // 6. 默认写入器：真实落盘可读、去重跳过时不改写文件（updatedAt 保留旧值）
            let realStatusDir = root.appendingPathComponent("status-writer-real").path
            let realWriter = GLMStatusWriter(directory: realStatusDir,
                queue: DispatchQueue(label: "GlmUsage.self-test.status-real"), clock: { statusClock })
            func readRealStatus() -> [String: Any] {
                (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: realStatusDir + "/status.json")))
                    as? [String: Any]) ?? [:]
            }
            realWriter.submit(.init(payload: statusPayload(updatedAt: "R1", marker: "real")))
            try expect(realWriter.waitForIdle()
                       && readRealStatus()["marker"] as? String == "real"
                       && readRealStatus()["updatedAt"] as? String == "R1",
                       "default status writer must persist readable JSON in the temp root")
            let fileAttributes = try FileManager.default.attributesOfItem(atPath: realStatusDir + "/status.json")
            try expect((fileAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o600,
                       "status.json must only be readable by its owner")
            realWriter.submit(.init(payload: statusPayload(updatedAt: "R2", marker: "real")))
            try expect(realWriter.waitForIdle() && readRealStatus()["updatedAt"] as? String == "R1",
                       "deduplicated submit must not touch status.json")
            // 已持有的旧文件句柄仍读到完整旧 JSON，新打开的路径读到新值。
            let previousReader = try FileHandle(forReadingFrom: URL(fileURLWithPath: realStatusDir + "/status.json"))
            realWriter.submit(.init(payload: statusPayload(updatedAt: "R3", marker: "changed")))
            try expect(realWriter.waitForIdle() && readRealStatus()["updatedAt"] as? String == "R3",
                       "new readers must see the changed file")
            let previousJSON = try JSONSerialization.jsonObject(with: previousReader.readToEnd() ?? Data()) as? [String: Any]
            try previousReader.close()
            try expect(previousJSON?["updatedAt"] as? String == "R1", "status writer must replace, not truncate, the existing file")
            // 7. 写盘异常不崩、不污染指纹：失败后同内容再次提交按原样重试并成功
            struct StatusWriteBoom: Error {}
            var statusFailures = 0
            let flakyWriter = GLMStatusWriter(directory: root.appendingPathComponent("status-writer-flaky").path,
                queue: DispatchQueue(label: "GlmUsage.self-test.status-flaky"), clock: { statusClock },
                performWrite: { _, _ in
                    if statusFailures == 0 { statusFailures += 1; throw StatusWriteBoom() }
                    statusFailures += 1
                })
            flakyWriter.submit(.init(payload: statusPayload(updatedAt: "F1", marker: "flaky")))
            try expect(flakyWriter.waitForIdle() && statusFailures == 1,
                       "status write failure must be swallowed, not crash")
            flakyWriter.submit(.init(payload: statusPayload(updatedAt: "F1", marker: "flaky")))
            try expect(flakyWriter.waitForIdle() && statusFailures == 2,
                       "failed status write must retry on the next submit")
            // 8. 写盘进行中到来的新快照合并为「待写最新」：首写阻塞期间连提 3 次 → 总写 2 次（首 + 最新）
            let mergeQueue = DispatchQueue(label: "GlmUsage.self-test.status-merge")
            let mergeEntered = DispatchSemaphore(value: 0)
            let mergeGate = DispatchSemaphore(value: 0)
            let mergeDone = DispatchSemaphore(value: 0)
            var mergePayloads: [String] = []
            var mergeWriteCount = 0
            let mergeWriter = GLMStatusWriter(directory: root.appendingPathComponent("status-writer-merge").path,
                queue: mergeQueue, clock: { statusClock },
                performWrite: { data, _ in
                    let json = (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
                    mergePayloads.append(json["marker"] as? String ?? "")
                    mergeWriteCount += 1
                    if mergeWriteCount == 1 { mergeEntered.signal(); mergeGate.wait() }
                    if mergeWriteCount == 2 { mergeDone.signal() }
                })
            mergeWriter.submit(.init(payload: statusPayload(updatedAt: "M0", marker: "m-first")))
            _ = mergeEntered.wait(timeout: .now() + 5)   // 等首次写盘真正进入并阻塞
            mergeWriter.submit(.init(payload: statusPayload(updatedAt: "M1", marker: "m-2")))
            mergeWriter.submit(.init(payload: statusPayload(updatedAt: "M2", marker: "m-3")))
            mergeWriter.submit(.init(payload: statusPayload(updatedAt: "M3", marker: "m-latest")))
            mergeGate.signal()
            _ = mergeDone.wait(timeout: .now() + 5)
            mergeQueue.sync {}
            try expect(mergePayloads == ["m-first", "m-latest"],
                       "in-flight status writes must coalesce pending snapshots into the latest one")

            let visibleModels = TokenModelList.visible([
                (name: "GLM-5.3", tokens: 13_980_000),
                (name: "GLM-5.3-Flash", tokens: 39_830_000),
                (name: "GLM-4.6", tokens: 0)
            ])
            try expect(visibleModels.map { $0.name } == ["GLM-5.3-Flash", "GLM-5.3"]
                       && visibleModels.map { $0.tokens } == [39_830_000, 13_980_000],
                       "token model sorting or zero filter changed")
            let singleModel = TokenModelList.visible([(name: "GLM-5.3", tokens: 5_000)])
            try expect(singleModel.count == 1 && singleModel.first?.name == "GLM-5.3"
                       && singleModel.first?.tokens == 5_000,
                       "single visible model was changed")
            try expect(TokenModelList.visible([]).isEmpty
                       && TokenModelList.visible([(name: "GLM-4.6", tokens: 0)]).isEmpty,
                       "empty or all-zero model list produced detail rows")
            try expect(Fetcher.parseToolUsage(["totalUsage": ["totalNetworkSearchCount": 1,
                "totalWebReadMcpCount": Double.nan]]) == nil, "invalid MCP statistic became zero")
            for count: Any in [1e100, Double(Int.max), 1.5] {
                try expect(Fetcher.parseToolUsage(["totalUsage": ["totalNetworkSearchCount": count,
                    "totalWebReadMcpCount": 2]]) == nil,
                    "oversized or fractional MCP count was accepted")
            }
            try expect(Fetcher.parseToolUsage(["totalUsage": ["totalNetworkSearchCount": 0,
                "totalWebReadMcpCount": 2]])?.networkSearch == 0,
                "valid zero MCP count was rejected")

            let cardPayload: [String: Any] = [
                "available_five_hour_resets": [
                    ["expire_at": now.addingTimeInterval(-1).timeIntervalSince1970 * 1000],
                    ["expire_at": now.addingTimeInterval(3_600).timeIntervalSince1970 * 1000]
                ],
                "available_week_resets": ["invalid row"]
            ]
            let cards = Fetcher.parseResetCards(cardPayload, now: now)
            try expect(cards.fiveHour?.count == 1 && cards.fiveHourError == nil,
                       "expired card was counted or valid list rejected")
            try expect(cards.week == nil && cards.weekError != nil,
                       "malformed week-card list was accepted as empty")
            let missingCards = Fetcher.parseResetCards(["error": "upstream"], now: now)
            try expect(missingCards.fiveHour == nil && missingCards.week == nil
                       && missingCards.fiveHourError != nil && missingCards.weekError != nil,
                       "missing card containers were accepted as an empty response")
            let emptyCards = Fetcher.parseResetCards(["available_five_hour_resets": [],
                "available_week_resets": []], now: now)
            try expect(emptyCards.fiveHour?.isEmpty == true && emptyCards.week?.isEmpty == true
                       && emptyCards.fiveHourError == nil && emptyCards.weekError == nil,
                       "valid empty card lists were not accepted")
            try expect(GLMFreshness.availableCards([now.addingTimeInterval(-1), now.addingTimeInterval(30)],
                now: now).count == 1, "expired cached card remained available")
            try expect(ResetCards(fiveHour: [now.addingTimeInterval(-1), now.addingTimeInterval(30)],
                                  week: [now.addingTimeInterval(60), now]).availableCount(now: now) == 2,
                       "reset card count included expired cards or missed a type")
            try expect(ResetCards(fiveHour: [], week: []).availableCount(now: now) == 0,
                       "empty reset card count was not zero")
            try expect(ResetCards(fiveHour: nil, week: [now.addingTimeInterval(30)]).availableCount(now: now) == nil,
                       "incomplete reset card data was counted as a total")

            // 使用重置卡响应解析：成功 / 明确拒绝不可重试 / 5xx 可重试 / code==0 缺 used=结果未知必须可重试
            let useOK = Fetcher.parseResetUseResponse(["code": 0, "data": ["used": true]], httpStatus: 200)
            try expect(useOK.used && useOK.error == nil && !useOK.retryable,
                       "successful reset use response was rejected")
            for json in [#"{"code":0,"data":{"used":1}}"#, #"{"code":0,"data":{"used":"true"}}"#,
                         #"{"data":{"used":true}}"#, #"{"code":false,"data":{"used":true}}"#] {
                let obj = try JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
                let result = Fetcher.parseResetUseResponse(obj, httpStatus: 200)
                try expect(!result.used && result.retryable, "malformed reset response must retain original request")
            }
            let useRejected = Fetcher.parseResetUseResponse(["code": 40_001, "msg": "no available reset"], httpStatus: 200)
            try expect(!useRejected.used && !useRejected.retryable
                       && useRejected.error == "暂无可用重置卡 · code 40001",
                       "definitive reset use rejection was treated as retryable")
            let noStatus = Fetcher.parseResetUseResponse(["code": 0, "data": ["used": true]], httpStatus: nil)
            try expect(!noStatus.used && noStatus.retryable, "unknown HTTP status must preserve the request")
            let timeout = Fetcher.parseResetUseResponse(["code": 40001], httpStatus: 408)
            try expect(!timeout.used && timeout.retryable, "timeout must preserve the original reset request")
            let use5xx = Fetcher.parseResetUseResponse([:], httpStatus: 502)
            try expect(!use5xx.used && use5xx.retryable, "5xx reset use response was not retryable")
            let useNoFlag = Fetcher.parseResetUseResponse(["code": 0, "data": [String: Any]()], httpStatus: 200)
            try expect(!useNoFlag.used && useNoFlag.retryable,
                       "code==0 without used=true must stay retryable (unknown outcome)")
            let useFalseFlag = Fetcher.parseResetUseResponse(["code": 0, "data": ["used": false]], httpStatus: 200)
            try expect(!useFalseFlag.used && useFalseFlag.retryable,
                       "code==0 with used=false must stay retryable (unknown outcome)")
            try expect(ResetCardType.fiveHour.rawValue == "FIVE_HOUR" && ResetCardType.week.rawValue == "WEEK",
                       "reset card type wire values changed")
            // 幂等 key 跨进程持久化：读写往返 / 过期未决保留 / 损坏文件拦截
            let storeDir = root.appendingPathComponent("pending-resets", isDirectory: true).path
            try GLMPendingResetStore.saveChecked(["FIVE_HOUR": .init(key: "k-fresh", createdAt: now),
                                       "WEEK": .init(key: "k-stale", createdAt: now.addingTimeInterval(-8 * 86_400))],
                                      dir: storeDir)
            let reloaded = try GLMPendingResetStore.loadChecked(dir: storeDir)
            try expect(reloaded["FIVE_HOUR"]?.key == "k-fresh" && reloaded["WEEK"]?.key == "k-stale",
                       "pending reset store silently dropped an unresolved request")
            try JSONSerialization.data(withJSONObject: ["unexpected": true])
                .write(to: URL(fileURLWithPath: storeDir + "/pending-resets.json"))
            try expect((try? GLMPendingResetStore.loadChecked(dir: storeDir)) == nil,
                       "corrupt pending reset store was not rejected safely")

            // 身份识别只接受明确名称；订阅优先，未知或过期数据安全回退。
            let tiers: [(String, GLMPlanTier)] = [("Free", .free), ("Start", .trial), ("Trial", .trial),
                ("V1 Lite", .lite), ("V2 Lite", .lite), ("V1 Pro", .pro), ("V2 Pro", .pro),
                ("V1 Max", .max), ("V2 Max", .max), (" lite ", .lite), ("PRO", .pro),
                ("GLM Coding Max", .max), ("GLM Coding Team Standard", .teamStandard),
                ("GLM Coding Team Advanced", .teamAdvanced)]
            for (name, expected) in tiers {
                try expect(GLMPlanTier.subscription(name) == expected && expected.title != nil, "plan mapping failed: \(name)")
            }
            let planColors: [(GLMPlanTier, Int, Int, Int)] = [(.free, 148, 155, 166), (.trial, 22, 166, 161),
                (.lite, 40, 135, 232), (.pro, 139, 92, 246), (.max, 226, 162, 58),
                (.teamStandard, 226, 162, 58), (.teamAdvanced, 228, 107, 69)]
            for (tier, red, green, blue) in planColors {
                let color = tier.theme.usingColorSpace(.sRGB)!
                try expect(Int((color.redComponent * 255).rounded()) == red && Int((color.greenComponent * 255).rounded()) == green
                    && Int((color.blueComponent * 255).rounded()) == blue, "incorrect plan color")
            }
            try expect(GLMPlanTier.subscription(nil) == .unknown && GLMPlanTier.subscription("") == .unknown,
                       "missing subscription inferred as free")
            try expect(GLMPlanTier.subscription("Team Pro") == .unknown && GLMPlanTier.subscription("GLM Coding Pro Plus") == .unknown,
                       "ambiguous name mapped to a plan")
            try expect(GLMPlanTier.quota("MAX") == .max && GLMPlanTier.quota("team standard") == .unknown,
                       "quota level mapping accepted an unsupported tier")
            let proSub = SubscriptionInfo(name: "GLM Coding Pro", expireDate: nil)
            try expect(GLMPlanTier.resolve(subscription: proSub, subscriptionFresh: true, level: "max", levelFresh: true) == .pro,
                       "subscription did not take precedence")
            try expect(GLMPlanTier.resolve(subscription: proSub, subscriptionFresh: false, level: "max", levelFresh: true) == .max,
                       "stale subscription did not fall back to quota")
            try expect(GLMPlanTier.resolve(subscription: proSub, subscriptionFresh: false, level: "max", levelFresh: false) == .unknown,
                       "stale plan data remained visible")
            let ambiguous = Fetcher.parseSubscription([["status": "VALID", "productName": "Pro"], ["status": "VALID", "productName": "Max"]])
            try expect(ambiguous.0 == nil && ambiguous.1 != nil, "ambiguous subscriptions selected arbitrarily")
            let chosen = Fetcher.parseSubscription([["status": "VALID", "productName": "Pro", "inCurrentPeriod": 0],
                ["status": "VALID", "productName": "Max", "inCurrentPeriod": 1]])
            try expect(chosen.0?.name == "Max", "current subscription was not selected")
            let unknownTier = GLMPlanTier.resolve(subscription: SubscriptionInfo(name: "Mystery", expireDate: nil),
                subscriptionFresh: true, level: nil, levelFresh: true)
            try expect(unknownTier.title == nil, "unknown tier became visible")

            let emptySubscription = Fetcher.parseSubscription([["status": "EXPIRED", "productName": "Old"]])
            try expect(emptySubscription.0 == nil && emptySubscription.1 == nil, "no active subscription must be a successful empty result")
            try expect(Fetcher.parseSubscription([["productName": "Old"]]).1 != nil, "missing subscription status accepted")
            let oldSub = SubscriptionInfo(name: "Old", expireDate: now)
            let oldDate = now.addingTimeInterval(-300)
            let cleared = GLMSubscriptionFreshness.apply(fresh: nil, succeeded: true, failure: nil,
                old: oldSub, oldLastOK: oldDate, oldError: "old error", now: now)
            try expect(cleared.0 == nil && cleared.1 == now && cleared.2 == nil, "empty subscription did not clear old data")
            let retained = GLMSubscriptionFreshness.apply(fresh: nil, succeeded: false, failure: "network",
                old: oldSub, oldLastOK: oldDate, oldError: nil, now: now)
            try expect(retained.0?.name == "Old" && retained.0?.expireDate == now && retained.1 == oldDate
                       && retained.2 == "network", "failed subscription did not retain old data and freshness")
            let slowEntered = DispatchSemaphore(value: 0), releaseSlow = DispatchSemaphore(value: 0)
            let quotaArrived = DispatchSemaphore(value: 0)
            GLMRefreshDispatch.start(slowDue: true, quota: {
                DispatchQueue.global().async { quotaArrived.signal() }
            }, slow: {
                DispatchQueue.global().async { slowEntered.signal(); releaseSlow.wait() }
            })
            try expect(slowEntered.wait(timeout: .now() + 2) == .success && quotaArrived.wait(timeout: .now() + 2) == .success,
                       "quota was blocked by delayed slow request")
            releaseSlow.signal()
            let fixtureSubscription = [[
                "status": "VALID", "productName": "Pro",
                "valid": "2026-09-26 18:18:52-2027-09-26 10:00:00"
            ]]
            let subscription = Fetcher.parseSubscription(fixtureSubscription, now: now)
            try expect(subscription.0?.name == "Pro" && subscription.1 == nil,
                       "valid subscription was not parsed")
            try expect(subscription.0?.expireDate.map { Fmt.fullSec.string(from: $0) }
                       == "2027-09-26 10:00:00",
                       "legacy valid range did not fall back to its end date")
            guard let expiration = subscription.0?.expireDate else { throw Failure(description: "missing expiry") }
            try expect(Fetcher.parseSubscription(fixtureSubscription, now: expiration).0 == nil,
                       "expired subscription must be cleared at its boundary")
            let currentCycle = Fetcher.parseSubscription([[
                "status": "VALID", "productName": "GLM Coding Lite",
                "valid": "2027-09-26 10:00:00-2028-09-26 10:00:00",
                "nextRenewTime": "2027-09-26", "inCurrentPeriod": 1
            ]], now: now)
            try expect(currentCycle.0?.expireDate.map { Fmt.fullSec.string(from: $0) }
                       == "2027-09-26 10:00:00",
                       "nextRenewTime did not select the current cycle boundary")
            try expect(Fetcher.parseSubscription(["error": "upstream"]).0 == nil,
                       "invalid subscription container was accepted")

            let old5 = LimitEntry(label: "5 小时窗口", isFiveHour: true, limit: 100, used: 40,
                                  remaining: 60, usedRatio: 0.4, reset: nil)
            let last5 = now.addingTimeInterval(-1_000)
            let oldCards = [now.addingTimeInterval(3_600)]
            let fiveR = GLMFreshness.apply(fresh: partial.fiveHour, failure: partial.fiveHourError,
                old: old5, oldLastOK: last5, oldError: nil, now: now)
            try expect(fiveR.value?.used == old5.used && fiveR.lastOK == last5 && fiveR.error != nil,
                       "partial quota failure did not preserve its old value/time and expose error")
            let weekR = GLMFreshness.apply(fresh: partial.week, failure: partial.weekError,
                old: nil, oldLastOK: nil, oldError: nil, now: now)
            try expect(weekR.value?.used == 100 && weekR.lastOK == now && weekR.error == nil,
                       "valid quota window did not update independently")
            let cardsR = GLMFreshness.apply(fresh: cards.week, failure: cards.weekError,
                old: oldCards, oldLastOK: last5, oldError: nil, now: now)
            try expect(cardsR.value == oldCards && cardsR.lastOK == last5 && cardsR.error != nil,
                       "invalid card list cleared old cards or advanced last-success")
            let independentR = GLMFreshness.apply(fresh: "ok", failure: nil,
                old: nil as String?, oldLastOK: nil, oldError: nil, now: now)
            try expect(independentR.value == "ok" && independentR.lastOK == now && independentR.lastOK != last5,
                       "independent data item success time was not updated")
            let noopR = GLMFreshness.apply(fresh: nil as String?, failure: nil,
                old: "keep", oldLastOK: last5, oldError: "old error", now: now)
            try expect(noopR.value == "keep" && noopR.lastOK == last5 && noopR.error == "old error",
                       "no-data no-error round mutated retained state")
            try expect(GLMFreshness.isStale(lastSuccess: last5, hasData: true, now: now, after: 600),
                       "retained old value was not marked stale")

            let gate = RefreshGate()
            try expect(gate.begin(manual: false), "initial refresh gate did not open")
            try expect(!gate.begin(manual: false), "overlapping timer refresh started")
            try expect(!gate.begin(manual: true) && !gate.begin(manual: true),
                       "manual overlap started immediately")
            try expect(gate.finish(), "manual overlaps did not coalesce to one follow-up")
            try expect(!gate.begin(manual: false), "gate did not stay held for queued refresh")
            try expect(!gate.finish() && gate.begin(manual: false), "gate was not released after follow-up")
            try expect(!GLMRefreshSchedule.slowItemsDue(cycle: 4, manual: false)
                       && GLMRefreshSchedule.slowItemsDue(cycle: 5, manual: false)
                       && GLMRefreshSchedule.slowItemsDue(cycle: 1, manual: true),
                       "60s/300s/manual schedule is incorrect")

            let accumulator = RefreshAccumulator()
            let group = DispatchGroup()
            let queue = DispatchQueue(label: "GlmUsage.self-test.concurrent", attributes: .concurrent)
            for index in 0..<4 {
                group.enter()
                queue.async {
                    accumulator.update { current in
                        switch index {
                        case 0: current.fiveHour = old5
                        case 1: current.week = old5
                        case 2: current.tokensToday = ModelUsage(totalTokens: 1, totalCalls: 1, byModel: [])
                        default: current.tools30d = ToolUsage(networkSearch: 1, webRead: 1)
                        }
                    }
                    group.leave()
                }
            }
            group.wait()
            let combined = accumulator.snapshot()
            try expect(combined.fiveHour != nil && combined.week != nil
                       && combined.tokensToday != nil && combined.tools30d != nil,
                       "concurrent callback merges lost results")

            // 菜单栏对齐：无 badge 时正文贴左缘（旧布局不变）；有 badge 时两行正文仍同一 x，badge 向左突出
            let plain = StackImage.geometry(badge1Width: 0, badge2Width: 0, text1Width: 30, text2Width: 30)
            try expect(plain.textX == 1 && plain.badge1X == nil && plain.badge2X == nil,
                       "badge-free menubar layout drifted from the flush-left baseline")
            let mark1 = NSAttributedString(string: "⚡⚠️").size().width
            let mark2 = NSAttributedString(string: "⚠️").size().width
            let marked = StackImage.geometry(badge1Width: mark1, badge2Width: mark2,
                                             text1Width: 30, text2Width: 26)
            try expect(marked.badge1X != nil && marked.badge2X != nil && marked.textX > 1
                       && abs((marked.badge1X! + ceil(mark1)) - (marked.badge2X! + ceil(mark2))) < 0.5
                       && marked.badge1X! + ceil(mark1) <= marked.textX
                       && marked.badge2X! + ceil(mark2) <= marked.textX,
                       "badge did not hang left of the aligned 5H/7D text column")
            let line2Only = StackImage.geometry(badge1Width: 0, badge2Width: mark2,
                                                text1Width: 30, text2Width: 26)
            try expect(line2Only.badge1X == nil && line2Only.badge2X != nil
                       && line2Only.badge2X! + ceil(mark2) <= line2Only.textX,
                       "line-2-only badge shifted the shared text column without hanging left")
            let previewLine = StackImage.Line(badge: "", label: "5H", value: "99%", remaining: 0.99)
            for name in [NSAppearance.Name.aqua, .darkAqua] {
                let appearance = NSAppearance(named: name)!
                let green = GLMRemainingColor.color(0.99, appearance: appearance).usingColorSpace(.sRGB)
                try expect(green.map { $0.greenComponent > $0.redComponent
                                      && $0.greenComponent > $0.blueComponent } == true,
                           "99% remaining did not resolve to green for \(name.rawValue)")
                let image = StackImage.make(line1: previewLine, line2: previewLine, appearance: appearance)
                try expect(!image.isTemplate && image.cacheMode == .never
                           && image.size.width > 0 && image.tiffRepresentation != nil,
                           "menu bar uncached color image did not render for \(name.rawValue)")
            }

            // 峰谷 badge 垂直位置：🔥 墨迹（橙红系，排除绿色百分比/黑色灰阶文字）应挂在两行之间
            // —— 中心 ≈ 两行墨迹块中心 12，不再顶到画布上缘（旧 y=10.5 时墨迹 11..21），也不落到 7D 行基线
            let peakBadgeLine = StackImage.Line(badge: "🔥", label: "5H", value: "99%", remaining: 0.99)
            let plainBadgeLine = StackImage.Line(badge: "", label: "7D", value: "99%", remaining: 0.99)
            if let tiff = StackImage.make(line1: peakBadgeLine, line2: plainBadgeLine,
                                          appearance: NSAppearance(named: .aqua)!).tiffRepresentation,
               let rep = NSBitmapImageRep(data: tiff) {
                let scale = Double(rep.pixelsHigh) / 21.0
                var minPy = Int.max, maxPy = -1
                for py in 0..<rep.pixelsHigh {
                    for px in 0..<rep.pixelsWide {
                        guard let c = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB),
                              c.alphaComponent > 0.8 else { continue }
                        let (r, gc, b) = (c.redComponent, c.greenComponent, c.blueComponent)
                        if r > 0.55 && r > gc && r > b && max(r, gc, b) - min(r, gc, b) > 0.15 {
                            minPy = min(minPy, py); maxPy = max(maxPy, py)
                        }
                    }
                }
                let inkTop = Double(rep.pixelsHigh - minPy) / scale
                let inkBottom = Double(rep.pixelsHigh - maxPy - 1) / scale
                try expect(maxPy >= 0 && (inkTop - inkBottom) >= 10
                           && inkTop <= 19.5 && inkBottom >= 3.5
                           && (inkTop + inkBottom) / 2 >= 9 && (inkTop + inkBottom) / 2 <= 14,
                           "peak badge emoji is not hanging centered between the 5H/7D rows (ink \(inkBottom)-\(inkTop))")
            } else {
                try expect(false, "peak badge render failed; cannot verify vertical placement")
            }

            // 外观重绘必须真正改变文字颜色：浅色外观画深字，深色外观画浅字。
            func neutralInkCount(_ image: NSImage, white: Bool) -> Int {
                guard let data = image.tiffRepresentation,
                      let bitmap = NSBitmapImageRep(data: data) else { return 0 }
                var count = 0
                for y in 0..<bitmap.pixelsHigh {
                    for x in 0..<bitmap.pixelsWide {
                        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                              color.alphaComponent > 0.8 else { continue }
                        let channels = [color.redComponent, color.greenComponent, color.blueComponent]
                        let brightness = (channels[0] + channels[1] + channels[2]) / 3
                        let grayscale = channels.allSatisfy { abs($0 - brightness) < 0.02 }
                        if grayscale && (white ? brightness > 0.8 : brightness < 0.2) { count += 1 }
                    }
                }
                return count
            }
            let neutralLine = StackImage.Line(badge: "", label: "5H", value: "50%", remaining: 0.5)
            let lightImage = StackImage.make(line1: neutralLine, line2: neutralLine,
                                             appearance: NSAppearance(named: .aqua)!)
            let darkImage = StackImage.make(line1: neutralLine, line2: neutralLine,
                                            appearance: NSAppearance(named: .darkAqua)!)
            try expect(neutralInkCount(lightImage, white: false) > 0,
                       "light appearance override did not draw dark menu bar text")
            try expect(neutralInkCount(darkImage, white: true) > 0,
                       "dark appearance override did not draw light menu bar text")

            // 菜单栏匀速进度差六档：边界值（11 个差值点）、exhausted 优先红、nil 回退
            try expect(MenuBarPaceTier.tier(difference: 16, exhausted: false) == .cyan
                       && MenuBarPaceTier.tier(difference: 15, exhausted: false) == .green
                       && MenuBarPaceTier.tier(difference: 6, exhausted: false) == .green
                       && MenuBarPaceTier.tier(difference: 5, exhausted: false) == .normal
                       && MenuBarPaceTier.tier(difference: 0, exhausted: false) == .normal
                       && MenuBarPaceTier.tier(difference: -1, exhausted: false) == .yellow
                       && MenuBarPaceTier.tier(difference: -5, exhausted: false) == .yellow
                       && MenuBarPaceTier.tier(difference: -6, exhausted: false) == .orange
                       && MenuBarPaceTier.tier(difference: -15, exhausted: false) == .orange
                       && MenuBarPaceTier.tier(difference: -16, exhausted: false) == .red
                       && MenuBarPaceTier.tier(difference: nil, exhausted: false) == .normal,
                       "pace tier boundaries drifted from the six-tier rule")
            try expect(MenuBarPaceTier.tier(difference: 40, exhausted: true) == .red
                       && MenuBarPaceTier.tier(difference: nil, exhausted: true) == .red,
                       "exhausted quota must force red regardless of the pace difference")

            // 色值：浅/深外观各自解析为规格 sRGB（容差 0.01）；normal 即对应外观的 labelColor
            func srgbInk(_ color: NSColor, _ appearance: NSAppearance) -> (Double, Double, Double)? {
                var result: (Double, Double, Double)?
                appearance.performAsCurrentDrawingAppearance {
                    guard let c = color.usingColorSpace(.sRGB) else { return }
                    result = (c.redComponent, c.greenComponent, c.blueComponent)
                }
                return result
            }
            func nearInk(_ a: (Double, Double, Double)?, _ b: (Double, Double, Double)?,
                         _ tolerance: Double = 0.05) -> Bool {
                guard let a, let b else { return false }
                return abs(a.0 - b.0) <= tolerance && abs(a.1 - b.1) <= tolerance && abs(a.2 - b.2) <= tolerance
            }
            func hexInk(_ hex: UInt32) -> (Double, Double, Double) {
                (Double((hex >> 16) & 0xff) / 255, Double((hex >> 8) & 0xff) / 255, Double(hex & 0xff) / 255)
            }
            let tierSpec: [(tier: MenuBarPaceTier, light: UInt32, dark: UInt32)] = [
                (.cyan, 0x0F7D95, 0x4FD2E8), (.green, 0x3E8660, 0x96CDA7), (.yellow, 0x7D6C00, 0xF5D833),
                (.orange, 0xB85A14, 0xF59B45), (.red, 0xBC1E2D, 0xFF6B6B),
            ]
            for (name, dark) in [(NSAppearance.Name.aqua, false), (.darkAqua, true)] {
                let appearance = NSAppearance(named: name)!
                for (tier, lightHex, darkHex) in tierSpec {
                    let expected = hexInk(dark ? darkHex : lightHex)
                    try expect(nearInk(srgbInk(tier.color(for: appearance), appearance), expected, 0.01)
                               && nearInk(srgbInk(tier.color(), appearance), expected, 0.01),
                               "pace tier \(tier) color drifted from the sRGB spec for \(name.rawValue)")
                }
                try expect(nearInk(srgbInk(MenuBarPaceTier.normal.color(for: appearance), appearance),
                                   srgbInk(.labelColor, appearance), 0.01),
                           "normal pace tier must resolve to labelColor for \(name.rawValue)")
            }

            // 工厂：muted 一律 nil（含耗尽）；参考线对齐 lastOK，等待刷新期间不漂档；referenceInt = (permille + 5) / 10
            func paceEntry(_ kind: GLMQuotaWindowKind, remaining: Double, reset: Date?) -> LimitEntry {
                LimitEntry(label: kind == .fiveHour ? "5 小时窗口" : "7 天额度", isFiveHour: kind == .fiveHour,
                           limit: 1_000, used: 1_000 * (1 - remaining), remaining: 1_000 * remaining,
                           usedRatio: 1 - remaining, reset: reset)
            }
            let paceNow = Date(timeIntervalSince1970: 1_800_000_000)
            let halfFive = paceEntry(.fiveHour, remaining: 0.55, reset: paceNow.addingTimeInterval(9_000))
            func fiveTier(_ lastOK: Date?, _ now: Date, muted: Bool = false) -> MenuBarPaceTier? {
                MenuBarPaceTier.make(remainingRatio: 0.55, entry: halfFive, kind: .fiveHour,
                                     lastOK: lastOK, now: now, muted: muted)
            }
            try expect(fiveTier(paceNow, paceNow) == .normal,
                       "5H: 55% remaining against a 50% reference (difference 5) must stay normal")
            try expect(fiveTier(paceNow, paceNow.addingTimeInterval(60)) == .normal
                       && fiveTier(paceNow, paceNow.addingTimeInterval(240)) == .normal,
                       "pace tier must be anchored to lastOK, not to the render clock")
            try expect(fiveTier(nil, paceNow.addingTimeInterval(240)) == .green,
                       "without lastOK the aging reference must drift into the next tier (control group)")
            try expect(fiveTier(nil, paceNow, muted: true) == nil,
                       "muted windows must never resolve a pace tier")
            let thirdFive = paceEntry(.fiveHour, remaining: 0.40, reset: paceNow.addingTimeInterval(5_994))
            try expect(GLMPanelSnapshot.QuotaCard.Window.pace(for: thirdFive, now: paceNow, fresh: true, kind: .fiveHour) == 333
                       && MenuBarPaceTier.make(remainingRatio: 0.40, entry: thirdFive, kind: .fiveHour,
                                               lastOK: nil, now: paceNow, muted: false) == .green,
                       "5H reference must round (permille + 5) / 10: 333 permille -> 33%, 40 - 33 = 7 -> green")
            let quarterWeek = paceEntry(.sevenDay, remaining: 0.10, reset: paceNow.addingTimeInterval(151_200))
            try expect(GLMPanelSnapshot.QuotaCard.Window.pace(for: quarterWeek, now: paceNow, fresh: true, kind: .sevenDay) == 250
                       && MenuBarPaceTier.make(remainingRatio: 0.10, entry: quarterWeek, kind: .sevenDay,
                                               lastOK: nil, now: paceNow, muted: false) == .orange,
                       "7D reference must round (permille + 5) / 10: 250 permille -> 25%, 10 - 25 = -15 -> orange")
            let fullWeek = paceEntry(.sevenDay, remaining: 1, reset: paceNow.addingTimeInterval(604_800))
            let overWeek = paceEntry(.sevenDay, remaining: 1, reset: paceNow.addingTimeInterval(604_801))
            try expect(MenuBarPaceTier.make(remainingRatio: 1, entry: fullWeek, kind: .sevenDay,
                                            lastOK: nil, now: paceNow, muted: false) == .normal
                       && MenuBarPaceTier.make(remainingRatio: 1, entry: overWeek, kind: .sevenDay,
                                               lastOK: nil, now: paceNow, muted: false) == nil,
                       "seconds == duration must reference 100%; a reset beyond the window has no reference")
            let justReset = paceEntry(.fiveHour, remaining: 0, reset: paceNow.addingTimeInterval(9))
            try expect(MenuBarPaceTier.make(remainingRatio: 0, entry: justReset, kind: .fiveHour,
                                            lastOK: nil, now: paceNow, muted: false) == .red,
                       "remainingRatio == 0 must force red even when the reference rounds to 0%")
            try expect(MenuBarPaceTier.make(remainingRatio: 0.004, entry: justReset, kind: .fiveHour,
                                            lastOK: nil, now: paceNow, muted: false) == .normal,
                       "a sub-0.5% remainder is not exhausted: exhausted follows remainingRatio <= 0, not the rounded display")
            try expect(MenuBarPaceTier.make(remainingRatio: 0, entry: justReset, kind: .fiveHour,
                                            lastOK: nil, now: paceNow, muted: true) == nil
                       && MenuBarPaceTier.make(remainingRatio: nil, entry: halfFive, kind: .fiveHour,
                                               lastOK: nil, now: paceNow, muted: false) == nil
                       && MenuBarPaceTier.make(remainingRatio: 0.55, entry: nil, kind: .fiveHour,
                                               lastOK: nil, now: paceNow, muted: false) == nil
                       && MenuBarPaceTier.make(remainingRatio: 0.55, entry: paceEntry(.fiveHour, remaining: 0.55, reset: nil),
                                               kind: .fiveHour, lastOK: nil, now: paceNow, muted: false) == nil,
                       "muted, missing ratio, missing entry and missing reset must all fall back to nil")

            // 像素级（浅/深外观，显式 NSBitmapImageRep 读像素）：数值实心像素色 = paceTier.color(for:)，
            // 速度档覆盖旧余量档；muted 即使带 paceTier 也只画 secondaryLabelColor 灰字；paceTier 为 nil 时沿用 GLMRemainingColor
            struct Ink: Equatable { var r: Double; var g: Double; var b: Double; var a: Double }
            func inkGrid(_ image: NSImage, appearance: NSAppearance) -> [[Ink]]? {
                let width = Int(image.size.width), height = Int(image.size.height)
                // 不经 tiffRepresentation：直接画进显式位图，避免按显示器描述文件二次匹配造成色值漂移
                guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
                rep.size = image.size
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                appearance.performAsCurrentDrawingAppearance {
                    image.draw(in: NSRect(x: 0, y: 0, width: image.size.width, height: image.size.height),
                               from: .zero, operation: .sourceOver, fraction: 1)
                }
                NSGraphicsContext.restoreGraphicsState()
                var rows: [[Ink]] = []
                for y in 0..<height {
                    var row: [Ink] = []
                    for x in 0..<width {
                        guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return nil }
                        row.append(Ink(r: c.redComponent, g: c.greenComponent, b: c.blueComponent, a: c.alphaComponent))
                    }
                    rows.append(row)
                }
                return rows
            }
            func isChroma(_ ink: Ink) -> Bool {
                let brightness = (ink.r + ink.g + ink.b) / 3
                return abs(ink.r - brightness) >= 0.02 || abs(ink.g - brightness) >= 0.02 || abs(ink.b - brightness) >= 0.02
            }
            func dominantSolidChroma(_ grid: [[Ink]]) -> (Double, Double, Double)? {
                var buckets: [String: ((Double, Double, Double), Int)] = [:]
                for ink in grid.joined() where ink.a >= 0.99 && isChroma(ink) {
                    let key = "\(Int((ink.r * 50).rounded()))/\(Int((ink.g * 50).rounded()))/\(Int((ink.b * 50).rounded()))"
                    if let old = buckets[key] { buckets[key] = (old.0, old.1 + 1) } else { buckets[key] = ((ink.r, ink.g, ink.b), 1) }
                }
                return buckets.values.max { $0.1 < $1.1 }?.0
            }
            func digitsLine(remaining: Double?, tier: MenuBarPaceTier?, muted: Bool = false) -> StackImage.Line {
                StackImage.Line(badge: "", label: "", value: "99%", remaining: remaining, muted: muted, paceTier: tier)
            }
            func digitsGrid(_ line: StackImage.Line, appearance: NSAppearance) -> [[Ink]]? {
                inkGrid(StackImage.make(line1: line, line2: line, appearance: appearance), appearance: appearance)
            }
            try expect(digitsLine(remaining: 0.5, tier: .green) != digitsLine(remaining: 0.5, tier: .red),
                       "StackImage.Line equality must include paceTier so BarRenderKey redraws on tier changes")
            for name in [NSAppearance.Name.aqua, .darkAqua] {
                let appearance = NSAppearance(named: name)!
                for tier in [MenuBarPaceTier.cyan, .green, .yellow, .orange, .red] {
                    guard let grid = digitsGrid(digitsLine(remaining: nil, tier: tier), appearance: appearance) else {
                        try expect(false, "pace tier digits could not be rasterized for \(name.rawValue)")
                        continue
                    }
                    try expect(nearInk(dominantSolidChroma(grid), srgbInk(tier.color(for: appearance), appearance)),
                               "\(tier) digit ink did not match its color for \(name.rawValue)")
                }
                // 旧档与速度档不同：15% 旧红 → 速度青；85% 旧绿 → 速度红
                let oldRedNewCyan = digitsGrid(digitsLine(remaining: 0.15, tier: .cyan), appearance: appearance)
                let oldGreenNewRed = digitsGrid(digitsLine(remaining: 0.85, tier: .red), appearance: appearance)
                try expect(nearInk(dominantSolidChroma(oldRedNewCyan ?? []), srgbInk(MenuBarPaceTier.cyan.color(for: appearance), appearance))
                           && nearInk(dominantSolidChroma(oldGreenNewRed ?? []), srgbInk(MenuBarPaceTier.red.color(for: appearance), appearance)),
                           "pace tier must override the remaining-ratio color for \(name.rawValue)")
                // paceTier 为 nil：与 GLMRemainingColor 原色一致
                let legacy = digitsGrid(digitsLine(remaining: 0.99, tier: nil), appearance: appearance)
                try expect(nearInk(dominantSolidChroma(legacy ?? []), srgbInk(GLMRemainingColor.color(0.99, appearance: appearance), appearance)),
                           "nil pace tier must keep the GLMRemainingColor digit ink for \(name.rawValue)")
                // muted 最高优先：带红档也只画半透明灰字，且与 paceTier 为 nil 的 muted 渲染逐像素一致
                guard let mutedRed = digitsGrid(digitsLine(remaining: 0.15, tier: .red, muted: true), appearance: appearance),
                      let mutedNone = digitsGrid(digitsLine(remaining: 0.15, tier: nil, muted: true), appearance: appearance) else {
                    try expect(false, "muted digits could not be rasterized for \(name.rawValue)")
                    continue
                }
                var secondaryAlpha = 0.0
                appearance.performAsCurrentDrawingAppearance {
                    secondaryAlpha = Double(NSColor.secondaryLabelColor.usingColorSpace(.sRGB)?.alphaComponent ?? 0)
                }
                let mutedInks = mutedRed.joined()
                let maxAlpha = mutedInks.map { $0.a }.max() ?? 0
                try expect(!mutedInks.contains { $0.a > 0.05 && isChroma($0) }
                           && maxAlpha > 0.2 && maxAlpha <= secondaryAlpha + 0.02 && maxAlpha >= secondaryAlpha - 0.1
                           && mutedRed == mutedNone,
                           "muted digits must ignore paceTier and stay secondaryLabelColor gray for \(name.rawValue)")
            }

            // 几何：paceTier 不改变尺寸/模板/缓存；expiringCard 票券列仍为 16pt，文字列整体右移 16pt（像素一致）
            let geometryAppearance = NSAppearance(named: .aqua)!
            let pacedLine = StackImage.Line(badge: "", label: "5H", value: "99%", remaining: 0.55, paceTier: .green)
            let plainLine = StackImage.Line(badge: "", label: "5H", value: "99%", remaining: 0.55)
            let pacedImage = StackImage.make(line1: pacedLine, line2: pacedLine, appearance: geometryAppearance)
            let plainImage = StackImage.make(line1: plainLine, line2: plainLine, appearance: geometryAppearance)
            let ticketImage = StackImage.make(line1: plainLine, line2: plainLine, appearance: geometryAppearance, expiringCard: true)
            try expect(pacedImage.size == plainImage.size && !pacedImage.isTemplate && pacedImage.cacheMode == .never,
                       "pace tier must not change menubar geometry, template flag or cache mode")
            try expect(ticketImage.size.width == plainImage.size.width + 16 && ticketImage.size.height == plainImage.size.height,
                       "expiring ticket column must stay 16pt wide")
            if let plainGrid = inkGrid(plainImage, appearance: geometryAppearance),
               let ticketGrid = inkGrid(ticketImage, appearance: geometryAppearance) {
                let offset = ticketGrid[0].count - plainGrid[0].count
                let shifted = ticketGrid.enumerated().allSatisfy { y, row in
                    row.enumerated().allSatisfy { x, ink in x < offset || ink == plainGrid[y][x - offset] }
                }
                try expect(offset == 16 && shifted, "ticket column must shift the text block by exactly 16pt without changing it")
            } else {
                try expect(false, "ticket column geometry could not be rasterized")
            }

            // 更新检查：Release 版本号比较（v 前缀与 describe/dirty 尾巴剥离、逐段数值、短侧补 0、无法解析不提示）
            try expect(!UpdateCheck.isOutdated(local: "v1.0.1", remote: "v1.0.1"), "same release flagged outdated")
            try expect(UpdateCheck.isOutdated(local: "v1.0.0-1-g95952a1", remote: "v1.0.1"), "newer release not detected")
            try expect(!UpdateCheck.isOutdated(local: "v1.0.1", remote: "v1.0.0"), "older release flagged outdated")
            try expect(UpdateCheck.isOutdated(local: "v1.9", remote: "v1.10"), "segments compared as numbers, not strings")
            try expect(!UpdateCheck.isOutdated(local: "v1.10", remote: "v1.9"), "segments compared as numbers, not strings")
            try expect(!UpdateCheck.isOutdated(local: "v1.2", remote: "v1.2.0"), "shorter version not zero-padded")
            try expect(!UpdateCheck.isOutdated(local: "v1.0.0-dirty", remote: "v1.0.0"), "dirty suffix not stripped")
            try expect(UpdateCheck.isOutdated(local: "v1.0.0", remote: "v1.0.1-beta"), "prerelease suffix not stripped")
            try expect(!UpdateCheck.isOutdated(local: "unknown", remote: "v9.9.9"), "unknown local version flagged outdated")
            try expect(!UpdateCheck.isOutdated(local: "v1.0.0", remote: "unknown"), "unknown remote version flagged outdated")
            try expect(!UpdateCheck.isOutdated(local: "", remote: "v1.0.0"), "empty local version flagged outdated")
            try expect(!UpdateCheck.isOutdated(local: "abc", remote: "1.2"), "non-numeric local version flagged outdated")
            try expect(!UpdateCheck.canCompare(local: "unknown", remote: "v1.2.0"), "invalid local version accepted")
            try expect(!UpdateCheck.canCompare(local: "v1.2.0", remote: "unknown"), "invalid remote version accepted")
            try expect(UpdateCheck.canCompare(local: "v1.2.0-3-g123", remote: "v1.3.0"), "valid release comparison rejected")
            for broken in ["v1..2", "v.1.2", "v1.2.", "v+1.2", "v1"] {
                try expect(!UpdateCheck.canCompare(local: broken, remote: "v2.0.0"), "malformed local build version accepted")
            }

            try expect(UpdateCheck.displayNotes("  ") == "本版本暂未提供详细更新说明", "empty notes fallback")
            try expect(UpdateCheck.displayNotes("## 新增\n- **功能**") == "新增\n• 功能", "notes formatting")
            try expect(GLMPanelBackgroundStyle.parse(nil) == .solid && GLMPanelBackgroundStyle.parse("bad") == .solid, "background default")
            for requested in GLMPanelBackgroundStyle.allCases {
                try expect(GLMPanelBackgroundStyle.parse(requested.rawValue) == requested, "background preference round-trip")
                for supported in [false, true] {
                    let normal = requested.effective(liquidSupported: supported, reduceTransparency: false)
                    let expected = supported || requested != .liquidGlass ? requested : .classicMaterial
                    try expect(normal == expected, "background legacy fallback \(requested), support=\(supported)")
                    try expect(requested.effective(liquidSupported: supported, reduceTransparency: true) == .solid,
                               "background transparency fallback \(requested)")
                }
            }
            for (name, dark) in [(NSAppearance.Name.aqua, false), (.darkAqua, true)] {
                let resolved = GLMPanelMaterial.resolve(requested: .liquidGlass, liquidSupported: true,
                    reduceTransparency: false, increasedContrast: true, appearance: NSAppearance(named: name)!)
                try expect(resolved.style == .liquidGlass && resolved.dark == dark && resolved.increasedContrast,
                           "resolved material appearance/contrast")
            }
            let solidMaterial = GLMPanelMaterial.solid
            try expect(!solidMaterial.usesGlass && solidMaterial.foreground(.secondaryLabelColor) == .secondaryLabelColor,
                       "solid material changed original foreground")
            let veil = GLMPanelMaterialVeil(frame: NSRect(x: 0, y: 0, width: 330, height: 480))
            for style in [GLMPanelBackgroundStyle.classicMaterial, .liquidGlass] {
                let standard = GLMPanelMaterial(style: style, dark: false, increasedContrast: false)
                let strong = GLMPanelMaterial(style: style, dark: false, increasedContrast: true)
                try expect(strong.foreground(.secondaryLabelColor) == .labelColor,
                           "high contrast left secondary text muted for \(style)")
                let primary = standard.foreground(.labelColor)
                let secondary = standard.foreground(.secondaryLabelColor)
                for name in [NSAppearance.Name.aqua, .darkAqua] {
                    var ordered = false
                    NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
                        guard let p = primary.usingColorSpace(.sRGB)?.brightnessComponent,
                              let s = secondary.usingColorSpace(.sRGB)?.brightnessComponent else { return }
                        ordered = name == .aqua ? p < s : p > s
                    }
                    try expect(ordered, "incorrect label hierarchy for \(style), \(name.rawValue)")
                }
                for material in [standard, strong, solidMaterial, standard, solidMaterial] {
                    try expect(veil.apply(material), "material change was ignored")
                    try expect(!veil.apply(material), "unchanged material requested a rebuild")
                    try expect(veil.material == material && veil.isHidden == !material.usesGlass,
                               "stale background after switching to \(material)")
                    try expect(veil.hitTest(NSPoint(x: 30, y: 30)) == nil, "background intercepted a click")
                    try expect(material.foreground(.systemRed) == .systemRed, "material changed an error color")
                    let accent = GLMPeakTint.accent
                    try expect(material.foreground(accent) == accent, "material replaced GLM dynamic green")
                }
            }

            try GLMStartPlanRegression.run(root: root)
            let defaultLayout = GLMPanelLayout.default
            try expect(defaultLayout.expandedDetails.isEmpty, "default details must start collapsed")
            try expect(defaultLayout.expandedSections == [.usage, .daily, .history], "default sections must start expanded")
            try expect(defaultLayout.order == GLMPanelCardID.allCases, "layout default order")
            try expect(defaultLayout.visibleOrder == GLMPanelCardID.allCases, "layout default visibility")
            // 9 张卡：模型速度/缓存命中默认可见，依次位于末两位（旧配置迁移时同样追加末尾）
            try expect(GLMPanelCardID.allCases.count == 9
                       && defaultLayout.order.suffix(2) == [.speed, .cache]
                       && defaultLayout.isVisible(.speed) && defaultLayout.isVisible(.cache)
                       && GLMPanelCardID.speed.title == "模型速度" && GLMPanelCardID.cache.title == "缓存命中",
                       "speed/cache cards must be visible last two of the default 9-card layout")

            var customLayout = defaultLayout
            customLayout.toggleDetail(.speed)
            customLayout.toggleDetail(.daily)
            try expect(customLayout.expandedDetails == [.speed], "detail cards must be independent")
            customLayout.toggleSection(.daily)
            customLayout.toggleSection(.usage)
            customLayout.toggleSection(.quota)
            try expect(customLayout.expandedSections == [.history], "section folds must be independent")
            customLayout.setVisible(false, for: .mcp)
            customLayout.move(.daily, direction: .up)
            try expect(customLayout.visibleOrder == [.quota, .peak, .resetCards, .daily, .usage, .history, .speed, .cache],
                       "layout hide or move")
            try expect(!customLayout.isVisible(.mcp) && customLayout.order.count == 9, "hidden card removed from editor order")

            let roundTrip = GLMPanelLayout.decode(try customLayout.encoded())
            try expect(roundTrip == customLayout, "layout JSON round trip")
            try expect(GLMPanelLayout.decode(Data("bad".utf8)) == .default, "invalid layout did not fall back")

            let legacyJSON = #"{"order":["usage","quota","daily","usage","futureCard"],"hidden":["mcp","futureCard"]}"#.data(using: .utf8)
            let migrated = GLMPanelLayout.decode(legacyJSON)
            try expect(migrated.order == [.peak, .resetCards, .usage, .quota, .daily, .history, .mcp, .speed, .cache],
                       "legacy order/new card insertion")
            try expect(migrated.expandedDetails == [.mcp, .speed, .cache], "legacy custom layout lost expanded cards")
            try expect(migrated.expandedSections == [.usage, .daily, .history], "legacy sections must remain expanded")
            try expect(migrated.hidden == [.mcp], "unknown hidden ID retained")
            try expect(migrated.isVisible(.peak) && migrated.isVisible(.resetCards) && migrated.isVisible(.history), "missing new cards hidden by default")

            var allHidden = GLMPanelLayout.default
            for id in GLMPanelCardID.allCases { allHidden.setVisible(false, for: id) }
            try expect(allHidden.visibleOrder.isEmpty && allHidden.order.count == 9, "all-hidden state rejected")

            // 拖放目标位置等价模型：首项移到末尾、末项移到开头、同位置不变、越界钳制
            var moveLayout = GLMPanelLayout.default
            moveLayout.move(.quota, to: 99)
            try expect(moveLayout.order == [.peak, .resetCards, .usage, .daily, .history, .mcp, .speed, .cache, .quota],
                       "move first to end")
            moveLayout.move(.quota, to: -3)
            try expect(moveLayout.order == GLMPanelCardID.allCases, "move last back to start clamps to 0")
            moveLayout.move(.peak, to: 1)
            try expect(moveLayout.order == GLMPanelCardID.allCases, "move to same position is a no-op")
            moveLayout.move(.mcp, to: 3)
            try expect(moveLayout.order == [.quota, .peak, .resetCards, .mcp, .usage, .daily, .history, .speed, .cache],
                       "move to middle")

            let suite = "GLMLayoutTest.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            customLayout.save(to: defaults)
            try expect(GLMPanelLayout.load(from: defaults) == customLayout, "UserDefaults layout round trip")

            // 面板内容快照（L1 无变化跳过重建的正确性前提）：显式字段相等性、量化稳定性
            // 与结构变化分类。快照相等 ⇔ 渲染内容相等；禁止 String(reflecting:) 深比较。
            let baseSnapshot = GLMPanelSnapshot()
            try expect(baseSnapshot == GLMPanelSnapshot(), "snapshot baseline equality")
            try expect(!baseSnapshot.containsStructuralChange(to: GLMPanelSnapshot()), "identical snapshot is not structural")
            for id in GLMPanelCardID.allCases {
                try expect(!baseSnapshot.cardDiffers(from: GLMPanelSnapshot(), id: id), "identical snapshot per-card diff \(id)")
            }
            // 每张卡与头/底字段的变化都必须被快照捕获（抽查代表字段）
            var dataSnapshot = baseSnapshot
            do {
                typealias Window = GLMPanelSnapshot.QuotaCard.Window
                var entry = fakeWeek
                for (isFiveHour, duration) in [(true, 18_000.0), (false, 604_800.0)] {
                    entry.isFiveHour = isFiveHour
                    for (seconds, expected) in [(duration, 1000), (duration / 2, 500), (1, 0),
                                                (0, nil), (-1, nil), (duration + 1, nil)] as [(Double, Int?)] {
                        entry.reset = now.addingTimeInterval(seconds)
                        try expect(Window.pace(for: entry, now: now, fresh: true) == expected, "quota pace boundary \(seconds)")
                        try expect(Window.pace(for: entry, now: now, fresh: false) == nil, "untrusted pace")
                    }
                }
                entry.reset = nil
                try expect(Window.pace(for: entry, now: now, fresh: true) == nil, "missing reset must hide pace")
                var window = Window(percentText: "82%", barFill: 164, pacePermille: 600)
                try expect(window.barHint == "剩余 82%，匀速参考 60%，比参考多 22 个百分点", "slow consumption")
                window.percentText = "32%"
                try expect(window.barHint.hasSuffix("比参考少 28 个百分点"), "fast consumption")
                window.percentText = "60%"
                try expect(window.barHint.hasSuffix("与参考持平"), "matched consumption")
                window.percentText = "<1%"
                try expect(window.barHint == "剩余 <1%，匀速参考 60%", "sub-percent hint precision")

                // Codex 对齐：5H/7D/通用 30D 分别只有 4/6/3 个内部圆点；30D 不创建月度卡。
                for (kind, count) in [(GLMQuotaWindowKind.fiveHour, 4), (.sevenDay, 6), (.generic30Day, 3)] {
                    let frames = GLMQuotaBarGeometry.dotFrames(
                        in: CGRect(x: 0, y: 0, width: 500, height: 8), divisions: kind.divisions)
                    try expect(frames.count == count && GLMQuotaBarGeometry.dotDiameter == 3.2,
                               "quota internal dot count \(kind)")
                }
                try expect(GLMQuotaBarGeometry.internalDotFractions(divisions: 4) == [0.25, 0.5, 0.75],
                           "generic 30D must use 25/50/75 only")
                let firstDot = GLMQuotaBarGeometry.dotFrames(
                    in: CGRect(x: 0, y: 0, width: 500, height: 8), divisions: 5)[0]
                let collision = GLMQuotaBarGeometry.markerFrame(width: 500, barY: 0, height: 14, pacePermille: 200)
                let separate = GLMQuotaBarGeometry.markerFrame(width: 500, barY: 0, height: 14, pacePermille: 500)
                try expect(GLMQuotaBarGeometry.dot(firstDot, collidesWith: collision)
                           && !GLMQuotaBarGeometry.dot(firstDot, collidesWith: separate),
                           "dot/marker collision padding")
                try expect(abs(GLMQuotaBarGeometry.filledWidth(dot: firstDot, fillEnd: firstDot.midX) - 1.6) < 0.0001
                           && GLMQuotaBarGeometry.filledWidth(dot: firstDot, fillEnd: firstDot.minX) == 0
                           && GLMQuotaBarGeometry.filledWidth(dot: firstDot, fillEnd: firstDot.maxX) == 3.2,
                           "dot fill-edge clipping")
                try expect(GLMQuotaBarGeometry.markerFrame(width: 500, barY: 0, height: 14, pacePermille: 0)?.minX == 0
                           && GLMQuotaBarGeometry.markerFrame(width: 500, barY: 0, height: 14, pacePermille: 1000)?.maxX == 500
                           && GLMQuotaBarGeometry.markerFrame(width: 500, barY: 0, height: 14, pacePermille: 1001) == nil,
                           "marker endpoints and invalid input")

                let saved = GLMQuotaPresentation.comparison(
                    percentText: "82%", pacePermille: 600, kind: .fiveHour, resetPhase: .scheduled)
                try expect(saved?.difference == 22 && saved?.detailText == "折合 4 小时 6 分 · 比匀速多 22 个百分点",
                           "five-hour allowance and savings")
                let ahead = GLMQuotaPresentation.comparison(
                    percentText: "32%", pacePermille: 500, kind: .sevenDay, resetPhase: .scheduled)
                try expect(ahead?.difference == -18 && ahead?.detailText == "折合 2 天 6 小时 · 比匀速少 18 个百分点",
                           "seven-day allowance and ahead consumption")
                try expect(GLMQuotaPresentation.comparison(
                    percentText: "50%", pacePermille: 500, kind: .fiveHour,
                    resetPhase: .scheduled)?.detailText == "折合 2 小时 30 分 · 进度正常",
                           "normal pace and hour/minute rounding")
                try expect(GLMQuotaPresentation.comparison(
                    percentText: "<1%", pacePermille: 600, kind: .fiveHour, resetPhase: .scheduled) == nil
                           && GLMQuotaPresentation.comparison(percentText: "82%", pacePermille: nil,
                               kind: .fiveHour, resetPhase: .scheduled) == nil
                           && GLMQuotaPresentation.comparison(percentText: "82%", pacePermille: 600,
                               kind: .fiveHour, resetPhase: .elapsed) == nil,
                           "sub-percent, missing reset and elapsed must not fabricate comparison")
                let low = GLMQuotaPresentation.comparison(
                    percentText: "10%", pacePermille: 600, kind: .fiveHour, resetPhase: .scheduled)
                try expect(low?.persistentWarning(resetPhase: .scheduled) != nil
                           && low?.persistentWarning(resetPhase: .approaching) == nil,
                           "low/ahead warning and approaching suppression")
                try expect(GLMQuotaPresentation.comparison(
                    percentText: "0%", pacePermille: 600, kind: .fiveHour,
                    resetPhase: .scheduled)?.allowanceText == "本轮额度已用完", "exhausted allowance")

                var resetCalendar = Calendar(identifier: .gregorian)
                resetCalendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
                let resetNow = resetCalendar.date(from: DateComponents(year: 2026, month: 12, day: 15,
                                                                       hour: 10, minute: 0))!
                let todayReset = GLMQuotaPresentation.resetPresentation(
                    resetNow.addingTimeInterval(7_200), now: resetNow, calendar: resetCalendar)
                let tomorrowReset = GLMQuotaPresentation.resetPresentation(
                    resetNow.addingTimeInterval(86_400), now: resetNow, calendar: resetCalendar)
                try expect(todayReset?.phase == .scheduled && todayReset?.text.hasPrefix("今天 ") == true
                           && tomorrowReset?.text.hasPrefix("明天 ") == true, "today/tomorrow reset")
                try expect(GLMQuotaPresentation.resetPresentation(resetNow.addingTimeInterval(1_800),
                    now: resetNow, calendar: resetCalendar)?.text.hasPrefix("30 分钟后重置 · 今天 ") == true
                           && GLMQuotaPresentation.resetPresentation(resetNow.addingTimeInterval(3_600),
                               now: resetNow, calendar: resetCalendar)?.text.hasPrefix("1 小时后重置") == true,
                           "last-hour reset countdown")
                try expect(GLMQuotaPresentation.resetPresentation(resetNow.addingTimeInterval(1_800),
                    now: resetNow, fresh: false, calendar: resetCalendar)?.phase == .scheduled,
                           "stale data must not show a live countdown")
                try expect(GLMQuotaPresentation.resetPresentation(resetNow.addingTimeInterval(-1),
                    now: resetNow, calendar: resetCalendar)?.phase == .elapsed
                           && GLMQuotaPresentation.resetPresentation(resetNow.addingTimeInterval(-1),
                               now: resetNow, calendar: resetCalendar)?.text == "已到重置时间"
                           && GLMQuotaPresentation.resetPresentation(nil, now: resetNow) == nil,
                           "elapsed and unknown reset")
                dataSnapshot.quota.week.pacePermille = 500
                try expect(baseSnapshot.cardDiffers(from: dataSnapshot, id: .quota) &&
                           !baseSnapshot.containsStructuralChange(to: dataSnapshot), "pace change updates quota card only")
                dataSnapshot = baseSnapshot
            }
            dataSnapshot.quota.fiveHour.percentText = "42%"
            try expect(baseSnapshot != dataSnapshot && baseSnapshot.cardDiffers(from: dataSnapshot, id: .quota), "quota percent change captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.peak.isPeak = true
            try expect(baseSnapshot.cardDiffers(from: dataSnapshot, id: .peak), "peak flip captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.resetCards.rows = [.init(name: "5 小时卡", detail: "明天 08:00 过期", warning: false)]
            try expect(baseSnapshot.cardDiffers(from: dataSnapshot, id: .resetCards), "reset card rows captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.usage.today.models = [.init(name: "glm-4.7", tokensText: "1.20M")]
            try expect(baseSnapshot.cardDiffers(from: dataSnapshot, id: .usage), "usage model detail captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.daily.buckets = [GLMDayBucket(day: Date(timeIntervalSince1970: 1_800_000_000), tokens: 1)]
            try expect(baseSnapshot.cardDiffers(from: dataSnapshot, id: .daily), "daily buckets captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.history.browser.selectedCycleID = UUID()
            try expect(baseSnapshot.cardDiffers(from: dataSnapshot, id: .history), "history browser captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.mcp.contentLine = "网络搜索 1 次 · 网页读取 1 次"
            try expect(baseSnapshot.cardDiffers(from: dataSnapshot, id: .mcp), "mcp content captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.speed.rows = [.init(name: "glm-5.3-flashx", statA: "153 tok/s", statB: "首字2.3s")]
            try expect(baseSnapshot.cardDiffers(from: dataSnapshot, id: .speed), "speed rows captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.cache.contentLine = "今日暂无数据"
            try expect(baseSnapshot.cardDiffers(from: dataSnapshot, id: .cache), "cache content captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.accountEmail = "user@example.com"
            try expect(baseSnapshot != dataSnapshot, "header email captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.updateMessage = "预览：当前已是最新版本"
            try expect(baseSnapshot != dataSnapshot, "footer message captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.quotaFailure = "刷新失败"
            try expect(baseSnapshot != dataSnapshot, "footer failure captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.quotaLastOKText = "14:32"
            try expect(baseSnapshot != dataSnapshot, "footer quota last-OK captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.refreshInFlight = true
            try expect(baseSnapshot != dataSnapshot, "footer refresh-in-flight captured")
            try expect(!baseSnapshot.containsStructuralChange(to: dataSnapshot), "refresh-in-flight is footer-local, not structural")
            dataSnapshot = baseSnapshot
            dataSnapshot.refreshBusy = true
            try expect(baseSnapshot != dataSnapshot && !baseSnapshot.containsStructuralChange(to: dataSnapshot),
                       "footer delayed-busy state captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.refreshReceipt = GLMRefreshReceipt(text: "额度无变化", changedWindows: [], settlement: receiptBefore)
            try expect(baseSnapshot != dataSnapshot && !baseSnapshot.containsStructuralChange(to: dataSnapshot),
                       "footer refresh receipt captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.failureSummary = failureSummary
            try expect(baseSnapshot != dataSnapshot && !baseSnapshot.containsStructuralChange(to: dataSnapshot),
                       "footer failure summary captured")
            // 量化稳定性：亚 0.5% 漂移不产生快照差异（否则 10s 刷新会每轮打脏快照）；
            // 真实跨档位变化仍然被捕
            let smallDrift = GLMPanelSnapshot.quantizedRatio(0.32)
            let sameBucket = GLMPanelSnapshot.quantizedRatio(0.322)
            let nextBucket = GLMPanelSnapshot.quantizedRatio(0.36)
            try expect(smallDrift.band == sameBucket.band && smallDrift.fill == sameBucket.fill, "sub-0.5% drift quantized away")
            try expect(smallDrift.fill != nextBucket.fill && smallDrift.band != GLMPanelSnapshot.quantizedRatio(0.795).band,
                       "real ratio change survives quantization")
            let browserA = GLMQuotaHistoryBrowser()
            var browserB = browserA
            try expect(browserA == browserB, "browser equatable synthesized")
            browserB.loadedLimit += 12
            try expect(browserA != browserB, "browser loadedLimit change captured")
            // 结构变化分类：布局/展开收起/横幅/进度行 → 整棵重建；卡内数值变化 → 逐卡
            dataSnapshot = baseSnapshot
            dataSnapshot.layout.setVisible(false, for: .mcp)
            try expect(baseSnapshot.containsStructuralChange(to: dataSnapshot), "layout change is structural")
            for id in [GLMPanelCardID.mcp, .speed, .cache] {
                dataSnapshot = baseSnapshot
                dataSnapshot.layout.toggleDetail(id)
                try expect(baseSnapshot.containsStructuralChange(to: dataSnapshot), "expansion change is structural")
            }
            dataSnapshot = baseSnapshot
            dataSnapshot.speed.period = .today
            try expect(baseSnapshot.containsStructuralChange(to: dataSnapshot), "speed period is structural")
            dataSnapshot = baseSnapshot
            dataSnapshot.cache.period = .thirtyDays
            try expect(baseSnapshot.containsStructuralChange(to: dataSnapshot), "cache period is structural")
            dataSnapshot = baseSnapshot
            dataSnapshot.updateConfirmation = .init(tag: "v1", notes: "n")
            try expect(baseSnapshot.containsStructuralChange(to: dataSnapshot), "confirmation banner is structural")
            dataSnapshot = baseSnapshot
            dataSnapshot.updateProgressActive = true
            try expect(baseSnapshot.containsStructuralChange(to: dataSnapshot), "progress row is structural")
            dataSnapshot = baseSnapshot
            dataSnapshot.showingCardSettings = true
            try expect(baseSnapshot.containsStructuralChange(to: dataSnapshot), "settings page is structural")
            dataSnapshot = baseSnapshot
            dataSnapshot.quota.fiveHour.percentText = "42%"
            try expect(!baseSnapshot.containsStructuralChange(to: dataSnapshot), "card data change is not structural")
            dataSnapshot = baseSnapshot
            dataSnapshot.material = GLMPanelMaterial(style: .classicMaterial, dark: false, increasedContrast: false)
            try expect(!baseSnapshot.containsStructuralChange(to: dataSnapshot), "material change is not structural")
            for id in GLMPanelCardID.allCases {
                try expect(baseSnapshot.cardDiffers(from: dataSnapshot, id: id), "material change missed card \(id)")
            }

            let surfaceCard = GLMPanelCard()
            var previousFill: CGColor?
            for name in [NSAppearance.Name.aqua, .darkAqua] {
                surfaceCard.appearance = NSAppearance(named: name)
                surfaceCard.updateLayer()
                guard let fill = surfaceCard.layer?.backgroundColor,
                      let border = surfaceCard.layer?.borderColor else {
                    throw Failure(description: "panel card colors missing")
                }
                try expect(abs(fill.alpha - 1) < 0.001 && abs(border.alpha - 0.085) < 0.001,
                           "solid panel card opacity changed for \(name.rawValue)")
                try expect(surfaceCard.layer?.borderWidth == 0.5 && surfaceCard.layer?.shadowOpacity == 0,
                           "panel card border or shadow changed")
                if let previousFill = previousFill {
                    try expect(fill != previousFill, "panel card color did not respond to appearance")
                }
                previousFill = fill
            }
            // 更新检查与脚本都只认附件完整的 Release；最新空 Release 不遮挡最近可安装版本
            let zip = "https://github.com/JUNX7764/Glmusage/releases/download/v1.0.11/GlmUsage.zip"
            let zipAsset = ["name": "GlmUsage.zip", "browser_download_url": zip]
            let checksumAsset = ["name": "GlmUsage.zip.sha256", "browser_download_url": zip + ".sha256"]
            let completeRelease: [String: Any] = [
                "tag_name": "v1.0.11", "draft": false, "prerelease": false,
                "assets": [zipAsset, checksumAsset],
            ]
            let emptyRelease: [String: Any] = [
                "tag_name": "v1.0.12", "draft": false, "prerelease": false, "assets": [],
            ]
            let zipOnlyRelease: [String: Any] = [
                "tag_name": "v1.0.13", "draft": false, "prerelease": false,
                "assets": [["name": "GlmUsage.zip"]],
            ]
            try expect(UpdateCheck.latestDownloadableTag(in: [emptyRelease, completeRelease]) == "v1.0.11",
                       "empty latest release hid downloadable release")
            try expect(UpdateCheck.latestDownloadableTag(in: [zipOnlyRelease]) == nil,
                       "release without SHA256 accepted")
            try expect(UpdateCheck.latestDownloadableTag(in: [emptyRelease]) == nil,
                       "release without assets accepted")
            for assets in [[zipAsset, zipAsset, checksumAsset],
                           [zipAsset, ["name": "GlmUsage.zip.sha256", "browser_download_url": "https://example.invalid/other"]]] {
                var wrong = completeRelease
                wrong["assets"] = assets
                try expect(UpdateCheck.latestDownloadableTag(in: [wrong]) == nil,
                           "updater must not offer mismatched or duplicated assets")
            }
            var notedRelease = completeRelease; notedRelease["body"] = "测试说明"
            let selectedRelease = UpdateCheck.latestDownloadableRelease(in: [emptyRelease, notedRelease])
            try expect(selectedRelease?.tag == "v1.0.11" && selectedRelease?.notes == "测试说明", "notes belong to selected release")
            for tag in ["v2", "v2..1", "v2.1-beta", "V2.1", "v2.1\n"] {
                var invalidTag = completeRelease
                invalidTag["tag_name"] = tag
                try expect(UpdateCheck.latestDownloadableTag(in: [invalidTag, completeRelease]) == "v1.0.11",
                           "updater offered an uninstallable release tag")
            }
            var prerelease = completeRelease
            prerelease["prerelease"] = true
            try expect(UpdateCheck.latestDownloadableTag(in: [prerelease, completeRelease]) == "v1.0.11",
                       "prerelease not skipped")

            // ---- 每日用量：严格解析/聚合/比较（合成 fixture；2026-11-06 真实接口只读验收已过）----
            // 生产 Gate 已开启，口径 = 验收口径（granularity=daily、"yyyy-MM-dd" 日标签）；
            // 此断言防止口径漂移时无人察觉：若未来验收推翻日粒度口径，须同步翻转此断言
            try expect(GLMDailyUsage.productionGateConfirmed == true,
                       "production daily gate must stay on after 2026-11-06 real-interface verification")
            let shanghai = TimeZone(identifier: "Asia/Shanghai")!
            var shanghaiCal = Calendar(identifier: .gregorian)
            shanghaiCal.timeZone = shanghai
            func shDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0) -> Date {
                shanghaiCal.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
            }
            // 合法序列：两模型按下标对齐 → 逐日求和（2026-11-06 真实验收口径：日粒度 yyyy-MM-dd）
            let okTimeline = GLMDailyUsage.parseTimeline([
                "x_time": ["2026-11-03", "2026-11-04", "2026-11-05"],
                "modelDataList": [
                    ["modelName": "glm-5.3", "tokensUsage": [100, 200, 0]],
                    ["modelName": "glm-5.3-flash", "tokensUsage": [0, 50, 50]]
                ]
            ], timeZone: shanghai)
            try expect(okTimeline?.totals == [100, 250, 50], "valid timeline totals wrong")

            // 异常序列整体拒绝（未知不得当 0）
            func rejected(_ mutate: (inout [String: Any]) -> Void) -> Bool {
                var payload: [String: Any] = [
                    "x_time": ["2026-11-04", "2026-11-05"],
                    "modelDataList": [["modelName": "m", "tokensUsage": [1, 2]]]
                ]
                mutate(&payload)
                return GLMDailyUsage.parseTimeline(payload, timeZone: shanghai) == nil
            }
            try expect(rejected { $0.removeValue(forKey: "x_time") }, "missing x_time accepted")
            try expect(rejected { $0["x_time"] = "oops" }, "non-array x_time accepted")
            try expect(rejected { $0.removeValue(forKey: "modelDataList") }, "missing modelDataList accepted")
            try expect(rejected { $0["modelDataList"] = [] }, "empty modelDataList accepted")
            try expect(rejected { $0["modelDataList"] = "oops" }, "non-array modelDataList accepted")
            try expect(rejected {
                var labels = $0["x_time"] as? [String] ?? []
                labels[1] = "2026/11/05"
                $0["x_time"] = labels
            }, "separator-loose label accepted")
            try expect(rejected {
                var labels = $0["x_time"] as? [String] ?? []
                labels[1] = "2026-11-5"
                $0["x_time"] = labels
            }, "non-zero-padded label accepted")
            try expect(rejected {
                var labels = $0["x_time"] as? [String] ?? []
                labels[1] = "2026-11-05 01:00:00"
                $0["x_time"] = labels
            }, "hour-format label accepted")
            try expect(rejected {
                var labels = $0["x_time"] as? [String] ?? []
                labels[1] = "garbage"
                $0["x_time"] = labels
            }, "garbage label accepted")
            try expect(rejected {
                var labels = $0["x_time"] as? [String] ?? []
                labels[1] = labels[0]
                $0["x_time"] = labels
            }, "duplicate label accepted")
            try expect(rejected {
                var models = $0["modelDataList"] as? [[String: Any]] ?? []
                models[0]["tokensUsage"] = [1]
                $0["modelDataList"] = models
            }, "tokensUsage length mismatch accepted")
            try expect(rejected {
                var models = $0["modelDataList"] as? [[String: Any]] ?? []
                models[0]["tokensUsage"] = [1, -2]
                $0["modelDataList"] = models
            }, "negative token accepted")
            try expect(rejected {
                var models = $0["modelDataList"] as? [[String: Any]] ?? []
                models[0]["tokensUsage"] = [1, NSNull()]
                $0["modelDataList"] = models
            }, "null token accepted")
            try expect(rejected {
                var models = $0["modelDataList"] as? [[String: Any]] ?? []
                models[0]["tokensUsage"] = [1, true]
                $0["modelDataList"] = models
            }, "boolean token accepted")
            try expect(rejected {
                var models = $0["modelDataList"] as? [[String: Any]] ?? []
                models[0]["tokensUsage"] = [1, "NaN"]
                $0["modelDataList"] = models
            }, "non-finite token accepted")

            // 同名模型重复行 → 双计风险，整体拒绝；求和溢出 → 拒绝
            try expect(rejected {
                $0["modelDataList"] = [["modelName": "glm-5.3", "tokensUsage": [1, 2]],
                                       ["modelName": "glm-5.3", "tokensUsage": [3, 4]]]
            }, "duplicate model name accepted")
            try expect(rejected {
                $0["x_time"] = ["2026-11-05"]
                $0["modelDataList"] = [["modelName": "a", "tokensUsage": [1e308]],
                                       ["modelName": "b", "tokensUsage": [1e308]]]
            }, "overflowing model sum accepted")

            // 聚合（日粒度直映射口径）：桶 = 今日-29 ... 今日（含今日部分累计）；窗口外丢弃；缺日 = nil
            let frameNow = shDate(2026, 11, 6, 15)
            let windowStart = frameNow.addingTimeInterval(-30 * 86400)   // 2026-10-07 15:00 → 起点日=今日-30，止步窗外
            let frameTimes: [Date] = [shDate(2026, 10, 6), shDate(2026, 10, 7),
                                      shDate(2026, 11, 5), shDate(2026, 11, 6)]
            let frameTotals: [Double] = [100, 7, 240, 999]
            let frame = GLMDailyUsage.frame(from: GLMDailyUsage.Timeline(times: frameTimes, totals: frameTotals),
                                            calendar: shanghaiCal, now: frameNow, coverageStart: windowStart)
            try expect(frame?.count == 30, "daily frame must have 30 buckets")
            try expect(frame?.first?.day == shDate(2026, 10, 8) && frame?.first?.tokens == nil,
                       "oldest bucket must be today-29 without records (nil, not zero)")
            try expect(frame?.last?.day == shDate(2026, 11, 6) && frame?.last?.tokens == 999,
                       "last bucket must be today with its partial-day total")
            try expect(frame?.contains(where: { $0.day == shDate(2026, 11, 5) && $0.tokens == 240 }) == true,
                       "yesterday bucket wrong")
            try expect(frame?.contains(where: { $0.day == shDate(2026, 10, 6) }) == false,
                       "label before oldest leaked into frame")
            try expect(frame?.contains(where: { $0.day == shDate(2026, 10, 7) }) == false,
                       "window-start day (today-30) must stay outside the today-inclusive frame")
            try expect(frame?.contains(where: { $0.day == shDate(2026, 11, 4) && $0.tokens == nil }) == true,
                       "day without records became zero")
            // 非有限日总量防御（直接构造 Timeline 的越界用法也不得漏过）
            let badFrame = GLMDailyUsage.frame(
                from: GLMDailyUsage.Timeline(times: [shDate(2026, 11, 5)], totals: [.infinity]),
                calendar: shanghaiCal, now: frameNow)
            try expect(badFrame == nil, "non-finite day total accepted")

            // 日粒度口径下无小时网格/DST 敏感逻辑（原 23/25 小时日用例随网格推断一并移除；
            // 标签→日期换算由 parseTimeline 的 round-trip 校验与 timeZone 参数保证）

            // 比较（PRD §6.3）：持平/新增/百分比/缺失；缺失不能当 0
            func bucket(_ tokens: Double?) -> GLMDayBucket {
                GLMDayBucket(day: shDate(2026, 11, 5), tokens: tokens)
            }
            try expect(GLMUsageComparison.outcome(current: 0, base: 0) == .flat, "both-zero must be 持平")
            try expect(GLMUsageComparison.outcome(current: 1500, base: 0).text == "新增 1.50K", "base-zero must be 新增")
            try expect(GLMUsageComparison.outcome(current: 1074, base: 1000).text == "+7.4%", "percent text wrong")
            try expect(GLMUsageComparison.outcome(current: 926, base: 1000).text == "-7.4%", "negative percent text wrong")
            try expect(GLMUsageComparison.outcome(current: 1074, base: 1000).direction == .increase
                       && GLMUsageComparison.outcome(current: 926, base: 1000).direction == .decrease
                       && GLMUsageComparison.outcome(current: 1, base: 0).direction == .increase
                       && GLMUsageComparison.outcome(current: 0, base: 0).direction == .neutral
                       && GLMUsageComparison.outcome(current: nil, base: 1).direction == .neutral,
                       "comparison direction classification wrong")
            try expect(GLMUsageComparison.outcome(current: 1000, base: 1000) == .flat, "equal values must be 持平")
            try expect(GLMUsageComparison.outcome(current: 9998, base: 10000) == .flat, "tiny negative pct must be flat (no -0.0%)")
            try expect(GLMUsageComparison.outcome(current: 10002, base: 10000) == .flat, "tiny positive pct must be flat")
            try expect(GLMUsageComparison.outcome(current: 9990, base: 10000).text == "-0.1%", "just above flat threshold must still show percent")
            try expect(GLMUsageComparison.outcome(current: 1000, base: nil) == .insufficient, "missing base became zero")
            try expect(GLMUsageComparison.sum([bucket(1), bucket(nil), bucket(1)]) == nil,
                       "sum treated missing day as zero")
            try expect(GLMUsageComparison.sum([bucket(0), bucket(0)]) == 0, "zero-day sum rejected")
            let sparsePair = GLMUsageComparison.dailyPair(buckets: [bucket(nil), bucket(1), bucket(2), bucket(nil),
                bucket(nil), bucket(nil), bucket(nil), bucket(nil), bucket(nil), bucket(nil), bucket(nil), bucket(nil),
                bucket(10), bucket(10), bucket(10), bucket(10), bucket(10), bucket(10), bucket(10)])
            try expect(sparsePair.weekOnWeek == .insufficient, "14-day coverage not proven but compared")
            let fullPair = GLMUsageComparison.dailyPair(buckets:
                Array(repeating: bucket(10), count: 13) + [bucket(20)])
            try expect(fullPair.dayOnDay.text == "+100.0%" && fullPair.weekOnWeek.text == "+14.3%",
                       "dailyPair math wrong (20v10 day, 80v70 week)")
            try expect(fullPair.dayOnDay.isMuted == false && sparsePair.weekOnWeek.isMuted == true,
                       "comparison muted flag wrong")

            // 每日基准日：今日部分累计与缺失日拒绝，真实 0 日允许；差值永远是绝对 Token 差而非百分比。
            let dailyNow = shDate(2026, 11, 5).addingTimeInterval(43_200)
            let dailyToday = GLMDayBucket(day: shDate(2026, 11, 5), tokens: 500)
            let dailyMissing = GLMDayBucket(day: shDate(2026, 11, 4), tokens: nil)
            let dailyZero = GLMDayBucket(day: shDate(2026, 11, 3), tokens: 0)
            let dailyHundred = GLMDayBucket(day: shDate(2026, 11, 2), tokens: 100)
            try expect(GLMDailyComparisonState.comparableAmount(dailyToday, now: dailyNow,
                                                                 calendar: shanghaiCal) == nil
                       && GLMDailyComparisonState.comparableAmount(dailyMissing, now: dailyNow,
                                                                    calendar: shanghaiCal) == nil
                       && GLMDailyComparisonState.comparableAmount(dailyZero, now: dailyNow,
                                                                    calendar: shanghaiCal) == 0,
                       "today/missing rejected and true zero accepted")
            try expect(GLMDailyComparisonState.difference(from: dailyZero, to: dailyZero,
                                                           now: dailyNow, calendar: shanghaiCal) == 0
                       && GLMDailyComparisonState.difference(from: dailyZero, to: dailyHundred,
                                                              now: dailyNow, calendar: shanghaiCal) == 100
                       && GLMDailyComparisonState.difference(from: dailyHundred, to: dailyToday,
                                                              now: dailyNow, calendar: shanghaiCal) == nil,
                       "daily absolute token difference")
            var dailyState = GLMDailyComparisonState()
            try expect(!dailyState.toggle(index: 0, buckets: [dailyToday], now: dailyNow, calendar: shanghaiCal)
                       && !dailyState.toggle(index: 0, buckets: [dailyMissing], now: dailyNow, calendar: shanghaiCal)
                       && dailyState.baselineDay == nil, "invalid baseline must be rejected")
            try expect(dailyState.toggle(index: 0, buckets: [dailyZero], now: dailyNow, calendar: shanghaiCal)
                       && dailyState.baselineDay == dailyZero.day, "zero baseline selection")
            try expect(dailyState.toggle(index: 0, buckets: [dailyZero], now: dailyNow, calendar: shanghaiCal)
                       && dailyState.baselineDay == nil && !dailyState.cancel(),
                       "same baseline toggles off and repeated cancel is a no-op")
            try expect(dailyState.toggle(index: 0, buckets: [dailyZero], now: dailyNow, calendar: shanghaiCal)
                       && dailyState.toggle(index: 0, buckets: [dailyHundred], now: dailyNow, calendar: shanghaiCal)
                       && dailyState.baselineDay == dailyHundred.day && dailyState.cancel(),
                       "baseline replacement and Esc cancellation")
            dailyState = GLMDailyComparisonState(baselineDay: dailyZero.day)
            try expect(dailyState.validate(buckets: [dailyToday, dailyMissing], now: dailyNow,
                                            calendar: shanghaiCal) && dailyState.baselineDay == nil,
                       "refresh invalidates missing or today baseline")
            let oldDays = [dailyHundred, dailyZero, dailyMissing]
            let shifted = oldDays + [dailyToday]
            dailyState = .init(baselineDay: dailyHundred.day)
            try expect(GLMDailyComparisonState.remappedSelection(0, from: oldDays, to: shifted, visibleDays: 3) == nil
                       && GLMDailyComparisonState.remappedSelection(1, from: oldDays, to: shifted, visibleDays: 3) == 1
                       && dailyState.validate(buckets: shifted, now: dailyNow, visibleDays: 3, calendar: shanghaiCal),
                       "an offscreen date must not remain selected or pinned after midnight")

            // 头部邮箱门禁（resolveAccountEmail 全集成路径，不读真实凭据）：
            // env 覆盖 / 单候选 / 多候选 / 无有效 OAuth → 一律隐藏；仅纯 OAuth 回退 + rawProfile.email 展示
            let userEmailJSON = #"{"id":"x","username":"User","displayName":"User","rawProfile":{"email":"User@Example.com"}}"#
            let userNameLikeJSON = #"{"id":"x","username":"user@example.com","displayName":"user@example.com","rawProfile":{"name":"user@example.com"}}"#
            let topLevelEmailJSON = #"{"id":"x","email":"user@example.com"}"#
            // 假凭据仅在内存中生成，覆盖 v1 解密、v2 降级及 API Key 覆盖。
            let fixtureSecret = "offline-fixture-secret"
            let fixtureKey = SymmetricKey(data: SHA256.hash(data: Data(fixtureSecret.utf8)))
            let fixtureBox = try AES.GCM.seal(Data("fixture-token".utf8), using: fixtureKey)
            func b64url(_ data: Data) -> String {
                data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                    .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            }
            let fixtureV1 = "enc:v1:" + b64url(Data(fixtureBox.nonce)) + "." + b64url(fixtureBox.tag) + "." + b64url(fixtureBox.ciphertext)
            let fixtureInfoBox = try AES.GCM.seal(Data(userEmailJSON.utf8), using: fixtureKey)
            let fixtureInfo = "enc:v1:" + b64url(Data(fixtureInfoBox.nonce)) + "." + b64url(fixtureInfoBox.tag) + "." + b64url(fixtureInfoBox.ciphertext)
            let zcodeRecord = ["oauth:bigmodel:access_token": fixtureV1, "oauth:bigmodel:user_info": fixtureInfo]
            try expect(CredStore.zcodeAccountEmail(record: zcodeRecord, secret: fixtureSecret) == "user@example.com", "ZCode email fixture unavailable")
            try expect(CredStore.zcodeAccountEmail(record: ["oauth:bigmodel:user_info": fixtureInfo], secret: fixtureSecret) == nil, "ZCode email accepted without login token")
            try expect(CredStore.zcodeAccountEmail(record: zcodeRecord, secret: "wrong") == nil, "ZCode email accepted without correct key")
            try expect(CredStore.decrypt(fixtureV1, secret: fixtureSecret) == "fixture-token", "v1 fixture failed")
            try expect(CredStore.decrypt(fixtureV1, secret: "wrong") == nil, "wrong v1 key accepted")

            // OAuth 历史身份证明决策矩阵（守卫镜像邮箱展示）：分区与 apiKey material 域隔离
            let identityInfoJSON = #"{"id":" fixture-acct-1 ","username":"User","displayName":"User","rawProfile":{"email":"User@Example.com"}}"#
            let identityInfoBox = try AES.GCM.seal(Data(identityInfoJSON.utf8), using: fixtureKey)
            let identityInfo = "enc:v1:" + b64url(Data(identityInfoBox.nonce)) + "." + b64url(identityInfoBox.tag) + "." + b64url(identityInfoBox.ciphertext)
            let identityRecord = ["oauth:bigmodel:access_token": fixtureV1, "oauth:bigmodel:user_info": identityInfo]
            try expect(CredStore.oauthHistoryIdentity(record: identityRecord, secret: fixtureSecret) == "fixture-acct-1", "OAuth 身份取 user_info 顶层 id（含去空白）")
            try expect(CredStore.oauthHistoryIdentity(record: ["oauth:bigmodel:user_info": identityInfo], secret: fixtureSecret) == nil, "无 access_token 时身份不可证")
            try expect(CredStore.oauthHistoryIdentity(record: identityRecord, secret: "wrong") == nil, "解密失败身份不可证")
            let noIdBox = try AES.GCM.seal(Data(#"{"username":"User"}"#.utf8), using: fixtureKey)
            let noIdInfo = "enc:v1:" + b64url(Data(noIdBox.nonce)) + "." + b64url(noIdBox.tag) + "." + b64url(noIdBox.ciphertext)
            try expect(CredStore.oauthHistoryIdentity(record: ["oauth:bigmodel:access_token": fixtureV1, "oauth:bigmodel:user_info": noIdInfo], secret: fixtureSecret) == nil, "user_info 无 id 时身份不可证")
            let candidateRecord = identityRecord.merging(["bigmodel:api-key:coding-plan:x": fixtureV1]) { current, _ in current }
            try expect(CredStore.oauthHistoryIdentity(record: candidateRecord, secret: fixtureSecret) == nil, "存在 api-key 候选时身份不可证")
            let identityTyped = CredStore.resolvePlanCredentialTyped(record: identityRecord, secret: fixtureSecret)
            try expect(identityTyped.mode == .oauth && identityTyped.oauthHistoryIdentity == "fixture-acct-1", "Typed credential 携带 OAuth 身份")
            try expect(identityTyped.context?.partition == GLMQuotaHistoryContext.oauth(userInfoId: "fixture-acct-1").partition, "context 走 oauth 分区工厂")
            try expect(GLMQuotaHistoryContext.oauth(userInfoId: "fixture-acct-1").partition != GLMQuotaHistoryContext.apiKey("fixture-acct-1").partition, "oauth 与 apiKey material 域隔离")
            try expect(GLMQuotaHistoryContext.oauth(userInfoId: "fixture-acct-1") == GLMQuotaHistoryContext.oauth(userInfoId: "fixture-acct-1"), "同 id 分区稳定（token 轮换不碎裂）")
            var savedFixture = "old"
            var calls = 0
            let saveFixture: (String) -> GLMPlanKeychain.Change = { candidate in calls += 1; savedFixture = candidate; return .confirmed }
            let invalidOutcome = GLMPlanConnection.commit(UsageData(), key: "new", save: saveFixture)
            try expect(invalidOutcome == .invalid && calls == 0 && savedFixture == "old", "invalid key changed saved key")
            let validQuota = Fetcher.parseQuota(["limits": [
                ["type": "CREDIT_LIMIT", "unit": 3, "number": 5, "usage": 10, "currentValue": 1, "remaining": 9, "percentage": 10],
                ["type": "CREDIT_LIMIT", "unit": 6, "number": 1, "usage": 10, "currentValue": 1, "remaining": 9, "percentage": 10]
            ]], error: nil, now: Date())
            if validQuota.fiveHour != nil && validQuota.week != nil {
                try expect(GLMPlanConnection.commit(validQuota, key: "new", save: { _ in .failed }) == .saveFailed && savedFixture == "old", "failed save changed saved key")
                try expect(GLMPlanConnection.commit(validQuota, key: "new", save: { _ in .unknown }) == .unknown, "unconfirmed save lost")
                try expect(GLMPlanConnection.commit(validQuota, key: "new", save: saveFixture) == .connected && savedFixture == "new", "verified key not saved")
            } else { throw Failure(description: "quota connection fixture invalid") }
            let syntheticURL = "https://example.invalid/test"
            try expect(Fetcher.authRequest(syntheticURL, apiKey: "fixture", rawKey: true)?.value(forHTTPHeaderField: "Authorization") == "fixture", "saved key monitor header changed")
            try expect(Fetcher.authRequest(syntheticURL, apiKey: "fixture")?.value(forHTTPHeaderField: "Authorization") == "Bearer fixture", "legacy header changed")
            // v2 os 解密（2026-11-11 ZCode 自动迁移的新凭据格式，密钥托管 login keychain）：
            // 全部走注入密钥的纯函数路径，不触真实 keychain。
            let v2Key = Data((0..<32).map { UInt8($0) })
            let v2Box = try AES.GCM.seal(Data("fixture-token".utf8), using: SymmetricKey(data: v2Key))
            let fixtureV2OS = "enc:v2:os:" + CredStore.sha256HexPrefix(v2Key, 24) + ":"
                + b64url(Data(v2Box.nonce)) + "." + b64url(v2Box.tag) + "." + b64url(v2Box.ciphertext)
            try expect(CredStore.decryptV2OS(fixtureV2OS, osKey: v2Key) == "fixture-token", "v2 os roundtrip failed")
            try expect(CredStore.decryptV2OS(fixtureV2OS, osKey: Data((1..<33).map { UInt8($0) })) == nil, "wrong v2 os key accepted")
            try expect(CredStore.decryptV2OS("enc:v2:os:deadbeef:nonsense.nonsense.nonsense", osKey: v2Key) == nil, "bad v2 digest accepted")
            try expect(CredStore.decrypt("enc:v2:os:fixture:opaque", systemKey: Data()) == nil, "v2 malformed must fail")
            let v2InfoBox = try AES.GCM.seal(Data(userEmailJSON.utf8), using: SymmetricKey(data: v2Key))
            let v2Info = "enc:v2:os:" + CredStore.sha256HexPrefix(v2Key, 24) + ":"
                + b64url(Data(v2InfoBox.nonce)) + "." + b64url(v2InfoBox.tag) + "." + b64url(v2InfoBox.ciphertext)
            let zcodeV2Record = ["oauth:bigmodel:access_token": fixtureV2OS, "oauth:bigmodel:user_info": v2Info]
            try expect(CredStore.zcodeAccountEmail(record: zcodeV2Record, systemKey: v2Key) == "user@example.com", "v2 ZCode email unavailable")
            try expect(CredStore.zcodeAccountEmail(record: zcodeV2Record, systemKey: Data(repeating: 9, count: 32)) == nil, "v2 email accepted wrong key")
            let fixtureV2 = ["oauth:bigmodel:access_token": fixtureV2OS, "zcodejwttoken": fixtureV2OS]
            try expect(CredStore.resolvePlanCredentialTyped(record: fixtureV2, systemKey: v2Key).mode == .oauth,
                       "OAuth credential source incorrectly persisted")
            let typedAPIRecord = ["coding-plan:api-key:bigmodel": fixtureV2OS, "oauth:bigmodel:access_token": fixtureV2OS]
            try expect(CredStore.resolvePlanCredentialTyped(record: typedAPIRecord, systemKey: v2Key).mode == .apiKey,
                       "API candidate source incorrectly treated as OAuth")
            let upgradedPlan = CredStore.resolvePlanCredential(record: fixtureV2, systemKey: v2Key)
            try expect(upgradedPlan.key == "fixture-token", "v2 os plan credential failed")
            let upgradedReset = CredStore.resolveResetCredential(record: fixtureV2, systemKey: v2Key)
            try expect(upgradedReset.tokens?.jwt == "fixture-token" && upgradedReset.tokens?.maas == "fixture-token", "v2 os reset credential failed")
            let opaqueV2 = ["oauth:bigmodel:access_token": "enc:v2:os:fixture:opaque", "zcodejwttoken": "enc:v2:os:fixture:opaque"]
            // 已授权仍解不开（ZCode 再改格式）→ 升级提示；密钥未授权 → 待授权提示
            try expect(CredStore.resolvePlanCredential(record: opaqueV2, systemKey: Data()).error == CredStore.newCredentialMessage, "v2 plan status missing")
            try expect(CredStore.resolveResetCredential(record: opaqueV2, systemKey: Data()).error == CredStore.newCredentialMessage, "v2 reset status missing")
            try expect(CredStore.v2FailureMessage(systemKey: nil) == CredStore.v2LockedMessage, "v2 locked classification wrong")
            try expect(CredStore.v2FailureMessage(systemKey: Data()) == CredStore.newCredentialMessage, "v2 upgraded classification wrong")
            try expect(CredStore.resolvePlanCredential(envValue: "fixture-api-key", record: fixtureV2).key == "fixture-api-key", "API override lost")
            let legacy = ["oauth:bigmodel:access_token": fixtureV1, "zcodejwttoken": fixtureV1]
            try expect(CredStore.resolvePlanCredential(envValue: "  fixture-key\r\n", record: legacy).key == "fixture-key"
                       && CredStore.resolvePlanCredential(envValue: "\n ", record: legacy, secret: fixtureSecret).key == "fixture-token"
                       && CredStore.resolvePlanCredential(envValue: "first\nsecond", record: legacy, secret: fixtureSecret).key == nil,
                       "environment override and fallback must agree on whitespace and invalid keys")
            try expect(CredStore.resolvePlanCredential(record: legacy, secret: fixtureSecret).key == "fixture-token", "legacy OAuth fallback failed")
            try expect(CredStore.resolveResetCredential(record: legacy, secret: fixtureSecret).tokens?.jwt == "fixture-token", "legacy reset credential failed")
            try expect(CredStore.resolvePlanCredential(record: [:]).error != CredStore.newCredentialMessage, "missing credential misclassified")
            try expect(CredStore.resolvePlanCredential(record: ["oauth:bigmodel:user_info": "enc:v2:os:fixture:opaque"]).error != CredStore.newCredentialMessage, "unrelated v2 misclassified")
            try expect(CredStore.resolvePlanCredential(record: ["coding-plan:api-key": "enc:v2:env:fixture:opaque"]).error == CredStore.newCredentialMessage, "v2 env not detected")
            let mixed = ["coding-plan:api-key:bigmodel": "enc:v2:os:fixture:opaque", "coding-plan:api-key:zai": fixtureV1, "oauth:bigmodel:access_token": fixtureV1]
            let mixedPlan = CredStore.resolvePlanCredential(record: mixed, secret: fixtureSecret, systemKey: Data())
            try expect(mixedPlan.key == nil && mixedPlan.error == CredStore.newCredentialMessage, "v2 account silently fell back")
            for invalid in ["enc:v3:opaque", "broken", "  "] {
                var unsupported = mixed
                unsupported["coding-plan:api-key:bigmodel"] = invalid
                let result = CredStore.resolvePlanCredentialTyped(record: unsupported, secret: fixtureSecret)
                try expect(result.key == nil && result.context == nil && !result.error.isEmpty,
                           "an unknown or damaged preferred key must not fall through to another account")
            }
            let preferredLegacy = ["coding-plan:api-key:bigmodel": fixtureV1, "coding-plan:api-key:zai": "enc:v2:os:fixture:opaque"]
            try expect(CredStore.resolvePlanCredential(record: preferredLegacy, secret: fixtureSecret).key == "fixture-token", "lower-priority v2 hid usable legacy API key")

            // ZCode 4.0 zai_cn 关联 BigModel（oauth:linked_bigmodel）全路径离线自测：
            // 覆盖纯函数解析、enc:v1/enc:v2:os 凭据与重置卡解析、customerId 隔离、错误分类、
            // 禁止高优先级静默降级、以及不从 oauth:zai_cn:user_info 误读邮箱。
            func sealV1(_ plain: String) throws -> String {
                let box = try AES.GCM.seal(Data(plain.utf8), using: fixtureKey)
                return "enc:v1:" + b64url(Data(box.nonce)) + "." + b64url(box.tag) + "." + b64url(box.ciphertext)
            }
            func sealV2OS(_ plain: String) throws -> String {
                let box = try AES.GCM.seal(Data(plain.utf8), using: SymmetricKey(data: v2Key))
                return "enc:v2:os:" + CredStore.sha256HexPrefix(v2Key, 24) + ":"
                    + b64url(Data(box.nonce)) + "." + b64url(box.tag) + "." + b64url(box.ciphertext)
            }
            // 纯函数解析边界
            try expect(GLMLinkedBigModel.parse(#"{"userId":"u1","customerId":" cust-42 ","accessToken":" bm-tok-1 "}"#)
                       == GLMLinkedBigModelPayload(accessToken: "bm-tok-1", customerId: "cust-42"), "linked_bigmodel parse normal failed")
            try expect(GLMLinkedBigModel.parse(#"{"userId":"u1","accessToken":"bm-tok-2"}"#)
                       == GLMLinkedBigModelPayload(accessToken: "bm-tok-2", customerId: nil), "linked_bigmodel missing customerId failed")
            try expect(GLMLinkedBigModel.parse(#"{"customerId":"   ","accessToken":"bm-tok-3"}"#)
                       == GLMLinkedBigModelPayload(accessToken: "bm-tok-3", customerId: nil), "linked_bigmodel blank customerId must be nil")
            try expect(GLMLinkedBigModel.parse(#"{"customerId":"cust-42","accessToken":"   "}"#) == nil, "linked_bigmodel blank accessToken must fail")
            try expect(GLMLinkedBigModel.parse(#"{"customerId":"cust-42"}"#) == nil, "linked_bigmodel missing accessToken must fail")
            try expect(GLMLinkedBigModel.parse(#"{"customerId":"cust-42","accessToken":"tok with space"}"#) == nil, "linked_bigmodel inner space accessToken must fail")
            try expect(GLMLinkedBigModel.parse("{\"customerId\":\"cust-42\",\"accessToken\":\"tok\\nline\"}") == nil, "linked_bigmodel inner newline accessToken must fail")
            try expect(GLMLinkedBigModel.parse(#"{"customerId":"cust-42","accessToken":12345}"#) == nil, "linked_bigmodel numeric accessToken must fail")
            try expect(GLMLinkedBigModel.parse(#"{"customerId":12345,"accessToken":"bm-tok-numcust"}"#)
                       == GLMLinkedBigModelPayload(accessToken: "bm-tok-numcust", customerId: nil), "linked_bigmodel numeric customerId must be ignored")
            try expect(GLMLinkedBigModel.parse(#"["not-an-object"]"#) == nil, "linked_bigmodel non-object JSON must fail")
            try expect(GLMLinkedBigModel.parse("not-json") == nil, "linked_bigmodel invalid JSON must fail")

            let linkedJSONWithCust = #"{"userId":"zai-u1","customerId":"cust-linked-1","accessToken":"linked-bm-token"}"#
            let linkedJSONNoCust = #"{"userId":"zai-u1","accessToken":"linked-bm-token-nocust"}"#
            let linkedV1 = try sealV1(linkedJSONWithCust)
            let linkedV1NoCust = try sealV1(linkedJSONNoCust)
            let linkedV2OS = try sealV2OS(linkedJSONWithCust)
            let linkedV2InvalidJSON = try sealV2OS("{broken-json")
            let linkedV2EmptyToken = try sealV2OS(#"{"customerId":"cust-1","accessToken":"  "}"#)
            let zaiUserInfoV1 = try sealV1(userEmailJSON)
            let jwtV1 = try sealV1("linked-jwt-token")
            let jwtV2OS = try sealV2OS("linked-jwt-v2")

            // enc:v1 正常解析 + customerId 同源身份 + 重置卡 + 不误读 zai_cn 邮箱
            let linkedRecordV1: [String: String] = [
                GLMLinkedBigModel.credentialKey: linkedV1,
                "zcodejwttoken": jwtV1,
                "oauth:zai_cn:access_token": fixtureV1,
                "oauth:zai_cn:user_info": zaiUserInfoV1
            ]
            let linkedTypedV1 = CredStore.resolvePlanCredentialTyped(record: linkedRecordV1, secret: fixtureSecret)
            try expect(linkedTypedV1.key == "linked-bm-token" && linkedTypedV1.error.isEmpty && linkedTypedV1.mode == .oauth
                       && linkedTypedV1.isLinkedOAuth && linkedTypedV1.oauthHistoryIdentity == "cust-linked-1", "linked_bigmodel v1 typed resolve failed")
            try expect(linkedTypedV1.context == GLMQuotaHistoryContext.oauthLinked(customerId: "cust-linked-1"),
                       "linked_bigmodel customerId partition must use isolated oauthLinked domain")
            try expect(GLMQuotaHistoryContext.oauthLinked(customerId: "cust-linked-1").partition != GLMQuotaHistoryContext.oauth(userInfoId: "cust-linked-1").partition,
                       "oauthLinked customerId partition must be isolated from direct oauth userInfoId")
            try expect(GLMQuotaHistoryContext.oauthLinked(customerId: "cust-linked-1").partition != GLMQuotaHistoryContext.apiKey("cust-linked-1").partition,
                       "oauthLinked customerId partition must be isolated from apiKey")
            try expect(CredStore.oauthHistoryIdentity(record: linkedRecordV1, secret: fixtureSecret) == "cust-linked-1",
                       "oauthHistoryIdentity linked_bigmodel customerId mismatch")
            let linkedResetV1 = CredStore.resolveResetCredential(record: linkedRecordV1, secret: fixtureSecret)
            try expect(linkedResetV1.tokens?.jwt == "linked-jwt-token" && linkedResetV1.tokens?.maas == "linked-bm-token" && linkedResetV1.error.isEmpty,
                       "linked_bigmodel v1 reset credential failed")
            try expect(linkedTypedV1.context?.mayAttributeReset(planCredential: "linked-bm-token", resetCredential: "linked-bm-token") == true,
                       "linked_bigmodel same-token reset must be attributable")
            try expect(linkedTypedV1.context?.mayAttributeReset(planCredential: "linked-bm-token-rotated", resetCredential: "linked-bm-token") == false,
                       "linked_bigmodel rotated token reset must not be attributable")
            try expect(GLMQuotaHistoryContext.apiKey("sk-key").mayAttributeReset(planCredential: "sk-key", resetCredential: "linked-bm-token") == false,
                       "apiKey plan must never attribute linked_bigmodel reset card")
            try expect(GLMQuotaHistoryContext.apiKey("linked-bm-token").mayAttributeReset(planCredential: "linked-bm-token", resetCredential: "linked-bm-token") == false,
                       "apiKey mode must never attribute reset even with identical token")
            try expect(CredStore.zcodeAccountEmail(record: linkedRecordV1, secret: fixtureSecret) == nil,
                       "zai_cn user_info must never be misread as BigModel email")

            // customerId 缺失时退回本进程会话历史（partition == nil）
            let linkedTypedNoCust = CredStore.resolvePlanCredentialTyped(record: [GLMLinkedBigModel.credentialKey: linkedV1NoCust], secret: fixtureSecret)
            try expect(linkedTypedNoCust.key == "linked-bm-token-nocust" && linkedTypedNoCust.mode == .oauth
                       && linkedTypedNoCust.oauthHistoryIdentity == nil && linkedTypedNoCust.context == .oauth
                       && linkedTypedNoCust.context?.partition == nil, "linked_bigmodel missing customerId must fall back to session history")

            // enc:v2:os 注入 systemKey 正常解析与重置卡解析
            let linkedRecordV2: [String: String] = [GLMLinkedBigModel.credentialKey: linkedV2OS, "zcodejwttoken": jwtV2OS]
            let linkedTypedV2 = CredStore.resolvePlanCredentialTyped(record: linkedRecordV2, systemKey: v2Key)
            try expect(linkedTypedV2.key == "linked-bm-token" && linkedTypedV2.mode == .oauth && linkedTypedV2.oauthHistoryIdentity == "cust-linked-1",
                       "linked_bigmodel v2 os typed resolve failed")
            let linkedResetV2 = CredStore.resolveResetCredential(record: linkedRecordV2, systemKey: v2Key)
            try expect(linkedResetV2.tokens?.jwt == "linked-jwt-v2" && linkedResetV2.tokens?.maas == "linked-bm-token",
                       "linked_bigmodel v2 os reset credential failed")

            // 错误分类：enc:v2:env:、enc:v2:os: 未授权、已解锁仍失败、非法 JSON、空 accessToken
            try expect(CredStore.resolvePlanCredential(record: [GLMLinkedBigModel.credentialKey: "enc:v2:env:fixture:opaque"]).error == CredStore.newCredentialMessage,
                       "linked_bigmodel v2 env not classified")
            try expect(CredStore.resolveResetCredential(record: ["zcodejwttoken": jwtV1, GLMLinkedBigModel.credentialKey: "enc:v2:env:fixture:opaque"], secret: fixtureSecret).error == CredStore.newCredentialMessage,
                       "linked_bigmodel reset v2 env not classified")
            try expect(CredStore.resolvePlanCredential(record: [GLMLinkedBigModel.credentialKey: "enc:v2:os:fixture:opaque"], systemKey: nil).error == CredStore.v2LockedMessage,
                       "linked_bigmodel v2 locked not classified")
            try expect(CredStore.resolvePlanCredential(record: [GLMLinkedBigModel.credentialKey: "enc:v2:os:fixture:opaque"], systemKey: Data()).error == CredStore.newCredentialMessage,
                       "linked_bigmodel v2 unlocked-but-failed not classified")
            try expect(CredStore.resolveResetCredential(record: ["zcodejwttoken": jwtV2OS, GLMLinkedBigModel.credentialKey: "enc:v2:os:fixture:opaque"], systemKey: nil).error == CredStore.v2LockedMessage,
                       "linked_bigmodel reset v2 locked not classified")
            try expect(CredStore.resolveResetCredential(record: ["zcodejwttoken": jwtV2OS, GLMLinkedBigModel.credentialKey: "enc:v2:os:fixture:opaque"], systemKey: Data()).error == CredStore.newCredentialMessage,
                       "linked_bigmodel reset v2 unlocked-but-failed not classified")
            // enc:v2:os 解密成功但 JSON 非法或 accessToken 为空 → missingPlanMessage / 登录凭证不可读（不得误报 v2 锁定/格式升级）
            try expect(CredStore.resolvePlanCredential(record: [GLMLinkedBigModel.credentialKey: linkedV2InvalidJSON], systemKey: v2Key).error == CredStore.missingPlanMessage,
                       "linked_bigmodel invalid JSON misclassified")
            try expect(CredStore.resolvePlanCredential(record: [GLMLinkedBigModel.credentialKey: linkedV2EmptyToken], systemKey: v2Key).error == CredStore.missingPlanMessage,
                       "linked_bigmodel empty accessToken misclassified")
            let resetBadJSON = CredStore.resolveResetCredential(record: ["zcodejwttoken": jwtV2OS, GLMLinkedBigModel.credentialKey: linkedV2InvalidJSON], systemKey: v2Key)
            try expect(resetBadJSON.tokens == nil && resetBadJSON.error != CredStore.v2LockedMessage && resetBadJSON.error != CredStore.newCredentialMessage,
                       "linked_bigmodel reset invalid JSON misclassified as v2 failure")
            let resetEmptyTok = CredStore.resolveResetCredential(record: ["zcodejwttoken": jwtV2OS, GLMLinkedBigModel.credentialKey: linkedV2EmptyToken], systemKey: v2Key)
            try expect(resetEmptyTok.tokens == nil && resetEmptyTok.error != CredStore.v2LockedMessage && resetEmptyTok.error != CredStore.newCredentialMessage,
                       "linked_bigmodel reset empty accessToken misclassified as v2 failure")

            // 优先级与禁止静默降级：高优先级存在且为 enc:v2: 未授权或 env 时，绝不降级读 oauth:linked_bigmodel
            let directOverLinked = ["oauth:bigmodel:access_token": fixtureV1, GLMLinkedBigModel.credentialKey: linkedV1]
            try expect(CredStore.resolvePlanCredential(record: directOverLinked, secret: fixtureSecret).key == "fixture-token",
                       "oauth:bigmodel:access_token must take priority over linked_bigmodel")
            let lockedDirectOverLinked = ["oauth:bigmodel:access_token": "enc:v2:os:fixture:opaque", GLMLinkedBigModel.credentialKey: linkedV1]
            try expect(CredStore.resolvePlanCredential(record: lockedDirectOverLinked, secret: fixtureSecret, systemKey: nil).error == CredStore.v2LockedMessage,
                       "locked oauth:bigmodel:access_token silently fell back to linked_bigmodel")
            try expect(CredStore.resolveResetCredential(record: ["zcodejwttoken": jwtV1, "oauth:bigmodel:access_token": "enc:v2:os:fixture:opaque", GLMLinkedBigModel.credentialKey: linkedV1], secret: fixtureSecret, systemKey: nil).error == CredStore.v2LockedMessage,
                       "locked reset oauth:bigmodel:access_token silently fell back to linked_bigmodel")
            try expect(CredStore.oauthHistoryIdentity(record: lockedDirectOverLinked, secret: fixtureSecret, systemKey: nil) == nil,
                       "locked oauth:bigmodel:access_token leaked linked_bigmodel identity")
            let lockedApiOverLinked = ["coding-plan:api-key:bigmodel": "enc:v2:os:fixture:opaque", GLMLinkedBigModel.credentialKey: linkedV1]
            try expect(CredStore.resolvePlanCredential(record: lockedApiOverLinked, secret: fixtureSecret, systemKey: nil).error == CredStore.v2LockedMessage,
                       "locked preferredApiKey silently fell back to linked_bigmodel")
            let envDirectOverLinked = ["oauth:bigmodel:access_token": "enc:v2:env:fixture:opaque", GLMLinkedBigModel.credentialKey: linkedV1]
            try expect(CredStore.resolvePlanCredential(record: envDirectOverLinked, secret: fixtureSecret).error == CredStore.newCredentialMessage,
                       "v2 env oauth:bigmodel:access_token silently fell back to linked_bigmodel")
            // 高优先级存在损坏 enc:v1: 或纯空白字符串时绝不降级到 oauth:linked_bigmodel
            try expect(CredStore.resolvePlanCredential(record: ["coding-plan:api-key:bigmodel": "enc:v1:broken", GLMLinkedBigModel.credentialKey: linkedV1], secret: fixtureSecret).error == CredStore.missingPlanMessage,
                       "corrupted v1 preferredApiKey silently fell back to linked_bigmodel")
            try expect(CredStore.resolvePlanCredential(record: ["oauth:bigmodel:access_token": "enc:v1:broken", GLMLinkedBigModel.credentialKey: linkedV1], secret: fixtureSecret).error == CredStore.missingPlanMessage,
                       "corrupted v1 oauth:bigmodel:access_token silently fell back to linked_bigmodel")
            try expect(CredStore.resolvePlanCredential(record: ["oauth:bigmodel:access_token": "   ", GLMLinkedBigModel.credentialKey: linkedV1], secret: fixtureSecret).error == CredStore.missingPlanMessage,
                       "whitespace oauth:bigmodel:access_token silently fell back to linked_bigmodel")
            try expect(CredStore.resolveResetCredential(record: ["zcodejwttoken": jwtV1, "oauth:bigmodel:access_token": "enc:v1:broken", GLMLinkedBigModel.credentialKey: linkedV1], secret: fixtureSecret).tokens == nil,
                       "corrupted v1 reset oauth:bigmodel:access_token silently fell back to linked_bigmodel")
            try expect(CredStore.resolveResetCredential(record: ["zcodejwttoken": jwtV1, "oauth:bigmodel:access_token": "   ", GLMLinkedBigModel.credentialKey: linkedV1], secret: fixtureSecret).tokens == nil,
                       "whitespace reset oauth:bigmodel:access_token silently fell back to linked_bigmodel")
            // resolveResetCredential 单边 enc:v2:os: 未授权 + 另一边 enc:v1: 正常
            try expect(CredStore.resolveResetCredential(record: ["zcodejwttoken": "enc:v2:os:fixture:opaque", GLMLinkedBigModel.credentialKey: linkedV1], secret: fixtureSecret, systemKey: nil).error == CredStore.v2LockedMessage,
                       "reset jwt v2 locked + linked v1 ok must report v2LockedMessage")
            try expect(CredStore.resolveResetCredential(record: ["zcodejwttoken": jwtV1, GLMLinkedBigModel.credentialKey: "enc:v2:os:fixture:opaque"], secret: fixtureSecret, systemKey: nil).error == CredStore.v2LockedMessage,
                       "reset jwt v1 ok + linked v2 locked must report v2LockedMessage")

            try expect(CredStore.resolveAccountEmail(envValue: "sk-key", credentialKeyCandidates: 0,
                       oauthAccessToken: "token", userInfoJSON: userEmailJSON) == nil,
                       "env key override still allowed email")
            try expect(CredStore.resolveAccountEmail(envValue: nil, credentialKeyCandidates: 1,
                       oauthAccessToken: "token", userInfoJSON: userEmailJSON) == nil,
                       "single api-key candidate was treated as same account")
            try expect(CredStore.resolveAccountEmail(envValue: nil, credentialKeyCandidates: 3,
                       oauthAccessToken: "token", userInfoJSON: userEmailJSON) == nil,
                       "multiple api-key candidates were treated as same account")
            try expect(CredStore.resolveAccountEmail(envValue: nil, credentialKeyCandidates: 0,
                       oauthAccessToken: nil, userInfoJSON: userEmailJSON) == nil,
                       "missing oauth token allowed email")
            try expect(CredStore.resolveAccountEmail(envValue: nil, credentialKeyCandidates: 0,
                       oauthAccessToken: "  ", userInfoJSON: userEmailJSON) == nil,
                       "blank oauth token allowed email")
            try expect(CredStore.resolveAccountEmail(envValue: nil, credentialKeyCandidates: 0,
                       oauthAccessToken: "token", userInfoJSON: nil) == nil,
                       "missing user_info allowed email")
            try expect(CredStore.resolveAccountEmail(envValue: nil, credentialKeyCandidates: 0,
                       oauthAccessToken: "token", userInfoJSON: userNameLikeJSON) == nil,
                       "username fallback email accepted without schema evidence")
            try expect(CredStore.resolveAccountEmail(envValue: nil, credentialKeyCandidates: 0,
                       oauthAccessToken: "token", userInfoJSON: topLevelEmailJSON) == nil,
                       "top-level email accepted without schema evidence")
            try expect(CredStore.resolveAccountEmail(envValue: nil, credentialKeyCandidates: 0,
                       oauthAccessToken: "token", userInfoJSON: userEmailJSON) == "user@example.com",
                       "pure oauth fallback with rawProfile.email wrongly hidden")
            try expect(CredStore.resolveAccountEmail(envValue: "", credentialKeyCandidates: 0,
                       oauthAccessToken: "token", userInfoJSON: userEmailJSON) == "user@example.com",
                       "blank env value wrongly treated as override")

            // 头部邮箱格式校验（读取路径不可得即整行隐藏，不在离线测试触碰真实凭据）
            try expect(CredStore.isValidEmail("user@example.com"), "valid email rejected")
            try expect(!CredStore.isValidEmail("not-an-email"), "invalid email accepted")
            try expect(!CredStore.isValidEmail("a@b"), "tld-less email accepted")
            try expect(!CredStore.isValidEmail("has space@example.com"), "spaced email accepted")
            try expect(!CredStore.isValidEmail(String(repeating: "a", count: 250) + "@example.com"),
                       "over-length email accepted")

            // 开机自启决策矩阵（纯函数；偏好写入/删除在所有分支无条件执行，
            // 动作只由「是否已加载 + 身份是否匹配」分流）：临时构造，不碰真实 plist
            for plistExists in [false, true] {
                let stateUnloaded = GLMLaunchAgent.MachineState(plistExists: plistExists, jobLoaded: false, jobMatches: false)
                try expect(GLMLaunchAgent.decide(wantEnabled: true, state: stateUnloaded) == .writeAndBootstrap,
                           "ON + 未加载必须走 bootstrap 方向受控重启")
                try expect(GLMLaunchAgent.decide(wantEnabled: false, state: stateUnloaded) == .removeOnly,
                           "OFF + 未加载只删偏好不重启")
                for jobMatches in [false, true] {
                    let stateLoaded = GLMLaunchAgent.MachineState(plistExists: plistExists, jobLoaded: true, jobMatches: jobMatches)
                    try expect(GLMLaunchAgent.decide(wantEnabled: true, state: stateLoaded) == (jobMatches ? .writeSynced : .writeForeignConflict),
                               "ON + 已加载必须按身份分流")
                    try expect(GLMLaunchAgent.decide(wantEnabled: false, state: stateLoaded) == (jobMatches ? .removeAndRelaunch : .removeForeignConflict),
                               "OFF + 已加载必须按身份分流")
                }
            }
            try expect(GLMLaunchAgent.Action.writeAndBootstrap.needsRestart && GLMLaunchAgent.Action.removeAndRelaunch.needsRestart,
                       "两个受控重启方向需要确认弹窗")
            try expect(!GLMLaunchAgent.Action.writeSynced.needsRestart && !GLMLaunchAgent.Action.removeOnly.needsRestart
                       && !GLMLaunchAgent.Action.writeForeignConflict.needsRestart && !GLMLaunchAgent.Action.removeForeignConflict.needsRestart,
                       "非重启方向不得弹确认框")
            try expect(GLMLaunchAgent.Action.writeForeignConflict.conflictsForeignJob
                       && GLMLaunchAgent.Action.removeForeignConflict.conflictsForeignJob
                       && !GLMLaunchAgent.Action.writeSynced.conflictsForeignJob,
                       "身份不匹配分支绝不碰 launchd")
            // 启动默认开启判定（2026-11-22）：显式关闭过的用户永不被静默重新开启
            try expect(GLMLaunchAgent.shouldAutoEnableOnLaunch(preview: false, explicitChoiceRecorded: false, plistExists: false),
                       "全新安装默认开启开机自启")
            try expect(!GLMLaunchAgent.shouldAutoEnableOnLaunch(preview: false, explicitChoiceRecorded: true, plistExists: false),
                       "显式关闭过不再自动开启")
            try expect(!GLMLaunchAgent.shouldAutoEnableOnLaunch(preview: false, explicitChoiceRecorded: false, plistExists: true),
                       "已有 plist 不重复写")
            try expect(!GLMLaunchAgent.shouldAutoEnableOnLaunch(preview: true, explicitChoiceRecorded: false, plistExists: false),
                       "preview 永不写生产偏好")
            // launchctl print 的 program 解析与身份比对判据（与 scripts/update.sh 同口径）
            let printedFixture = """
            com.local.glm-usage = {
            \tprogram = /Applications/GlmUsage.app/Contents/MacOS/GlmUsage
            \tstate = not running
            }
            """
            try expect(GLMLaunchAgent.parsePrintedProgram(printedFixture) == "/Applications/GlmUsage.app/Contents/MacOS/GlmUsage",
                       "launchctl print program 解析失真")
            try expect(GLMLaunchAgent.parsePrintedProgram("com.local.glm-usage = {\n\tstate = running\n}") == nil,
                       "缺 program 行必须归为未加载而非误匹配")
            // helper 脚本方向隔离：ON 只 bootstrap（失败 open 兜底），OFF 先 bootout 再 open
            let onScript = GLMLaunchAgent.helperScript(.bootstrap)
            try expect(onScript.contains("launchctl bootstrap") && onScript.contains("open -n \"$app\"")
                       && !onScript.contains("bootout") && onScript.contains("kill -0 \"$pid\""),
                       "ON 方向 helper 缺 bootstrap 或兜底拉回")
            let offScript = GLMLaunchAgent.helperScript(.bootoutThenOpen)
            try expect(offScript.contains("launchctl bootout") && offScript.contains("open -n \"$app\"")
                       && !offScript.contains("bootstrap") && offScript.contains("gui/$(id -u)/$label"),
                       "OFF 方向 helper 缺 bootout 或拉回")
            // plist 定义与历史版本/update.sh 恢复分支同款：RunAtLoad + KeepAlive 仅非正常退出复活；
            // 使用 PropertyListSerialization 结构化生成，路径含 XML 特殊字符亦必须合法可解析。
            let standardExec = "/tmp/fixture/GlmUsage.app/Contents/MacOS/GlmUsage"
            let temporaryPlist = root.appendingPathComponent("login-test/agent.plist")
            try GLMLaunchAgent.savePreference(enabled: true, executablePath: standardExec, at: temporaryPlist)
            let fixturePlist = try String(contentsOf: temporaryPlist, encoding: .utf8)
            var writeFailed = false
            do {
                try GLMLaunchAgent.savePreference(enabled: true, executablePath: standardExec,
                                                   at: temporaryPlist.appendingPathComponent("child"))
            } catch { writeFailed = true }
            try expect(writeFailed, "login preference failure was swallowed")
            try GLMLaunchAgent.savePreference(enabled: false, executablePath: nil, at: temporaryPlist)
            try GLMLaunchAgent.savePreference(enabled: false, executablePath: nil, at: temporaryPlist)
            try expect(!FileManager.default.fileExists(atPath: temporaryPlist.path), "login preference removal failed")
            let parsedFixture = try PropertyListSerialization.propertyList(
                from: Data(fixturePlist.utf8), options: [], format: nil) as? [String: Any]
            let fixtureKeepAlive = parsedFixture?["KeepAlive"] as? [String: Any]
            try expect(parsedFixture?["Label"] as? String == GLMLaunchAgent.label
                       && (parsedFixture?["ProgramArguments"] as? [String]) == [standardExec]
                       && (parsedFixture?["RunAtLoad"] as? Bool) == true
                       && (fixtureKeepAlive?["SuccessfulExit"] as? Bool) == false
                       && fixturePlist.contains("<true/>") && fixturePlist.contains("<false/>"),
                       "LaunchAgent plist 定义漂移")
            let specialExec = "/tmp/Apps & <Test>/\"Glm\"'s/GlmUsage.app/Contents/MacOS/GlmUsage"
            let specialPlist = GLMLaunchAgent.plistContent(executablePath: specialExec)
            let parsedSpecial = try PropertyListSerialization.propertyList(
                from: Data(specialPlist.utf8), options: [], format: nil) as? [String: Any]
            try expect((parsedSpecial?["ProgramArguments"] as? [String]) == [specialExec]
                       && specialPlist.contains("&amp;") && specialPlist.contains("&lt;") && specialPlist.contains("&gt;"),
                       "LaunchAgent plist 未正确转义路径中的 XML 特殊字符")
            let specialPlistURL = root.appendingPathComponent("special-agent.plist")
            try specialPlist.write(to: specialPlistURL, atomically: true, encoding: .utf8)
            let lintProc = Process()
            lintProc.executableURL = URL(fileURLWithPath: "/usr/bin/plutil")
            lintProc.arguments = ["-lint", specialPlistURL.path]
            lintProc.standardOutput = FileHandle.nullDevice
            lintProc.standardError = FileHandle.nullDevice
            try lintProc.run()
            lintProc.waitUntilExit()
            try expect(lintProc.terminationStatus == 0, "含特殊字符路径的 LaunchAgent plist 未通过 plutil -lint")
            // helper 参数构造：传入 /Applications/GlmUsage.app 时 $6（pgrep -x 进程名）必须为 GlmUsage 而非 GlmUsage.app
            try expect(GLMLaunchAgent.processName(forAppPath: "/Applications/GlmUsage.app") == "GlmUsage"
                       && GLMLaunchAgent.processName(forAppPath: "/Applications/GlmUsage.app/Contents/MacOS/GlmUsage") == "GlmUsage",
                       "processName(forAppPath:) 未正确剥离 .app 后缀")
            let helperArgsDefault = GLMLaunchAgent.helperArguments(
                direction: .bootstrap, waitingPID: 12345, appPath: "/Applications/GlmUsage.app",
                plistPath: "/tmp/p.plist", resultLogPath: "/tmp/r.log", maxPolls: 50)
            try expect(helperArgsDefault.count == 10
                       && helperArgsDefault[3] == "12345"
                       && helperArgsDefault[5] == "/Applications/GlmUsage.app"
                       && helperArgsDefault[7] == GLMLaunchAgent.label
                       && helperArgsDefault[8] == "GlmUsage"
                       && helperArgsDefault[9] == "50",
                       "helperArguments 传入 .app 路径时 $6 必须为真实进程名 GlmUsage")
            let helperArgsExplicit = GLMLaunchAgent.helperArguments(
                direction: .bootoutThenOpen, waitingPID: 54321, appPath: "/Applications/GlmUsage.app",
                processName: "GlmUsage", plistPath: "/tmp/p.plist", resultLogPath: "/tmp/r.log", maxPolls: 25)
            try expect(helperArgsExplicit[8] == "GlmUsage" && helperArgsExplicit[9] == "25",
                       "helperArguments 显式进程名与轮询上限未透传")
            let keychainFailures = GLMKeychainOfflineTests.failures()
            try expect(keychainFailures.isEmpty, "Keychain offline tests: \(keychainFailures.joined(separator: ", "))")
            // 仅用假数据验证并发读写，不触碰系统钥匙串。
            do {
                defer { CredStore.resetSavedKeyCacheForTesting() }
                CredStore.useSavedKey("fixture-concurrent-key-0")
                try expect(CredStore.forgetSavedKey(delete: { .failed }) == .failed, "failed disconnect reported success")
                if ProcessInfo.processInfo.environment[CredStore.envKey] == nil {
                    try expect(CredStore.isSavedKeyActive, "failed disconnect discarded cached connection")
                }
                try expect(CredStore.forgetSavedKey(delete: { .confirmed }) == .confirmed && !CredStore.isSavedKeyActive,
                           "successful disconnect left cached connection")
                CredStore.useSavedKey("fixture-concurrent-key-0")
                var concurrentNeedsUnlockSeen = false
                let unlockFlagLock = NSLock()
                DispatchQueue.concurrentPerform(iterations: 32) { idx in
                    if idx % 2 == 0 {
                        CredStore.useSavedKey("fixture-concurrent-key-\(idx)")
                    } else {
                        _ = CredStore.isSavedKeyActive
                        if CredStore.savedKeyNeedsUnlock {
                            unlockFlagLock.lock(); concurrentNeedsUnlockSeen = true; unlockFlagLock.unlock()
                        }
                    }
                }
                try expect(!concurrentNeedsUnlockSeen, "CredStore.savedKey concurrent access corrupted state")
            }
            // UpdateProgressController 阶段识别：覆盖无 v 前缀 tag 下载行与 2/5..5/5 全阶段
            try expect(UpdateProgressController.phase(fromLog: "") == nil
                       && UpdateProgressController.phase(fromLog: "!! /tmp/4/5 文件访问失败\n") == nil
                       && UpdateProgressController.phase(fromLog: "==> 下载 1.2.3\n!! 4/5\n") == .downloading
                       && UpdateProgressController.phase(fromLog: "==> 1/5 查找并下载最新可安装 Release\n") == nil
                       && UpdateProgressController.phase(fromLog: "==> 1/5 查找\n==> 下载 1.2.3（https://example.invalid/GlmUsage.zip）\n") == .downloading
                       && UpdateProgressController.phase(fromLog: "==> 下载 v2.0.0（https://example.invalid/GlmUsage.zip）\n") == .downloading
                       && UpdateProgressController.phase(fromLog: "==> 下载 1.2.3\n==> 2/5 校验发布包\n") == .verifying
                       && UpdateProgressController.phase(fromLog: "==> 2/5\n==> 3/5 在安装位置旁暂存新版本\n") == .staging
                       && UpdateProgressController.phase(fromLog: "==> 3/5\n==> 4/5 停止并切换版本\n") == .installing
                       && UpdateProgressController.phase(fromLog: "==> 5/5 启动并检查新版本\n") == .installing,
                       "UpdateProgressController phase detection broke for unprefixed tags or stages")
            // helper 失败回执：已知标签映射提示、未知内容静默清除、消费即删除
            let receiptPath = root.appendingPathComponent("launch-helper-receipt").path
            try "bootstrap-failed\t2026-11-21 10:00:00\n".write(toFile: receiptPath, atomically: true, encoding: .utf8)
            try expect(GLMLaunchAgent.consumeResultLog(path: receiptPath)?
                .contains("launchd 接管失败") == true, "bootstrap 失败回执未映射提示")
            try expect(!FileManager.default.fileExists(atPath: receiptPath), "回执消费后未删除（会重复提示）")
            try "unknown-garbage".write(toFile: receiptPath, atomically: true, encoding: .utf8)
            try expect(GLMLaunchAgent.consumeResultLog(path: receiptPath) == nil, "未知回执内容不得冒充提示")
            try expect(GLMLaunchAgent.consumeResultLog(path: receiptPath) == nil, "缺失回执必须静默")
            // helper 端到端离线驱动：PATH 前置 mock 的 launchctl/open，绝不触真实 LaunchAgent；
            // 三个场景覆盖 ON 成功（等待目标进程消失后再动作）、OFF 先 bootout 再 open、
            // ON 失败写回执并 open 兜底
            let mockBin = root.appendingPathComponent("helper-mockbin", isDirectory: true)
            try FileManager.default.createDirectory(at: mockBin, withIntermediateDirectories: true)
            let lcLogPath = root.appendingPathComponent("helper-launchctl.log")
            let receiptForHelper = root.appendingPathComponent("helper-receipt")
            let fakePlist = root.appendingPathComponent("fake-agent.plist")
            try GLMLaunchAgent.plistContent(executablePath: "/tmp/fixture/GlmUsage")
                .write(toFile: fakePlist.path, atomically: true, encoding: .utf8)
            func writeMock(_ name: String, fails: Bool) throws {
                let body = "#!/bin/sh\necho \"\(name) $*\" >> \"\(lcLogPath.path)\"\nexit \(fails ? 1 : 0)\n"
                let target = mockBin.appendingPathComponent(name)
                try body.write(to: target, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
            }
            func runHelper(_ direction: GLMLaunchAgent.Direction, pid: Int32, bootstrapFails: Bool,
                           instanceFound: Bool = false, maxpolls: Int = 50) throws -> TimeInterval {
                try writeMock("launchctl", fails: bootstrapFails)
                try writeMock("open", fails: false)
                // pgrep mock：instanceFound=true 模拟「动作前仍有 GlmUsage 实例在跑」
                let pgrep = mockBin.appendingPathComponent("pgrep")
                try "#!/bin/sh\nexit \(instanceFound ? 0 : 1)\n".write(to: pgrep, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pgrep.path)
                try "".write(to: lcLogPath, atomically: true, encoding: .utf8)
                let helper = Process()
                helper.executableURL = URL(fileURLWithPath: "/bin/sh")
                helper.arguments = ["-c", GLMLaunchAgent.helperScript(direction), "self-test-helper",
                                    "\(pid)", fakePlist.path, "/tmp/fixture/GlmUsage.app",
                                    receiptForHelper.path, GLMLaunchAgent.label, "GlmUsage", "\(maxpolls)"]
                helper.environment = ["PATH": mockBin.path + ":/usr/bin:/bin:/usr/sbin:/sbin"]
                helper.standardOutput = FileHandle.nullDevice
                helper.standardError = FileHandle.nullDevice
                let startedAt = Date()
                try helper.run()
                helper.waitUntilExit()
                return Date().timeIntervalSince(startedAt)
            }
            func lcLogLines() -> [String] {
                (try? String(contentsOfFile: lcLogPath.path, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
            }
            func receiptText() -> String? {
                let raw = try? String(contentsOfFile: receiptForHelper.path, encoding: .utf8)
                try? FileManager.default.removeItem(atPath: receiptForHelper.path)
                return raw
            }
            let sleeper = Process()
            sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
            sleeper.arguments = ["0.7"]
            try sleeper.run()
            let onElapsed = try runHelper(.bootstrap, pid: sleeper.processIdentifier, bootstrapFails: false)
            sleeper.waitUntilExit()
            try expect(onElapsed >= 0.9 && onElapsed < 15, "helper 必须等目标进程消失再动作（实测 \(onElapsed)s）")
            try expect(receiptText() == nil, "ON 成功不得写失败回执")
            try expect(lcLogLines().contains { $0.contains("bootstrap gui/\(getuid())") && $0.contains(fakePlist.path) },
                       "ON 方向未以真实 plist 路径 bootstrap")
            let _ = try runHelper(.bootoutThenOpen, pid: 999_999, bootstrapFails: false)
            try expect(!FileManager.default.fileExists(atPath: receiptForHelper.path), "OFF 成功不得写失败回执")
            try expect(lcLogLines().contains { $0.contains("bootout gui/\(getuid())/\(GLMLaunchAgent.label)") }
                       && lcLogLines().contains { $0.contains("open -n /tmp/fixture/GlmUsage.app") },
                       "OFF 方向缺 bootout 接管解除或 open 拉回")
            let failElapsed = try runHelper(.bootstrap, pid: 999_999, bootstrapFails: true)
            try expect(failElapsed < 10, "bootstrap 失败路径不得卡死")
            try expect(FileManager.default.fileExists(atPath: receiptForHelper.path), "bootstrap 失败必须写回执")
            try expect(lcLogLines().contains { $0.contains("open -n /tmp/fixture/GlmUsage.app") },
                       "bootstrap 失败必须 open 兜底拉回")
            try expect(GLMLaunchAgent.consumeResultLog(path: receiptForHelper.path)?
                .contains("launchd 接管失败") == true, "兜底回执未映射提示")
            try expect(!FileManager.default.fileExists(atPath: receiptForHelper.path), "回执消费后必须删除")
            // 对抗审查 P1 修复红绿：实例守卫与等待超时——宁可放弃接管，不冒双实例叠死风险
            let _ = try runHelper(.bootstrap, pid: 999_999, bootstrapFails: false, instanceFound: true)
            try expect(!lcLogLines().contains { $0.contains("bootstrap") }
                       && !lcLogLines().contains { $0.contains("open -n") },
                       "实例守卫必须放弃 bootstrap 与兜底 open")
            try expect(GLMLaunchAgent.consumeResultLog(path: receiptForHelper.path)?
                .contains("跳过接管动作") == true, "实例守卫必须写回执提示")
            let _ = try runHelper(.bootoutThenOpen, pid: 999_999, bootstrapFails: false, instanceFound: true)
            try expect(!lcLogLines().contains { $0.contains("bootout") }
                       && !lcLogLines().contains { $0.contains("open -n") },
                       "OFF 方向实例守卫必须放弃 bootout 与 open")
            try expect(GLMLaunchAgent.consumeResultLog(path: receiptForHelper.path)?
                .contains("跳过接管动作") == true, "OFF 实例守卫必须写回执")
            let stubborn = Process()
            stubborn.executableURL = URL(fileURLWithPath: "/bin/sleep")
            stubborn.arguments = ["5"]
            try stubborn.run()
            let timeoutElapsed = try runHelper(.bootstrap, pid: stubborn.processIdentifier,
                                               bootstrapFails: false, maxpolls: 3)
            stubborn.terminate(); stubborn.waitUntilExit()
            try expect(timeoutElapsed >= 0.4 && timeoutElapsed < 10, "超时分支应快速放弃（实测 \(timeoutElapsed)s）")
            try expect(!lcLogLines().contains { $0.contains("bootstrap") }, "等待超时不得执行 launchctl 动作")
            try expect(GLMLaunchAgent.consumeResultLog(path: receiptForHelper.path)?
                .contains("退出超时") == true, "等待超时必须写回执提示")
            let _ = try runHelper(.bootstrap, pid: 999_999, bootstrapFails: true, instanceFound: true)
            try expect(!lcLogLines().contains { $0.contains("open -n") }, "实例已出现时不得 open 兜底")
            try expect(GLMLaunchAgent.consumeResultLog(path: receiptForHelper.path)?
                .contains("跳过接管动作") == true, "实例出现时的回执应为准确实例提示")

            // 悬停面板纯逻辑：几何判定（含边缘 inclusive 与桥区）、转换 token、点击决策、偏好默认值
            let hoverIcon = NSRect(x: 100, y: 760, width: 40, height: 24)
            let hoverPanel = NSRect(x: 100, y: 400, width: 320, height: 340)
            let hoverGeo = PanelHoverGeometry(statusItemFrame: hoverIcon, panelFrames: [hoverPanel])
            try expect(!hoverIcon.contains(NSPoint(x: hoverIcon.maxX, y: hoverIcon.maxY)),
                       "对照：NSRect.contains 为半开（右/上边缘不在内）")
            try expect(PanelHoverGeometry.containsInclusive(hoverIcon, NSPoint(x: hoverIcon.maxX, y: hoverIcon.maxY)),
                       "inclusive 判定必须含右/上边缘像素（菜单栏图标常在边缘悬停/点击）")
            try expect(hoverGeo.containsStatusItem(NSPoint(x: hoverIcon.minX, y: hoverIcon.minY)),
                       "图标判定含左/下边缘")
            try expect(!hoverGeo.containsStatusItem(NSPoint(x: hoverIcon.maxX + 1, y: hoverIcon.midY)),
                       "图标判定不外扩")
            try expect(hoverGeo.containsPanel(NSPoint(x: hoverPanel.maxX, y: hoverPanel.maxY)),
                       "面板判定含右/上边缘")
            try expect(hoverGeo.isWithinHoverArea(NSPoint(x: hoverIcon.midX, y: hoverPanel.maxY + 4)),
                       "图标-面板桥区计入保持区")
            try expect(!hoverGeo.isWithinHoverArea(NSPoint(x: hoverIcon.midX, y: hoverPanel.maxY + 10)),
                       "桥区外不保持（面板桥 8pt 与图标桥 8pt 之间的死区）")
            try expect(!hoverGeo.isWithinHoverArea(NSPoint(x: 0, y: 0)), "远离区域不保持")
            let hoverGeoNoPanel = PanelHoverGeometry(statusItemFrame: hoverIcon, panelFrames: [])
            try expect(hoverGeoNoPanel.isWithinHoverArea(NSPoint(x: hoverIcon.minX - 5, y: hoverIcon.midY)),
                       "无面板时图标周围桥区仍保持")
            try expect(!hoverGeoNoPanel.isWithinHoverArea(NSPoint(x: hoverIcon.minX - 20, y: hoverIcon.midY)),
                       "无面板时远离图标不保持")
            try expect(PanelHoverGeometry(statusItemFrame: nil, panelFrames: []).isWithinHoverArea(NSPoint(x: 0, y: 0)) == false,
                       "无图标无面板时处处不保持")

            var hoverIntent = PanelHoverIntent()
            let hoverToken1 = hoverIntent.begin(.show)
            try expect(hoverIntent.consume(hoverToken1), "首次触发应生效")
            try expect(!hoverIntent.consume(hoverToken1), "同 token 二次触发须被丢弃")
            let hoverToken2 = hoverIntent.begin(.hide)
            hoverIntent.cancel()
            try expect(!hoverIntent.consume(hoverToken2), "取消后的触发须被丢弃")
            let hoverToken3 = hoverIntent.begin(.show)
            _ = hoverIntent.begin(.hide)
            try expect(!hoverIntent.consume(hoverToken3), "被新转换顶替的旧 token 须失效")

            try expect(panelHoverClickOutcome(isShown: false, presentedByHover: false) == .present, "未打开点击=打开")
            try expect(panelHoverClickOutcome(isShown: true, presentedByHover: false) == .close, "普通常开点击=关闭")
            try expect(panelHoverClickOutcome(isShown: true, presentedByHover: true) == .pin, "hover 打开首次点击=固定常开")

            // 连接设置 / 解锁凭据交互反馈后的面板重展/常开判定矩阵：
            // - preview 下绝不弹真实 popover；
            // - 同步模态返回（.modalReturn）：关闭态一律重展，hover 态转 pin，常开态不变；
            // - 异步网络回调（.asyncCallback）：面板已关且用户已切走（appIsActive == false）不抢焦点打断，
            //   应用活跃时重展，面板已开且 hover 态转 pin。
            try expect(panelFeedbackPresentationAction(isPreview: true, isShown: false, presentedByHover: false, trigger: .modalReturn, appIsActive: true) == .none, "preview 关闭态不重展")
            try expect(panelFeedbackPresentationAction(isPreview: true, isShown: true, presentedByHover: true, trigger: .asyncCallback, appIsActive: true) == .none, "preview hover 态不动")
            try expect(panelFeedbackPresentationAction(isPreview: false, isShown: false, presentedByHover: false, trigger: .modalReturn, appIsActive: false) == .reopen, "模态弹窗返回后关闭态必须重展")
            try expect(panelFeedbackPresentationAction(isPreview: false, isShown: false, presentedByHover: true, trigger: .modalReturn, appIsActive: true) == .reopen, "关闭态无论旧标记如何都重展")
            try expect(panelFeedbackPresentationAction(isPreview: false, isShown: false, presentedByHover: false, trigger: .asyncCallback, appIsActive: false) == .none, "异步回调时用户已切走不得弹窗打断")
            try expect(panelFeedbackPresentationAction(isPreview: false, isShown: false, presentedByHover: false, trigger: .asyncCallback, appIsActive: true) == .reopen, "异步回调时应用仍活跃且面板关闭应重展")
            try expect(panelFeedbackPresentationAction(isPreview: false, isShown: true, presentedByHover: true, trigger: .asyncCallback, appIsActive: false) == .pin, "hover 态展示异步反馈须转常开防收起")
            try expect(panelFeedbackPresentationAction(isPreview: false, isShown: true, presentedByHover: true, trigger: .modalReturn, appIsActive: true) == .pin, "hover 态展示同步反馈须转常开防收起")
            try expect(panelFeedbackPresentationAction(isPreview: false, isShown: true, presentedByHover: false, trigger: .asyncCallback, appIsActive: true) == .none, "已常开面板保持现状")
            // 同步断言 PanelHoverController 状态机（直接观察 pendingTransitionForTesting，杜绝异步假阳性）
            do {
                var feedbackShown = false
                var feedbackByHover = false
                let feedbackHover = PanelHoverController(iconView: nil)
                feedbackHover.isPanelShown = { feedbackShown }
                feedbackHover.presentedByHover = { feedbackByHover }
                feedbackHover.setEnabled(true)
                feedbackShown = true; feedbackByHover = true
                feedbackHover.panelExited()
                try expect(feedbackHover.pendingTransitionForTesting == .hide, "hover 态离开面板必须排起延迟收起")
                feedbackByHover = false
                feedbackHover.cancelPending()
                try expect(feedbackHover.pendingTransitionForTesting == nil, "反馈转常开并取消后待执行收起必须清空")
                feedbackHover.iconExited()
                feedbackHover.panelExited()
                try expect(feedbackHover.pendingTransitionForTesting == nil, "常开态离开图标或面板不得再次排起收起")
            }

            let hoverSuite = "GLMHoverTest.\(UUID().uuidString)"
            let hoverDefaults = UserDefaults(suiteName: hoverSuite)!
            defer { hoverDefaults.removePersistentDomain(forName: hoverSuite) }
            try expect(GLMPanelHoverPreference.load(from: hoverDefaults), "悬停偏好缺省必须为开")
            hoverDefaults.set(false, forKey: GLMPanelHoverPreference.defaultsKey)
            try expect(!GLMPanelHoverPreference.load(from: hoverDefaults), "悬停偏好写入后须如实读取")

            // 标准主菜单：确保 .accessory 应用注册 Edit 快捷键且不注册 ⌘Q（避免绕过 GLMPanelRootView）
            let mainMenu = AppDelegate.makeMainMenu()
            try expect(mainMenu.items.count == 2, "mainMenu 应包含 App 占位与 Edit 两个顶层项")
            guard let editSubmenu = mainMenu.items[1].submenu else {
                try expect(false, "mainMenu 缺少 Edit 子菜单")
                return 1
            }
            let expectedEditItems: [(Selector, String, NSEvent.ModifierFlags)] = [
                (Selector(("undo:")), "z", .command),
                (Selector(("redo:")), "z", [.command, .shift]),
                (#selector(NSText.cut(_:)), "x", .command),
                (#selector(NSText.copy(_:)), "c", .command),
                (#selector(NSText.paste(_:)), "v", .command),
                (#selector(NSText.selectAll(_:)), "a", .command),
            ]
            for (action, key, mask) in expectedEditItems {
                let matched = editSubmenu.items.first { $0.action == action }
                try expect(matched?.keyEquivalent == key && matched?.keyEquivalentModifierMask == mask,
                           "mainMenu Edit 项缺失或快捷键不符：\(action)")
            }
            let allMenuItems = mainMenu.items.flatMap { [$0] + ($0.submenu?.items ?? []) }
            try expect(!allMenuItems.contains { $0.keyEquivalent.lowercased() == "q" },
                       "mainMenu 不得注册 ⌘Q，保留 GLMPanelRootView 面板内精确退出逻辑")

            print("GlmUsage --self-test: PASS (strict quota/remote parsing, Start Plan SQLite/window/model/daily merge, partial windows, independent freshness, card expiry/retention, refresh gate/schedule, serialized callback merge, menubar alignment, update check release version compare/assets, daily timeline/frame/comparison fixtures, reset-card idempotency outcome/persistence, panel card layout normalization/migration, panel snapshot equality/quantization/structural classification, status writer atomic/dedup/heartbeat/coalesce, local stats single-connection batch equivalence, launch agent toggle decision matrix/helper script/receipt, panel hover geometry/intent/click-outcome/preference, edit main menu shortcuts)")
            return 0
        } catch {
            fputs("GlmUsage --self-test: FAIL: \(error)\n", stderr)
            return 1
        }
    }
}

extension GLMOfflineRegression {
    private static func testFlowDesign() throws {
        let name = "GLMDesignTests.\(UUID().uuidString)"
        guard let prefs = UserDefaults(suiteName: name) else { throw Failure(description: "flow test preferences") }
        defer { prefs.removePersistentDomain(forName: name) }
        try expect(GLMPanelDesign.load(from: prefs) == .flow && GLMPanelDesign.preview(["--preview"]) == .flow,
                   "new installations and previews open flow")
        var previous = GLMPanelLayout.default
        previous.setVisible(false, for: .mcp)
        previous.setVisible(false, for: .quota)
        previous.setVisible(false, for: .daily)
        previous.move(.usage, to: 0)
        previous.toggleSection(.daily)
        previous.save(to: prefs)
        try expect(GLMPanelDesign.load(from: prefs) == .flow && previous.flowSeed == previous,
                   "upgrades keep custom order, visibility and explicit folding")
        var upgraded = GLMPanelSnapshot()
        upgraded.design = GLMPanelDesign.load(from: prefs)
        upgraded.layout = .decode(prefs.data(forKey: GLMPanelDesign.flowLayoutKey),
                                  fallback: GLMPanelLayout.load(from: prefs).flowSeed)
        upgraded.structure.dailyExpanded = upgraded.layout.expandedSections.contains(.daily)
        try expect(upgraded.displayedCards == [.quota, .peak, .daily, .resetCards] && upgraded.showsExpandedDaily
                   && upgraded.offersFlowDetails, "upgrade must show the overview even with hidden and folded cards")
        upgraded.flowDetails = true
        try expect(upgraded.displayedCards == previous.visibleOrder && !upgraded.showsExpandedDaily
                   && upgraded.layout == previous, "upgraded details keep the old layout")
        for design in GLMPanelDesign.allCases {
            prefs.set(design.rawValue, forKey: GLMPanelDesign.defaultsKey)
            try expect(GLMPanelDesign.load(from: prefs) == design, "explicit design should persist")
        }
        prefs.set("unknown", forKey: GLMPanelDesign.defaultsKey)
        try expect(GLMPanelDesign.load(from: prefs) == .flow, "unsupported design falls back to flow")
        var flow = GLMPanelLayout.flowDefault
        flow.toggleDetail(.speed)
        flow.save(to: prefs, key: GLMPanelDesign.flowLayoutKey)
        try expect(GLMPanelLayout.load(from: prefs) == previous &&
                   GLMPanelLayout.decode(prefs.data(forKey: GLMPanelDesign.flowLayoutKey)) == flow,
                   "flow must not overwrite classic layout")
        var state = GLMPanelSnapshot()
        state.design = .flow
        state.layout = .flowDefault
        let compact: [GLMPanelCardID] = [.quota, .peak, .daily, .resetCards]
        try expect(state.displayedCards == compact && !flow.expandedSections.contains(.history),
                   "summary and collapsed history")
        var detail = state
        detail.flowDetails = true
        try expect(state.containsStructuralChange(to: detail) && detail.displayedCards == detail.layout.visibleOrder
                   && state.layout == detail.layout, "details are transient and restore full order")
        var reordered = detail
        reordered.layout.move(.peak, to: 5)
        reordered.layout.setVisible(false, for: .mcp)
        let inline = GLMFlowSurface(.peak, snapshot: reordered)
        try expect(inline.kind == .section && inline.rule && reordered.drawsSectionRule(before: .speed),
                   "a reordered peak row needs the body surface and both dividers")
        reordered.flowDetails = false
        try expect(GLMFlowSurface(.peak, snapshot: reordered).kind == .attachedPeak
                   && !reordered.drawsSectionRule(before: .daily), "overview uses displayed order")
        reordered.flowDetails = true
        reordered.layout.setVisible(false, for: .quota)
        reordered.layout.move(.peak, to: 0)
        let first = GLMFlowSurface(.peak, snapshot: reordered)
        try expect(first.kind == .section && !first.rule && reordered.drawsSectionRule(before: .daily),
                   "no leading rule or quota colors when quota is hidden")
        try testFlowCardSurfaces()
        try testFlowQuotaGeometry()
        state.structure.dailyExpanded = false
        try expect(state.displayedCards == compact && state.showsExpandedDaily, "overview ignores folding")
        state.layout.setVisible(false, for: .quota)
        try expect(state.offersFlowDetails && state.displayedCards == compact, "quota hidden in details only")
        for id in GLMPanelCardID.allCases { state.layout.setVisible(id == .quota, for: id) }
        try expect(!state.offersFlowDetails && state.displayedCards == [.quota, .daily], "no empty disclosure")
        state.layout.setVisible(false, for: .quota)
        state.flowDetails = true
        try expect(state.offersFlowDetails && state.displayedCards.isEmpty, "can leave empty details")
        state.flowDetails = false
        state.design = .classic
        try expect(!state.offersFlowDetails && state.displayedCards.isEmpty && !state.showsExpandedDaily,
                   "classic respects hidden and folded cards")
        var changed = detail
        changed.usage.today.totalCallsText = "31"
        try expect(changed.cardDiffers(from: detail, id: .daily) && changed.flowTodayCalls == "31 次调用",
                   "today's calls must refresh the chart")
        changed.usage.today.errorLine = "unknown"
        try expect(changed.flowTodayCalls == nil, "do not show stale calls")
        changed = detail
        changed.flowPeakExpanded.toggle()
        try expect(!changed.containsStructuralChange(to: detail) && changed.cardDiffers(from: detail, id: .peak)
                   && !changed.cardDiffers(from: detail, id: .quota), "peak only redraws its own section")
        changed.design = .classic
        try expect(changed.containsStructuralChange(to: detail), "switching designs must install new chrome")
        var window = state.quota.fiveHour
        try expect(window.flowPower == 0, "unknown reading is neutral")
        window.bandPercent = 0; window.barFill = 0
        try expect(window.flowPower > 0, "exhaustion is distinct from unknown")
        window.bandPercent = 100; window.barFill = 200
        try expect(window.flowPower == 1, "full power")
        window.muted = true
        try expect(window.flowPower == 0, "unverified reading is neutral")
        let mode = GLMPreviewMode(arguments: ["--preview-flow-test"])
        try expect(mode.enabled && mode.autoOpen && mode.testingPopover, "native flow regression must stay offline")
        print("GLM flow defaults, upgrade, layout isolation, snapshot and freshness: PASS")
    }

    private static func testFlowQuotaGeometry() throws {
        typealias Metrics = ExplorerQuotaBarMetrics
        typealias Geometry = GLMQuotaBarGeometry
        try expect(Metrics.primaryHeight == 7 && Metrics.secondaryHeight == 6 && GLMFlowPalette.inset == 21,
                   "flow track heights and insets")
        let track = CGRect(x: 0, y: 7.5, width: 288, height: Metrics.primaryHeight)
        let dots = Geometry.dotFrames(in: track, divisions: 5, flow: true)
        try expect(dots.count == 4 && dots.allSatisfy { $0.width == 3.2 && $0.height == 3.2 },
                   "flow dot diameter")
        let near = CGRect(x: dots[0].maxX + 0.9, y: 3, width: 4, height: 16)
        try expect(Geometry.dot(dots[0], collidesWith: near)
                   && !Geometry.dot(dots[0], collidesWith: near.offsetBy(dx: 0.2, dy: 0)),
                   "flow dots give the marker one point of clearance")
        let border = Metrics.markerBorder
        for (pace, x) in [(0, 0), (500, 142), (1000, 284)] {
            let marker = Geometry.markerFrame(width: 288, barY: 0, height: Metrics.canvasHeight,
                                              pacePermille: pace, flow: true)
            try expect(marker == CGRect(x: CGFloat(x), y: 3, width: 4, height: 16)
                       && marker?.insetBy(dx: border, dy: border).size == CGSize(width: 2, height: 14),
                       "flow marker centered, clamped and outlined at \(pace)")
        }
        let gap = Geometry.comparisonGapFrame(width: 288, remaining: 0, pacePermille: 1000,
                                               showsDetail: true, flow: true)
        try expect(gap == CGRect(x: 0, y: 0, width: 288, height: 2), "flow comparison gap")
        let classic = Geometry.markerFrame(width: 278, barY: 0, height: 14, pacePermille: 500)
        try expect(classic == CGRect(x: 137, y: 0, width: 4, height: 14), "classic marker stays full height")
    }

    /// 逐一覆盖九张卡的显隐组合。移动额度、隐藏前卡或收起明细后都要按实际顺序重新取色。
    private static func testFlowCardSurfaces() throws {
        let ids = GLMPanelCardID.allCases
        var moved = GLMPanelLayout.flowDefault
        moved.move(.usage, to: 0)
        var split = moved
        split.move(.peak, to: 5)
        for order in [GLMPanelLayout.flowDefault, moved, split] {
            for mask in 0..<(1 << ids.count) {
                var s = GLMPanelSnapshot()
                s.design = .flow
                s.layout = order
                for (bit, id) in ids.enumerated() { s.layout.setVisible(mask & (1 << bit) != 0, for: id) }
                for details in [false, true] {
                    s.flowDetails = details
                    let cards = s.displayedCards
                    var overview: [GLMPanelCardID] = [.quota]
                    if s.layout.isVisible(.peak) { overview.append(.peak) }
                    overview.append(.daily)
                    if s.layout.isVisible(.resetCards) { overview.append(.resetCards) }
                    try expect(cards == (details ? s.layout.visibleOrder : overview), "incorrect flow cards")
                    let top = cards.first == .quota
                    let joined = top && cards.dropFirst().first == .peak
                    for (index, id) in cards.enumerated() {
                        let surface = GLMFlowSurface(id, snapshot: s)
                        let kind: GLMFlowSurface.Kind = top && index == 0 ? .quota
                            : joined && index == 1 ? .attachedPeak : .section
                        let firstBody = top && index == (joined ? 2 : 1)
                        try expect(surface.kind == kind && surface.rule == (index > 0 && !firstBody),
                                   "flow surface or divider: \(id) in \(cards)")
                    }
                }
            }
        }
        var notice = GLMPanelSnapshot()
        notice.design = .flow
        let ordinary = notice
        notice.updateAvailable = true
        try expect(!notice.hasFlowQuotaHeader && !notice.peakFollowsQuota && notice.updateButtonVisible
            && notice.containsStructuralChange(to: ordinary) && ordinary.containsStructuralChange(to: notice),
            "showing or removing the update banner must reflow quota and peak")
        notice.showingCardSettings = true
        try expect(!notice.updateButtonVisible, "version banner must not interrupt card settings")
        notice.showingCardSettings = false
        notice.updateProgressActive = true
        try expect(!notice.hasFlowQuotaHeader && !notice.peakFollowsQuota && !notice.canCheckVersion && !notice.updateButtonVisible,
                   "progress row separates quota from header")
        print("GLM flow surfaces: PASS (512 visibility masks, 3 orders, overview and details)")
    }
}

extension GLMOfflineRegression {
    private static func testFlowTransitions(at now: Date) throws {
        typealias Window = GLMPanelSnapshot.QuotaCard.Window
        let edge = now.addingTimeInterval(3600)
        var previous = Window()
        previous.cycle = .init(connection: 4, kind: .fiveHour, reset: edge, limit: 100)
        previous.resetPhase = .scheduled
        previous.pacePermille = 200
        previous.barFill = 80
        previous.percentText = "40%"
        var next = previous
        try expect(next.change(from: previous, at: now) == .none, "identical flow window must stay quiet")
        next.barFill = 40
        try expect(next.change(from: previous, at: now) == .amount, "same-cycle level change")
        next.cycle = .init(connection: 5, kind: .fiveHour, reset: edge, limit: 100)
        try expect(next.change(from: previous, at: now) == .replace, "never blend connections")
        next.cycle = .init(connection: 4, kind: .fiveHour, reset: edge, limit: 200)
        try expect(next.change(from: previous, at: now) == .replace, "never blend different plan limits")
        next.cycle = .init(connection: 4, kind: .fiveHour, reset: edge.addingTimeInterval(1), limit: 100)
        try expect(next.change(from: previous, at: now) == .replace, "sub-minute reset correction is not renewal")
        try expect(next.change(from: previous, at: edge) == .replace, "expired edge plus one second is still clock jitter")
        next.cycle = .init(connection: 4, kind: .fiveHour,
                           reset: edge.addingTimeInterval(GLMQuotaCyclePolicy().resetJitter), limit: 100)
        try expect(next.change(from: previous, at: edge) == .replace, "clock tolerance includes the boundary")
        next.cycle = .init(connection: 4, kind: .fiveHour, reset: edge.addingTimeInterval(18_000), limit: 100)
        try expect(next.change(from: previous, at: edge) == .renewed, "past edge and fresh cycle")
        next = previous
        next.muted = true
        try expect(next.flowID == nil && next.flowPower == 0 && next.change(from: previous, at: now) == .invalidated,
                   "stale quota cannot animate or retain inspection")
        next.muted = false
        next.barFill = nil
        try expect(next.flowID == nil && next.flowPower == 0, "unknown cannot become zero")
        next.barFill = 0
        next.bandPercent = 0
        try expect(next.flowID != nil && next.flowPower > 0, "known empty is different from missing")
        let fill = GLMFlowTween(from: 0.8, to: 0.2, start: 1, duration: 0.25)
        let mid = fill.value(at: 1.125)
        let interrupted = GLMFlowTween(from: mid, to: 0.6, start: 1.125, duration: 0.25)
        try expect(fill.value(at: 0.8) == 0.8 && mid > 0.2 && mid < 0.5 && fill.value(at: 1.25) == 0.2
                   && interrupted.value(at: 1.125) == mid && interrupted.value(at: 1.375) == 0.6,
                   "interruptible quota easing must start on screen and finish exactly")
        let current = GLMRefreshQuotaWindow(percentText: "39%", resetAt: edge, limit: 100)
        let new = GLMRefreshQuotaWindow(percentText: "90%", resetAt: edge.addingTimeInterval(1), limit: 100)
        let receipt = GLMRefreshReceipt.comparing(before: .init(connection: 4, fiveHour: current, week: current),
            after: .init(connection: 4, fiveHour: new, week: current), hasFailures: false)
        try expect(receipt?.changedWindows.isEmpty == true && receipt?.text == "额度窗口已更新",
                   "cross-cycle refresh receipt must not compare values")
        var pro = current
        pro.evidence.level = "Pro"
        var max = pro
        max.evidence.level = "Max"
        let prior = GLMRefreshQuotaBaseline(connection: 4, fiveHour: current, week: pro)
        func settled(_ week: GLMRefreshQuotaWindow?, retry: Bool = false) -> GLMRefreshReceipt? {
            var before = prior
            before.retryingFailure = retry
            return GLMRefreshReceipt.comparing(before: before,
                after: .init(connection: 4, fiveHour: current, week: week), hasFailures: false)
        }
        try expect(settled(max)?.text == "额度窗口已更新" && settled(current)?.text == "刷新完成",
                   "only known plan changes can establish a new specification")
        try expect(settled(nil, retry: true) == nil && settled(max, retry: true)?.text == "刷新已恢复"
                   && settled(max, retry: true)?.changedWindows.isEmpty == true,
                   "retry requires two good windows and cannot compare failed readings")
        pro.evidence.awaitingReset = true
        try expect(settled(pro) == nil && settled(pro, retry: true) == nil,
                   "a confirmed reset cannot settle on a pre-reset sample")
        next = previous
        next.cycle?.evidence.historyID = UUID()
        try expect(next.change(from: previous, at: now) == .replace, "changed history must not blend equal deadlines")
        next.cycle?.evidence.awaitingReset = true
        try expect(next.flowID == nil, "pending reset cannot be pinned")
        print("GLM flow transitions: PASS (identity, renewal, missing, zero, interruption, receipts, retry, redemption)")
    }
}
