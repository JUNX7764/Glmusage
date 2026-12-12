import Foundation

/// 确认期间仅在内存保存，不能写日志或持久化。
struct GLMResetConfirmation {
    let jwt: String
    let maas: String
    let email: String?

    var accountDescription: String {
        email.map { "实际使用 ZCode 账号：\($0)" } ?? "实际使用 ZCode 账号：身份未知"
    }
    func matches(jwt: String, maas: String, email: String?) -> Bool {
        self.jwt == jwt && self.maas == maas && self.email == email
    }
}
