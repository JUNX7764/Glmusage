import Foundation

extension GLMOfflineRegression {
    /// 只检查请求和假响应，不创建网络任务。
    static func testTransportBoundaries(now: Date) throws {
        let get = URLRequest(url: URL(string: "https://service.invalid/status")!)
        let next = URLRequest(url: URL(string: "https://service.invalid/other")!)
        var post = get
        post.httpMethod = "POST"
        guard Fetcher.allowsRedirect(from: get, to: next),
              !Fetcher.allowsRedirect(from: post, to: next) else {
            throw Failure(description: "authenticated redirection must never replay a write")
        }
        for target in ["http://service.invalid", "https://different.invalid", "https://service.invalid:8443"] {
            guard !Fetcher.allowsRedirect(from: get, to: URLRequest(url: URL(string: target)!)) else {
                throw Failure(description: "unexpected origin for an authenticated request")
            }
        }
        let raw: [String: Any] = ["code": 40001, "msg": "private fixture text"]
        let cards = Fetcher.parseResetStatus(raw, now: now)
        let use = Fetcher.parseResetUseResponse(raw, httpStatus: 200)
        let failure = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut,
                              userInfo: [NSLocalizedDescriptionKey: "private fixture text"])
        guard cards.fiveHourError == "code 40001", cards.weekError == cards.fiveHourError,
              use.error == "code 40001", !use.retryable,
              Fetcher.networkFailure(failure) == "请求超时" else {
            throw Failure(description: "raw response or request metadata reached error output")
        }
        for invalid in [now.timeIntervalSince1970, 1e100] {
            let result = Fetcher.parseResetCards(["available_five_hour_resets": [["expire_at": invalid]],
                                                  "available_week_resets": []], now: now)
            let quota = Fetcher.parseQuota(["limits": [
                ["type": "CREDIT_LIMIT", "unit": 6, "number": 1, "usage": 100, "currentValue": 10,
                 "remaining": 90, "percentage": 10, "nextResetTime": invalid]
            ]], error: nil, now: now)
            guard result.fiveHour == nil, result.fiveHourError != nil, result.week == [],
                  quota.week?.remaining == 90, quota.week?.reset == nil, quota.weekWarning != nil,
                  GLMHistoryAdapter.observation(quota, requestStartedAt: now, observedAt: now) == nil else {
                throw Failure(description: "invalid service timestamp accepted as evidence")
            }
        }
    }
}
