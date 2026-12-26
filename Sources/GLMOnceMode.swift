import Foundation

// MARK: - 入口（支持 --once 命令行自检）

/// 用量合计范围可能同为 unavailable，不能单独用来判断异步结果是否仍属于当前连接。
struct GLMOnceReadContext: Equatable {
    private let key: String?
    private let plan: GLMQuotaHistoryContext?
    let rawKey: Bool
    let scope: GLMUsageScope
    private let cardSession: String?

    init(_ credential: CredStore.TypedPlanCredential, rawKey: Bool, scope: GLMUsageScope,
         cards: (jwt: String, maas: String)?) {
        key = credential.key
        plan = credential.context
        self.rawKey = rawKey
        self.scope = scope
        cardSession = cards.map { GLMResetIdentity.session(jwt: $0.jwt, maas: $0.maas) }
    }
}

enum GLMOnceReport {
    static func cardsLine(_ cards: ResetCards, now: Date) -> String {
        func summary(_ label: String, _ dates: [Date]?) -> String {
            guard let dates else { return "\(label) --" }
            let available = GLMFreshness.availableCards(dates, now: now)
            let times = available.map { Fmt.fullTime.string(from: $0) }.joined(separator: ", ")
            return "\(label) x\(available.count)" + (times.isEmpty ? "" : " [\(times)]")
        }
        return "cards: " + summary("5h", cards.fiveHour) + " " + summary("week", cards.week)
    }
}

