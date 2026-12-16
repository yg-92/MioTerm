import Foundation

/// 本次连接要注入的机密。为空时不启用 askpass，口令提示会照常出现在终端里，
/// 由用户自己输入 —— 这也是原生终端该有的行为。
public struct TerminalSecrets: Equatable, Sendable {
    public var password: String?
    public var passphrase: String?

    public init(password: String? = nil, passphrase: String? = nil) {
        self.password = password
        self.passphrase = passphrase
    }

    public var hasContent: Bool {
        !(password ?? "").isEmpty || !(passphrase ?? "").isEmpty
    }
}

/// 一次子进程启动计划。`askpassFile` 需要在进程退出后销毁。
public struct ProcessLaunch: Equatable, Sendable {
    public var executable: String
    public var arguments: [String]
    /// SwiftTerm 的 startProcess 接收 `KEY=VALUE` 形式的数组。
    public var environment: [String]
    public var askpassFile: URL?

    public init(executable: String, arguments: [String], environment: [String], askpassFile: URL? = nil) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.askpassFile = askpassFile
    }

    /// 一次性外部命令（连接测试）用字典形式的环境变量，
    /// SwiftTerm 的 PTY 需要 `KEY=VALUE` 数组，这里做一次转换。
    public var environmentDictionary: [String: String] {
        var result: [String: String] = [:]
        for entry in environment {
            guard let separator = entry.firstIndex(of: "=") else { continue }
            result[String(entry[entry.startIndex..<separator])] = String(entry[entry.index(after: separator)...])
        }
        return result
    }

    /// 日志里绝不出现口令：askpass 相关文件路径本身不含机密，但为了省事
    /// 统一屏蔽掉带 askpass 关键字的环境项。
    public var redactedDescription: String {
        "\(executable) \(arguments.joined(separator: " ")) | env " + environment
            .map { $0.hasPrefix(AskpassHelper.fileEnvironmentKey) ? "\(AskpassHelper.fileEnvironmentKey)=<hidden>" : $0 }
            .joined(separator: " ")
    }
}

public enum SSHLaunchError: LocalizedError, Equatable {
    case identityFileMissing(String)

    public var errorDescription: String? {
        switch self {
        case .identityFileMissing(let path): return "私钥文件不存在：\(path)"
        }
    }
}

/// 把主机配置翻成 `/usr/bin/ssh` 的命令行。加密、认证与主机密钥校验都交给
/// 系统 OpenSSH，这里只负责拼装选项。
public enum SSHLaunchPlanner {
    public static let sshPath = "/usr/bin/ssh"

    public struct Context: Sendable {
        public var knownHostsURL: URL
        public var askpassLauncherURL: URL
        public var inheritedEnvironment: [String: String]

        public init(knownHostsURL: URL, askpassLauncherURL: URL, inheritedEnvironment: [String: String]) {
            self.knownHostsURL = knownHostsURL
            self.askpassLauncherURL = askpassLauncherURL
            self.inheritedEnvironment = inheritedEnvironment
        }

        public static func live() -> Context {
            Context(
                knownHostsURL: AppPaths.knownHostsFile,
                askpassLauncherURL: AskpassLauncher.url,
                inheritedEnvironment: ProcessInfo.processInfo.environment
            )
        }
    }

    /// 交互式终端：强制分配远端 PTY，并启用 ControlMaster 供同主机 SFTP 复用（避免 Google Authenticator 2FA 重复输码）。
    /// 默认通过 SSH_ASKPASS 静默填入已保存密码（终端不回显 `password:` 提示）；
    /// 若主机需要 2FA 等交互输入，传 `forceInteractiveTTY: true` 回退到终端内直接交互。
    public static func terminalLaunch(host: HostProfile, secrets: TerminalSecrets?, context: Context,
                                      forceInteractiveTTY: Bool = false) throws -> ProcessLaunch {
        var arguments = commonOptions(for: host, context: context, x11Forwarding: host.x11Forwarding)
        arguments.append(contentsOf: [
            "-o", "ControlMaster=auto",
            "-o", "ControlPath=/tmp/mioterm-ssh-%C",
            "-o", "ControlPersist=no",
        ])
        arguments.append("-tt")
        arguments.append(contentsOf: destinationArguments(for: host))
        // 指定启动目录时改用 “带命令的登录”：先 cd 再执行登录 shell，
        // 效果与手动登录后 cd 一致，且不会把命令回显进终端。
        if !host.startupDirectory.isEmpty {
            arguments.append(startupCommand(directory: host.startupDirectory))
        }
        return try make(arguments: arguments, host: host, secrets: secrets, context: context,
                        x11Forwarding: host.x11Forwarding, useAskpass: !forceInteractiveTTY)
    }

