import Foundation
import SQLite3

extension GLMOfflineRegression {
    static func testUnifiedUsage(root: URL) throws {
        func check(_ value: Bool, _ message: String) throws {
            if !value { throw Failure(description: "unified usage: " + message) }
        }
        let key = GLMQuotaHistoryContext.apiKey("fixture-plan")
        let first = GLMUsageScope.resolve(context: key, owner: "direct|one", confirmation: nil)
        guard let confirmedID = first.pair else { throw Failure(description: "missing fixture pair") }
        try check(!first.includesLocal && GLMStartPlanPreload.forRefresh(now: Date(), scope: first) == nil,
                  "a manual connection requires explicit pairing")
        let allowed = GLMUsageScope.resolve(context: key, owner: "direct|one", confirmation: confirmedID)
        try check(allowed.includesLocal, "confirmed pair excluded")
        for (context, owner) in [(key, nil as String?), (key, "direct|two"), (key, "linked|one"),
                                 (.apiKey("different-plan"), "direct|one"), (.oauth, nil)] {
            try check(!GLMUsageScope.resolve(context: context, owner: owner, confirmation: confirmedID).includesLocal,
                      "different or unknown identity inherited consent")
        }
        try check(GLMUsageScope.resolve(context: .oauth(userInfoId: "fixture"), owner: nil, confirmation: nil).includesLocal,
                  "automatic OAuth should remain available")
        // --once 的服务端连接与重置卡登录态独立；合计未启用时也不能放行旧结果。
        func once(_ key: String?, mode: GLMQuotaHistoryContext.Mode = .apiKey, raw: Bool = false,
                  scope: GLMUsageScope = .unavailable, cards: String? = nil) -> GLMOnceReadContext {
            GLMOnceReadContext(.init(key: key, error: "", mode: key == nil ? nil : mode), rawKey: raw,
                               scope: scope, cards: cards.map { (jwt: $0, maas: "fixture") })
        }
        let before = once("a")
        try check(before == once("a") && before != once("b") && before != once(nil),
                  "two unpaired plans or logout must not accept an in-flight result")
        try check(once("a", mode: .oauth) != once("b", mode: .oauth)
                  && before != once("a", raw: true) && before != once("a", scope: allowed),
                  "anonymous OAuth, auth mode and usage consent participate in the output guard")
        try check(once("a", cards: "old") != once("a", cards: "new") && once("a", cards: "old") != before,
                  "a separate ZCode login change must reject the old card inventory")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let now = calendar.date(from: DateComponents(year: 2026, month: 3, day: 11, hour: 19))!
        let today = GLMLocalModelStats.Period.today.windowStart(now: now, calendar: calendar)
        let seven = GLMLocalModelStats.Period.sevenDays.windowStart(now: now, calendar: calendar)
        let thirty = GLMLocalModelStats.Period.thirtyDays.windowStart(now: now, calendar: calendar)
        try check(seven == calendar.date(from: DateComponents(year: 2026, month: 3, day: 5))
                  && thirty == calendar.date(from: DateComponents(year: 2026, month: 2, day: 10)),
                  "calendar windows across DST")
        let path = root.appendingPathComponent("combined.sqlite").path
        var db: OpaquePointer?
        try check(sqlite3_open(path, &db) == SQLITE_OK, "open fixture")
        defer { sqlite3_close(db) }
        func ms(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }
        try check(sqlite3_exec(db, """
            CREATE TABLE model_usage (started_at INTEGER, provider_id TEXT, model_id TEXT, status TEXT,
              provider_total_tokens INTEGER, computed_total_tokens INTEGER, cancelled_by_user INTEGER DEFAULT 0,
              output_tokens INTEGER DEFAULT 10, first_token_at INTEGER DEFAULT 1000, completed_at INTEGER DEFAULT 2000,
              time_to_first_token_ms INTEGER DEFAULT 100, input_tokens INTEGER DEFAULT 90,
              cache_read_input_tokens INTEGER DEFAULT 81, cache_creation_input_tokens INTEGER DEFAULT 0);
            INSERT INTO model_usage(started_at,provider_id,model_id,status,provider_total_tokens,computed_total_tokens) VALUES
            (\(ms(today)), 'account:bigmodel-start-plan','glm-5.4','completed',100,999),
            (\(ms(now)), 'builtin:bigmodel-start-plan','GLM-5.4','completed',NULL,100),
            (\(ms(today)), 'account:bigmodel-individual-coding-plan','paid','completed',100,100),
            (\(ms(today)), 'other','glm-5.4','completed',10000,10000),
            (\(ms(today)), 'account:bigmodel-start-plan','running','running',100,100),
            (\(ms(seven)), 'account:bigmodel-start-plan','boundary','completed',100,100),
            (\(ms(seven)-1), 'account:bigmodel-start-plan','before','completed',100,100),
            (\(ms(thirty)), 'account:bigmodel-start-plan','oldest','completed',100,100),
            (\(ms(thirty)-1), 'account:bigmodel-start-plan','outside','completed',100,100);
            """, nil, nil, nil) == SQLITE_OK, "seed fixture")
        let local = try GLMStartPlanUsage.load(from: thirty, to: now, databasePath: path, calendar: calendar)
        let server = ModelUsage(totalTokens: 600, totalCalls: 5, byModel: [("API-only", 400), ("paid", 150), ("GLM-5.4", 50)])
        let result = local.merging(server, from: today, to: now)
        try check(result.totalTokens == 800 && result.totalCalls == 7 && result.startCalls == 2 && result.startTokens == 200,
                  "paid, running or unrelated requests must not be added")
        try check(local.merging(server, from: seven, to: now).startCalls == 3 &&
                  local.merging(server, from: thirty, to: now).startCalls == 5 &&
                  local.merging([.init(day: today, tokens: 600)], calendar: calendar).first?.tokens == 800,
                  "day chart and period cutoffs disagree")
        let names = TokenModelList.visible(result.byModel).map(\.name)
        let sample = GLMLocalModelStats.Snapshot.aligned(names: names, samples: local.performance?[.today])
        try check(names == ["API-only", "GLM-5.4", "paid"] && sample.rows.map(\.name) == names &&
                  sample.rows.map(\.requests) == [0,2,1] && sample.overall?.inputTokens == 270 &&
                  sample.overall?.cacheHitRate == 0.9, "inconsistent sample scope, ordering or coverage")
        try check(GLMLocalModelStats.cacheStat(sample.rows[0]).input == "—" &&
                  GLMLocalModelStats.speedStat(sample.rows[0]).speed == "—", "zero substituted for missing measurement")
        let noCoverage = GLMLocalModelStats.Snapshot.aligned(names: ["API-only"], samples: local.performance?[.today])
        try check(noCoverage.overall == nil && local.performance?[.sevenDays]?.rows.count == 3 &&
                  local.performance?[.thirtyDays]?.rows.count == 5, "sample boundaries or unmatched models leaked")
    }
}