func onceMode() {
    let credential = CredStore.loadPlanCredentialTyped()
    guard let key = credential.key else {
        print("\(credential.error)；可在 ZCode 的「使用统计」查看，或通过 GLM_API_KEY 提供 API Key"); exit(1)
    }
    let resetCredential = CredStore.loadResetCredential()
    let start = GLMOnceReadContext(credential, rawKey: CredStore.isSavedKeyActive,
                                   scope: GLMUsageScope.current(credential), cards: resetCredential.tokens)
    let group = DispatchGroup()
    // 与 App 主路径同款：网络回调来自不同线程，全部经加锁 accumulator 合并，
    // 避免 --once 里多线程直接写同一 struct（wait 超时后边写边读的撕裂窗口）
    let acc = RefreshAccumulator()
    group.enter()
    Fetcher.fetchQuota(apiKey: key, rawKey: start.rawKey) { r in
        acc.update { current in
            current.fiveHour = r.fiveHour; current.week = r.week
            current.level = r.level; current.quotaError = r.quotaError
            current.fiveHourError = r.fiveHourError; current.weekError = r.weekError
            current.fiveHourWarning = r.fiveHourWarning; current.weekWarning = r.weekWarning
        }
        group.leave()
    }
    let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
    let preload = GLMStartPlanPreload.forRefresh(now: now, scope: start.scope)
    for period in GLMLocalModelStats.Period.allCases {
        let from = period.windowStart(now: now)
        group.enter()
        Fetcher.fetchModelUsage(apiKey: key, from: from, to: now, rawKey: start.rawKey,
                                parseDaily: false, preloadedLocal: preload) { r, _, _, err in
            acc.update { current in
                let failure = r == nil ? (err ?? "?") : nil
                switch period {
                case .today: current.tokensToday = r; current.tokensTodayError = failure
                case .sevenDays: current.tokens7d = r; current.tokens7dError = failure
                case .thirtyDays: current.tokens30d = r; current.tokens30dError = failure
                }
            }
            group.leave()
        }
    }
    group.enter()
    Fetcher.fetchToolUsage(apiKey: key, from: GLMLocalModelStats.Period.thirtyDays.windowStart(now: now), to: now, rawKey: start.rawKey) { r, error in
        acc.update {
            $0.tools30d = r
            $0.toolsError = r == nil ? (error ?? "no data") : nil
        }
        group.leave()
    }
    // 重置卡（额度重置卡）+ 套餐到期：与 token 统计同批拉取（登录态 token 与连接 key 相互独立）
    if let (jwt, maas) = resetCredential.tokens {
        group.enter()
        Fetcher.fetchResetCards(jwt: jwt, maas: maas) { r in
            acc.update { current in
                current.resetCards = ResetCards(fiveHour: r.fiveHour, week: r.week)
                current.fiveHourCardsError = r.fiveHourError
                current.weekCardsError = r.weekError
                current.resetCardsError = [r.fiveHourError, r.weekError].compactMap { $0 }.joined(separator: "; ")
            }
            group.leave()
        }
    } else {
        acc.update { current in
            let error = resetCredential.error
            current.fiveHourCardsError = error
            current.weekCardsError = error
            current.resetCardsError = error
        }
    }
    group.enter()
    Fetcher.fetchSubscription(apiKey: key) { r, err in
        acc.update { current in
            current.subscription = r
            current.subscriptionSucceeded = err == nil
            current.subscriptionError = err
        }
        group.leave()
    }
    let completed = group.wait(timeout: .now() + 25) == .success
    let live = CredStore.loadPlanCredentialTyped()
    guard start == GLMOnceReadContext(live, rawKey: CredStore.isSavedKeyActive,
                                      scope: GLMUsageScope.current(live), cards: CredStore.loadResetCredential().tokens) else {
        fputs("统计连接已切换，已丢弃上次结果。\n", stderr); exit(1)
    }
    let data = acc.snapshot()
    let quotaOK: Date? = (data.fiveHour != nil || data.week != nil) ? Date() : nil
    let tokensOK: Date? = (data.tokensToday != nil || data.tokens7d != nil || data.tokens30d != nil) ? Date() : nil

    func line(_ e: LimitEntry?) -> String {
        guard let e = e else { return "--" }
        var s = "remaining=\(Fmt.pctLong(e.usedRemainingRatio)) used=\(Fmt.credits(e.used))/\(Fmt.credits(e.limit))"
        s += " reset=\(e.reset.map { Fmt.dayTime($0) } ?? "未知")"
        return s
    }
    let pk = Peak.evaluate()
    print("menubar: 5H \(Fmt.pct(data.fiveHour?.usedRemainingRatio)) / 7D \(Fmt.pct(data.week?.usedRemainingRatio))")
    print("peak: \(pk.line)")
    print("level: \(data.level ?? "?")")
    print("5h  \(line(data.fiveHour))")
    print("7d  \(line(data.week))")
    for (label, s) in [("today", data.tokensToday), ("7d", data.tokens7d), ("30d", data.tokens30d)] {
        if let s = s {
            let models = s.byModel.map { "\($0.name)=\(Fmt.tokens($0.tokens))" }.joined(separator: " ")
            print("tokens \(label): total=\(Fmt.tokens(s.totalTokens)) calls=\(Fmt.count(s.totalCalls)) \(models)")
        }
    }
    for (period, err) in [(GLMLocalModelStats.Period.today, data.tokensTodayError),
                          (.sevenDays, data.tokens7dError), (.thirtyDays, data.tokens30dError)] {
        if let err { print("tokens \(period.label) error: \(err)") }
    }
    if let t = data.tools30d {
        print("tools 30d: search=\(Fmt.count(t.networkSearch)) webRead=\(Fmt.count(t.webRead))")
    }
    if let e = data.toolsError { print("tools 30d error: \(e)") }
    if let c = data.resetCards { print(GLMOnceReport.cardsLine(c, now: Date())) }
    if let e = data.fiveHourCardsError { print("5h cards error: \(e)") }
    if let e = data.weekCardsError { print("week cards error: \(e)") }
    if let sub = data.subscription {
        var s = "subscription: \(sub.name)"
        if let exp = sub.expireDate { s += " expire=\(Fmt.fullSec.string(from: exp))" }
        print(s)
    }
    if data.subscriptionSucceeded && data.subscription == nil { print("subscription: no valid subscription") }
    if let e = data.subscriptionError { print("subscription error: \(e)") }
    if let e = data.fiveHourError { print("5h quota: \(e)") }
    if let e = data.weekError { print("7d quota: \(e)") }
    if let w = data.fiveHourWarning { print("5h quota warning: \(w)") }
    if let w = data.weekWarning { print("7d quota warning: \(w)") }
    if let e = data.quotaError { print("quota error: \(e)") }
    print("lastOK: quota=\(Fmt.lastOK(quotaOK)) tokens=\(Fmt.lastOK(tokensOK))")
    guard completed else {
        fputs("查询超时，以上仅为已返回的部分结果。\n", stderr)
        exit(1)
    }
    exit(quotaOK == nil ? 1 : 0)
}
