import AppKit
import Foundation

public enum AskpassPromptKind: Equatable, Sendable {
    case password
    case passphrase
    case oneTimeCode
}

/// OpenSSH 的 askpass 通道。ssh/sftp 运行在我们持有的 PTY 里，若让它向 tty 索要
/// 口令，密码会混进终端输出；用 SSH_ASKPASS_REQUIRE=force 强制走 askpass，
/// 机密只从一次性文件读取，路径通过环境变量传给子进程。
public enum AskpassHelper {
    public static let fileEnvironmentKey = "MIOTERM_ASKPASS_FILE"
    public static let modeArgument = "--askpass"

    public static func isAskpassInvocation(arguments: [String]) -> Bool {
        arguments.count > 1 && arguments[1] == modeArgument
    }

    /// 由 ssh 调用：优先从一次性机密文件中匹配密码/私钥口令；遇到 Google Authenticator 等
    /// 二次动态验证码提示（或密码被拒后二次询问）时弹出原生输入框交由用户输入。
    public static func runAndExit(arguments: [String]) -> Never {
        let prompt = arguments.count > 2 ? arguments[2] : ""
        let path = ProcessInfo.processInfo.environment[fileEnvironmentKey] ?? ""
        let kind = classifyPrompt(prompt)

        var storedSecret = ""
        if !path.isEmpty, let data = FileManager.default.contents(atPath: path),
           let text = String(data: data, encoding: .utf8) {
            storedSecret = selectSecret(in: text, matching: prompt)
        }

        if kind != .oneTimeCode, !storedSecret.isEmpty, let markerSuffix = markerSuffix(for: prompt, kind: kind), !path.isEmpty {
            let markerPath = path + markerSuffix
            if !FileManager.default.fileExists(atPath: markerPath) {
                FileManager.default.createFile(atPath: markerPath, contents: nil)
                FileHandle.standardOutput.write(Data((storedSecret + "\n").utf8))
                exit(0)
            }
        }

        // 需要用户输入动态验证码（Google Authenticator / TOTP / MFA）或重新输入凭据。
        let answer = MainActor.assumeIsolated {
            promptUserInteractively(prompt: prompt, kind: kind)
        }
        guard let answer else {
            exit(1)
        }
        FileHandle.standardOutput.write(Data((answer + "\n").utf8))
        exit(0)
    }

    static func markerSuffix(for prompt: String, kind: AskpassPromptKind) -> String? {
        switch kind {
        case .password:
            let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            // keyboard-interactive 提示通常形如 "(user@host) Password:"，与 password 认证分开计数，
            // 防止 password 认证被拒后切到 keyboard-interactive 时无法自动填入已保存密码。
            return trimmed.hasPrefix("(") ? ".kipwused" : ".pwused"
        case .passphrase:
            return ".ppused"
        case .oneTimeCode:
            return nil
        }
    }

    public static func classifyPrompt(_ prompt: String) -> AskpassPromptKind {
        let lower = prompt.lowercased()
        let otpKeywords = [
            "verification code", "google authenticator", "authenticator",
            "one-time", "one time", "otp", "passcode", "2fa", "mfa",
            "duo", "security code", "token code", "验证码", "动态码",
        ]
        if otpKeywords.contains(where: { lower.contains($0) }) {
            return .oneTimeCode
        }
        if lower.contains("passphrase") || lower.contains("private key") {
            return .passphrase
        }
        return .password
    }