    /// 检测同主机终端建立的 ControlMaster 套接字是否已完成认证并就绪。
    public static func isControlMasterReady(host: HostProfile) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: sshPath)
        var arguments = [
            "-o", "ControlPath=/tmp/mioterm-ssh-%C",
            "-O", "check",
        ]
        if let flag = host.addressFamily.sshFlag {
            arguments.append(flag)
        }
        if host.port != 22 {
            arguments.append(contentsOf: ["-p", "\(host.port)"])
        }
        arguments.append(contentsOf: destinationArguments(for: host))
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    /// SFTP 子系统通道：`ssh -T -s host sftp`，无 PTY、纯二进制管道，
    /// 与 sftp(1) 内部机制相同，因此不必在远端查找 sftp-server 路径。
    /// 若终端会话已建立同主机 ControlMaster，则直接复用其已认证隧道（免二次 2FA 验证）。
    public static func sftpLaunch(host: HostProfile, secrets: TerminalSecrets?, context: Context) throws -> ProcessLaunch {
        var arguments = commonOptions(for: host, context: context)
        arguments.append(contentsOf: [
            "-o", "ControlMaster=no",
            "-o", "ControlPath=/tmp/mioterm-ssh-%C",
        ])
        arguments.append(contentsOf: ["-T", "-s"])
        arguments.append(contentsOf: destinationArguments(for: host))
        arguments.append("sftp")
        return try make(arguments: arguments, host: host, secrets: secrets, context: context)
    }

    /// 只做认证与密钥交换、不开 shell 的连通性测试或远端轻量探测。
    public static func probeLaunch(
        host: HostProfile,
        secrets: TerminalSecrets?,
        context: Context,
        remoteCommand: String = "true"
    ) throws -> ProcessLaunch {
        var arguments = commonOptions(for: host, context: context)
        arguments.append("-T")
        if secrets?.hasContent != true {
            // 没有存凭据时绝不弹提示，测试连接应当立即失败而不是挂住。
            arguments.append(contentsOf: ["-o", "BatchMode=yes", "-o", "NumberOfPasswordPrompts=0"])
        }
        arguments.append(contentsOf: destinationArguments(for: host))
        arguments.append(remoteCommand)
        return try make(arguments: arguments, host: host, secrets: secrets, context: context)
    }

    private static func make(arguments: [String], host: HostProfile, secrets: TerminalSecrets?,
                             context: Context, x11Forwarding: X11Forwarding = .off,
                             useAskpass: Bool = true) throws -> ProcessLaunch {
        var askpassFile: URL?
        if useAskpass, let secrets, secrets.hasContent {
            try validateIdentity(host: host)
            askpassFile = try AskpassMaterial(password: secrets.password, privateKeyPassphrase: secrets.passphrase).url
        } else if !useAskpass {
            try validateIdentity(host: host)
        }
        return ProcessLaunch(
            executable: sshPath,
            arguments: arguments,
            environment: environment(for: host, context: context, askpassFile: askpassFile, x11Forwarding: x11Forwarding),
            askpassFile: askpassFile
        )
    }

    static func commonOptions(for host: HostProfile, context: Context,
                              x11Forwarding: X11Forwarding = .off) -> [String] {
        var options: [String] = []
        if let flag = host.addressFamily.sshFlag {
            options.append(flag)
        }
        options.append(contentsOf: [
            "-o", "LogLevel=ERROR",
            // ~/.ssh/config 里的 EscapeChar 会截获 “~”，会话里输入波浪号时
            // 可能意外进入 ssh 的转义命令，这里统一关掉。
            "-o", "EscapeChar=none",
            "-o", "StrictHostKeyChecking=yes",
            // known_hosts 路径含空格（Application Support），必须用双引号包住，
            // 否则 OpenSSH 会按空白拆成多个文件名。
            "-o", "UserKnownHostsFile=\"\(context.knownHostsURL.path)\"",
            "-o", "GlobalKnownHostsFile=/dev/null",
            "-o", "ConnectTimeout=\(max(1, host.connectTimeout))",
            "-o", "TCPKeepAlive=yes",
            "-o", "BatchMode=no",
            "-o", "ClearAllForwardings=yes",
        ])
        if host.keepaliveInterval > 0 {
            options.append(contentsOf: ["-o", "ServerAliveInterval=\(host.keepaliveInterval)", "-o", "ServerAliveCountMax=3"])
        }
        // X11 转发只在终端通道开：SFTP 那条 `ssh -T -s` 不需要窗口，跟着转每次都会
        // 在远端 ~/.Xauthority 里多塞一枚没人用的 cookie。
        // 顺带确认过（OpenSSH 10.5 实测）上面那句 ClearAllForwardings 只管端口转发，
        // 不会把这里的 ForwardX11 或 ~/.ssh/config 里的转发一起清掉。
        switch x11Forwarding {
        case .off: break
        case .restricted: options.append(contentsOf: ["-o", "ForwardX11=yes"])
        case .trusted: options.append(contentsOf: ["-o", "ForwardX11=yes", "-o", "ForwardX11Trusted=yes"])
        }
        options.append(contentsOf: authOptions(for: host))
        if host.port != 22 {
            options.append(contentsOf: ["-p", "\(host.port)"])
        }
        return options
    }

    static func authOptions(for host: HostProfile) -> [String] {
        var options: [String] = []
        let identity = (host.identityFile as NSString).expandingTildeInPath
        switch host.authMethod {
        case .automatic:
            if !identity.isEmpty { options.append(contentsOf: ["-i", identity]) }
        case .password:
            options.append(contentsOf: [
                // 优先 keyboard-interactive，支持 Google Authenticator 等 2FA 与密码同轮交互，
                // 避免先走 password 认证失败再重试导致多次弹窗；不支持时自动回落 password。
                "-o", "PreferredAuthentications=keyboard-interactive,password",
                "-o", "PubkeyAuthentication=no",
                "-o", "IdentitiesOnly=yes",
                "-o", "NumberOfPasswordPrompts=1",
            ])
        case .privateKey:
            options.append(contentsOf: ["-o", "PreferredAuthentications=publickey", "-o", "IdentitiesOnly=yes"])
            if !identity.isEmpty { options.append(contentsOf: ["-i", identity]) }
        }
        return options
    }

    static func destinationArguments(for host: HostProfile) -> [String] {
        if host.username.isEmpty { return [host.address] }
        return ["-l", host.username, host.address]
    }

    /// 远端命令由 sshd 交给登录 shell 解析，因此只按 POSIX 规则转义。
    static func startupCommand(directory: String) -> String {
        "cd \(posixQuote(directory)) && exec \"${SHELL:-/bin/sh}\" -l"
    }

    static func posixQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func environment(for host: HostProfile, context: Context, askpassFile: URL?,
                           x11Forwarding: X11Forwarding = .off) -> [String] {
        let inherited = context.inheritedEnvironment
        var entries: [String] = []
        // SSH_AUTH_SOCK 决定 agent 认证能否复用，HOME 决定 ssh_config 与
        // ~/.ssh 里的默认密钥能否读到，必须透传。
        for key in ["HOME", "USER", "LOGNAME", "LANG", "LC_CTYPE", "SSH_AUTH_SOCK"] {
            if let value = inherited[key], !value.isEmpty { entries.append("\(key)=\(value)") }
        }
        // 转发 X11 时 DISPLAY 也必须带上：ssh 要靠它找本机 X 服务取真 cookie。
        // 环境是按白名单重建的，少了这一项 ssh 只会生成一份假 cookie，
        // 远端 `echo $DISPLAY` 有值但程序一律 “Cannot open display”。
        if x11Forwarding.isEnabled, let display = inherited["DISPLAY"], !display.isEmpty {
            entries.append("DISPLAY=\(display)")
        }
        entries.append("PATH=\(inherited["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")")
        if inherited["LANG"] == nil { entries.append("LANG=en_US.UTF-8") }
        entries.append("TERM=\(TerminalTypes.resolved(host.terminalType, default: TerminalTypes.fallback))")
        entries.append("COLORTERM=truecolor")
        if let askpassFile {
            entries.append("SSH_ASKPASS=\(context.askpassLauncherURL.path)")
            entries.append("SSH_ASKPASS_REQUIRE=force")
            entries.append("\(AskpassHelper.fileEnvironmentKey)=\(askpassFile.path)")
        }
        return entries
    }

    /// 本机 X11 服务用的 xauth。系统 ssh 的 XAuthLocation 也指向这里
    /// （`ssh -G` 实测），XQuartz 没装时这个文件就不存在。
    public static let xauthPath = "/opt/X11/bin/xauth"

    /// 开了转发但本机条件不齐时，ssh 只会拿一份假 cookie：参数看着全对，
    /// 远端窗口却必然连不上。这种“全都按你说的做了但没生效”最难查，
    /// 所以在连接前把缺的那一环说出来。
    public static func x11PreflightWarning(host: HostProfile, context: Context,
                                           xauthExists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String? {
        guard host.protocolKind == .ssh, host.x11Forwarding.isEnabled else { return nil }
        if !xauthExists(xauthPath) {
            return "已开 X11 转发，但本机没有 \(xauthPath)（XQuartz 未安装？）：远端窗口连不上本机 X 服务"
        }
        let display = context.inheritedEnvironment["DISPLAY"] ?? ""
        guard !display.isEmpty else {
            return "已开 X11 转发，但本机没有 DISPLAY（XQuartz 大概还没运行）：先打开一次 XQuartz 再重连"
        }
        return nil
    }

    private static func validateIdentity(host: HostProfile) throws {
        guard host.authMethod == .privateKey else { return }
        let path = (host.identityFile as NSString).expandingTildeInPath
        if path.isEmpty || !FileManager.default.fileExists(atPath: path) {
            throw SSHLaunchError.identityFileMissing(path.isEmpty ? "（未填写）" : path)
        }
    }
}
