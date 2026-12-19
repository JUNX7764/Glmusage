import AppKit
import Security

// 单独编译的测试宿主，只能连接与生产域分开的演练服务。输出不含任何条目内容。
#if !GLM_KEYCHAIN_LAB
#error("This host is only for isolated keychains")
#endif

let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
let mode = CommandLine.arguments.dropFirst().first ?? ""
let migrated = Data("fixture-from-old-build".utf8)
let fresh = Data("fixture-from-new-build".utf8)
func verify(_ operation: GLMKeychainAction?, _ data: Data? = nil, expected: Data? = nil) {
    let (reply, pid) = GLMKeychainClient.request(operation, payload: data)
    let preflight = mode == "--check-denied"
    let passed: Bool
    if preflight {
        passed = pid > 0 && reply.data == nil && (reply.status == errSecInteractionNotAllowed || reply.status == errSecAuthFailed)
    } else if mode == "--check-untrusted" {
        passed = pid == 0 && reply.status == errSecNotAvailable && reply.data == nil
    } else {
        passed = pid > 0 && reply.status == errSecSuccess && reply.data == expected
    }
    print("stage=\(version) mode=\(mode) host=\(getpid()) component=\(pid) status=\(reply.status) result=\(passed ? "PASS" : "FAIL")")
    exit(passed ? 0 : 1)
}

switch mode {
case "--check", "--check-untrusted": verify(nil)
case "--check-denied": verify(.readPlan)
case "--save": verify(.savePlan, fresh)
case "--cold": verify(.readPlan, expected: fresh)
case "--cold-migration": verify(.readPlan, expected: migrated)
case "--authorize-migration":
    guard version == "1.0.0" else { exit(2) }
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    app.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = "GlmUsage · 授权演练"
    alert.informativeText = """
    本次只访问临时钥匙串 GlmUsageLab 的测试条目。
    点击下方按钮后，请在系统提示中选「始终允许」。
    演练口令为 GLM-Lab-Only-47
    如果弹窗要求登录钥匙串或 Mac 密码，请取消。
    """
    alert.addButton(withTitle: "授权测试条目")
    alert.addButton(withTitle: "取消")
    guard alert.runModal() == .alertFirstButtonReturn else { exit(2) }
    verify(.unlockPlan, expected: migrated)
default: exit(2)
}