    /// 识别终端 PTY 中直接输出的系统口令提示，仅对明确的密码/私钥口令提示返回类型；
    /// 二次验证码提示（.oneTimeCode）及普通 shell 输出一律返回 nil，交由用户在终端内输入。
    public static func interactiveSecretKind(forTerminalLine line: String) -> AskpassPromptKind? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix(":") else { return nil }
        let kind = classifyPrompt(trimmed)
        switch kind {
        case .oneTimeCode:
            return nil
        case .passphrase:
            return .passphrase
        case .password:
            return trimmed.lowercased().hasSuffix("password:") ? .password : nil
        }
    }

    @MainActor
    private static func promptUserInteractively(prompt: String, kind: AskpassPromptKind) -> String? {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = kind == .oneTimeCode ? "SSH 二次身份验证" : "SSH 身份验证"
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        alert.informativeText = trimmedPrompt.isEmpty
            ? (kind == .oneTimeCode ? "请输入动态验证码：" : "请输入密码：")
            : trimmedPrompt

        let field: NSTextField = kind == .oneTimeCode
            ? NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
            : NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = kind == .oneTimeCode ? "例如 6 位动态验证码" : ""
        alert.accessoryView = field
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field

        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return nil }
        return field.stringValue
    }

    /// 会话结束后清理一次性口令文件；进程被强杀时可能没机会调用，
    /// 所以启动时清扫整个目录（包装脚本除外）。
    public static func cleanupStaleFiles(in directory: URL = AppPaths.askpassDirectory) {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name != "askpass.sh" {
            try? fileManager.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    public static func destroy(fileAt url: URL?) {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(atPath: url.path + ".pwused")
        try? FileManager.default.removeItem(atPath: url.path + ".kipwused")
        try? FileManager.default.removeItem(atPath: url.path + ".ppused")
    }

    /// 同一会话可能先后索要连接口令与私钥口令，因此文件里按键值行存放。
    static func selectSecret(in text: String, matching prompt: String) -> String {
        switch classifyPrompt(prompt) {
        case .oneTimeCode:
            return ""
        case .passphrase, .password:
            break
        }
        var password = ""
        var passphrase = ""
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let separator = line.firstIndex(of: "=") else { continue }
            let key = line[line.startIndex..<separator]
            guard let decoded = Data(base64Encoded: String(line[line.index(after: separator)...])),
                  let value = String(data: decoded, encoding: .utf8) else { continue }
            switch key {
            case "password": password = value
            case "passphrase": passphrase = value
            default: break
            }
        }
        if classifyPrompt(prompt) == .passphrase {
            return passphrase
        }
        return password
    }
}

/// 一次会话的 askpass 材料：写入 0600 临时文件，会话结束时删除。
/// base64 保证含换行的口令也不会破坏行式存储。
public struct AskpassMaterial: CustomStringConvertible, CustomDebugStringConvertible {
    public let url: URL
    private let fileManager = FileManager.default

    public init(password: String?, privateKeyPassphrase: String?) throws {
        let directory = AppPaths.askpassDirectory
        try AppPaths.ensureDirectories()
        url = directory.appendingPathComponent(UUID().uuidString)
        var lines: [String] = []
        if let password, !password.isEmpty {
            lines.append("password=\(Self.encode(password))")
        }
        if let privateKeyPassphrase, !privateKeyPassphrase.isEmpty {
            lines.append("passphrase=\(Self.encode(privateKeyPassphrase))")
        }
        let contents = lines.joined(separator: "\n") + "\n"
        try contents.data(using: .utf8)?.write(to: url, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public func destroy() {
        try? fileManager.removeItem(at: url)
    }

    public var description: String { "AskpassMaterial(\(url.lastPathComponent))" }
    public var debugDescription: String { description }

    static func encode(_ value: String) -> String { Data(value.utf8).base64EncodedString() }
}

/// ssh 会把提示语作为第一个参数交给 SSH_ASKPASS 程序，而我们的可执行文件需要用
/// `--askpass` 区分自身角色，因此生成一个转发用的包装脚本。
public enum AskpassLauncher {
    public static var url: URL { AppPaths.askpassDirectory.appendingPathComponent("askpass.sh") }

    /// ssh 在 exec 时不解析 GUI 会话的环境，可执行文件路径必须写死在脚本里。
    public static func install(executablePath: String) throws {
        try AppPaths.ensureDirectories()
        let script = "#!/bin/sh\nexec '\(executablePath)' \(AskpassHelper.modeArgument) \"$@\"\n"
        try script.data(using: .utf8)!.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}
