import Foundation

public enum ConnectionProtocol: String, Codable, CaseIterable, Sendable {
    case ssh
    case telnet
    case serial
    case vnc
    case rdp

    public var displayName: String {
        switch self {
        case .ssh: return L10n.tr(.protocolSSH)
        case .telnet: return L10n.tr(.protocolTelnet)
        case .serial: return L10n.tr(.protocolSerial)
        case .vnc: return L10n.tr(.protocolVNC)
        case .rdp: return L10n.tr(.protocolRDP)
        }
    }

    /// 只有 SSH 走 SFTP 文件面板与指纹确认。
    public var supportsSFTP: Bool { self == .ssh }
    public var usesHostKey: Bool { self == .ssh }

    /// 公认端口，用于表单默认值；串口没有端口概念。
    public var defaultPort: Int? {
        switch self {
        case .ssh: return 22
        case .telnet: return 23
        case .serial: return nil
        case .vnc: return 5900
        case .rdp: return 3389
        }
    }
}

public enum AuthMethod: String, Codable, CaseIterable, Sendable {
    /// 交给系统 OpenSSH：沿用 ~/.ssh/config、agent 与默认密钥。
    case automatic
    /// 只用口令认证，口令由应用通过 askpass 注入。
    case password
    /// 只用指定私钥，私钥口令由应用通过 askpass 注入。
    case privateKey

    public var displayName: String {
        switch self {
        case .automatic: return L10n.tr(.authAutomatic)
        case .password: return L10n.tr(.authPassword)
        case .privateKey: return L10n.tr(.authPrivateKey)
        }
    }
}

/// 远端跑 X11 程序、窗口显示在本机。转发由系统 ssh 完成，窗口归 XQuartz 管，
/// 本端不解析 X 协议，所以这里只决定 ssh 的命令行参数。
public enum X11Forwarding: String, Codable, CaseIterable, Sendable {
    /// 不转发。SFTP 通道永远走这一档，否则每次开文件面板都会在远端
    /// `~/.Xauthority` 里多塞一枚没人用的 cookie。
    case off
    /// `ssh -X`：非可信转发。cookie 20 分钟过期，且远端拿不到本机剪贴板、
    /// 截不了别的窗口 —— 日常首选。
    case restricted
    /// `ssh -Y`：可信转发。Java/AWT 与老 Motif 程序只认这一档，
    /// 代价是远端那个用户对本机 X 服务有完整权限（能截屏、能注入按键）。
    case trusted

    public var displayName: String {
        switch self {
        case .off: return L10n.tr(.hostFormX11Off)
        case .restricted: return L10n.tr(.hostFormX11Restricted)
        case .trusted: return L10n.tr(.hostFormX11Trusted)
        }
    }

    public var isEnabled: Bool { self != .off }
}

/// SSH 连接使用的 IP 地址族：双栈域名在局域网同时存在 A/AAAA 记录时可显式锁定 IPv6（-6）或 IPv4（-4）。
public enum SSHAddressFamily: String, Codable, CaseIterable, Sendable {
    case automatic
    case ipv4
    case ipv6

    public var displayName: String {
        switch self {
        case .automatic: return L10n.tr(.hostFormAddressFamilyAuto)
        case .ipv4: return "IPv4 (-4)"
        case .ipv6: return "IPv6 (-6)"
        }
    }

    public var sshFlag: String? {
        switch self {
        case .automatic: return nil
        case .ipv4: return "-4"
        case .ipv6: return "-6"
        }
    }
}

/// SSH 主机在侧栏展示的操作系统图标；不指定时使用默认终端图标。
public enum SSHSystemIcon: String, Codable, CaseIterable, Sendable {
    case `default`
    case ubuntu
    case debian
    case centos
    case rhel
    case fedora
    case arch
    case alpine
    case kylin
    case macos
    case windows
    case linux

    public var displayName: String {
        switch self {
        case .default: return L10n.tr(.sshSystemIconDefault)
        case .ubuntu: return "Ubuntu"
        case .debian: return "Debian"
        case .centos: return "CentOS"
        case .rhel: return "Red Hat / Rocky"
        case .fedora: return "Fedora"
        case .arch: return "Arch Linux"
        case .alpine: return "Alpine Linux"
        case .kylin: return "麒麟 Kylin"
        case .macos: return "macOS"
        case .windows: return "Windows"
        case .linux: return "Linux"
        }
    }

    /// 根据远端 `cat /etc/os-release || uname -s` 输出识别系统类型。
    public static func detect(fromOSReleaseOutput output: String) -> SSHSystemIcon {
        let lines = output.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var idValue = ""
        var nameValue = ""
        for line in lines {
            let lower = line.lowercased()
            if lower.hasPrefix("id=") {
                idValue = lower.dropFirst(3).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            } else if lower.hasPrefix("name=") || lower.hasPrefix("pretty_name=") {
                nameValue += " " + lower
            }
        }
        let primary = idValue.isEmpty ? output.lowercased() : idValue
        if primary.contains("kylin") || nameValue.contains("kylin") { return .kylin }
        if primary == "ubuntu" { return .ubuntu }
        if primary == "debian" { return .debian }
        if primary == "centos" { return .centos }
        if primary == "rhel" || primary == "rocky" || primary == "almalinux" { return .rhel }
        if primary == "fedora" { return .fedora }
        if primary == "arch" || primary == "manjaro" { return .arch }
        if primary == "alpine" { return .alpine }

        let all = output.lowercased()
        if all.contains("darwin") { return .macos }
        if all.contains("windows") || all.contains("mingw") || all.contains("msys") || all.contains("cygwin") { return .windows }
        if all.contains("linux") { return .linux }
        return .default
    }
}

public enum LineEnding: String, Codable, CaseIterable, Sendable {
    case cr = "CR"
    case lf = "LF"
    case crlf = "CR LF"

    public var data: Data {
        switch self {
        case .cr: return Data([0x0D])
        case .lf: return Data([0x0A])
        case .crlf: return Data([0x0D, 0x0A])
        }
    }
}

public enum Parity: String, Codable, CaseIterable, Sendable {
    case none = "None"
    case even = "Even"
    case odd = "Odd"
    case mark = "Mark"
    case space = "Space"

    public var displayName: String {
        switch self {
        case .none: return L10n.tr(.serialParityNone)
        case .even: return L10n.tr(.serialParityEven)
        case .odd: return L10n.tr(.serialParityOdd)
        case .mark: return L10n.tr(.serialParityMark)
        case .space: return L10n.tr(.serialParitySpace)
        }
    }
}

public struct SerialConfig: Codable, Equatable, Sendable {
    public var device: String
    public var baudRate: Int
    public var dataBits: Int
    public var stopBits: String
    public var parity: Parity
    public var lineEnding: LineEnding
    public var localEcho: Bool
    /// 打开设备时是否拉高 DTR/RTS。部分开发板在这两条线跳变时复位，
    /// 所以默认不动它们，由用户按板子手册显式勾选。
    public var dtr: Bool
    public var rts: Bool

    public init(
        device: String = "",
        baudRate: Int = 115200,
        dataBits: Int = 8,
        stopBits: String = "1",
        parity: Parity = .none,
        lineEnding: LineEnding = .cr,
        localEcho: Bool = false,
        dtr: Bool = false,
        rts: Bool = false
    ) {
        self.device = device
        self.baudRate = baudRate
        self.dataBits = dataBits
        self.stopBits = stopBits
        self.parity = parity
        self.lineEnding = lineEnding
        self.localEcho = localEcho
        self.dtr = dtr
        self.rts = rts
    }

    public static let `default` = SerialConfig()

    public static let supportedStopBits = ["1", "1.5", "2"]
    public static let supportedDataBits = [5, 6, 7, 8]
    public static let minimumBaudRate = 50
    public static let maximumBaudRate = 4_000_000

    /// 逐字段容错解码。串口参数是后加的，旧配置里没有 dtr/rts 这些键，
    /// 而合成的解码器把缺失键当成损坏——那会让整份主机列表被判废。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        device = try container.decodeIfPresent(String.self, forKey: .device) ?? ""
        baudRate = try container.decodeIfPresent(Int.self, forKey: .baudRate) ?? 115_200
        dataBits = try container.decodeIfPresent(Int.self, forKey: .dataBits) ?? 8
        stopBits = try container.decodeIfPresent(String.self, forKey: .stopBits) ?? "1"
        parity = try container.decodeIfPresent(Parity.self, forKey: .parity) ?? .none
        lineEnding = try container.decodeIfPresent(LineEnding.self, forKey: .lineEnding) ?? .cr
        localEcho = try container.decodeIfPresent(Bool.self, forKey: .localEcho) ?? false
        dtr = try container.decodeIfPresent(Bool.self, forKey: .dtr) ?? false
        rts = try container.decodeIfPresent(Bool.self, forKey: .rts) ?? false
    }

    /// 键入的换行按设备要求改写：先把三种换行统一成 LF，再展开成配置里的那一种。
    /// 这样粘贴进来的 CRLF 不会变成两个 CR。
    public func encodeInput(_ data: Data) -> Data {
        data.normalizingLineEndingsToLF().expandingLineFeeds(to: lineEnding.data)
    }
}

public struct HostProfile: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var group: String
    public var tags: [String]
    public var protocolKind: ConnectionProtocol
    public var address: String
    public var port: Int
    public var username: String
    /// 关联的凭据库条目 ID：非空时连接会自动引用该凭据的用户名与密码，凭据更新后所有关联主机同步生效。
    public var credentialID: String?
    public var authMethod: AuthMethod
    /// 私钥文件路径，保存原文内容会绕开 ssh-agent 与 Keychain，也与 OpenSSH 权限模型不符。
    public var identityFile: String
    public var connectTimeout: Int
    public var keepaliveInterval: Int
    public var startupDirectory: String
    /// 空串表示“跟随设置里的默认终端类型”，连接前由 TerminalTypes.resolved 补上。
    public var terminalType: String
    /// X11 转发档位；非 SSH 协议没有 X11 概念，规范化时一律回到 off。
    public var x11Forwarding: X11Forwarding
    /// SSH 连接使用的 IP 协议版本（自动 / -4 / -6）。
    public var addressFamily: SSHAddressFamily
    /// 是否为此主机启用 SFTP 文件通道；旧配置默认保持启用。
    public var sftpEnabled: Bool
    public var supportsSFTP: Bool { protocolKind.supportsSFTP && sftpEnabled }
    /// RDP 主机是否启用远程音频回放；默认关闭以减少音频通道线程与内存开销。
    public var rdpAudioEnabled: Bool
    /// SSH 主机系统图标；非 SSH 协议规范化时回到 default。
    public var systemIcon: SSHSystemIcon
    public var favorite: Bool
    public var notes: String
    public var hostKeyAlgorithm: String
    public var hostKeyFingerprint: String
    public var serial: SerialConfig
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        name: String = "",
        group: String = "",
        tags: [String] = [],
        protocolKind: ConnectionProtocol = .ssh,
        address: String = "",
        port: Int = 22,
        username: String = "",
        credentialID: String? = nil,
        authMethod: AuthMethod = .automatic,
        identityFile: String = "",
        connectTimeout: Int = 10,
        keepaliveInterval: Int = 30,
        startupDirectory: String = "",
        terminalType: String = "",
        x11Forwarding: X11Forwarding = .off,
        addressFamily: SSHAddressFamily = .automatic,
        sftpEnabled: Bool = true,
        rdpAudioEnabled: Bool = false,
        systemIcon: SSHSystemIcon = .default,
        favorite: Bool = false,
        notes: String = "",
        hostKeyAlgorithm: String = "",
        hostKeyFingerprint: String = "",
        serial: SerialConfig = .default,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.group = group
        self.tags = tags
        self.protocolKind = protocolKind
        self.address = address
        self.port = port
        self.username = username
        self.credentialID = credentialID
        self.authMethod = authMethod
        self.identityFile = identityFile
        self.connectTimeout = connectTimeout
        self.keepaliveInterval = keepaliveInterval
        self.startupDirectory = startupDirectory
        self.terminalType = terminalType
        self.x11Forwarding = x11Forwarding
        self.addressFamily = addressFamily
        self.sftpEnabled = sftpEnabled
        self.rdpAudioEnabled = rdpAudioEnabled
        self.systemIcon = systemIcon
        self.favorite = favorite
        self.notes = notes
        self.hostKeyAlgorithm = hostKeyAlgorithm
        self.hostKeyFingerprint = hostKeyFingerprint
        self.serial = serial
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// 逐字段解码，为新增的可选功能保留旧配置兼容。
    ///
    /// 合成的解码器把缺键当成整条记录损坏，而整份 hosts.json 是一起判废的：
    /// 老文件里没有这一键，用合成解码就等于升级一次、主机列表清零一次。
    /// 其余字段的严格程度和合成解码器保持一致，不放宽。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        group = try container.decode(String.self, forKey: .group)
        tags = try container.decode([String].self, forKey: .tags)
        protocolKind = try container.decode(ConnectionProtocol.self, forKey: .protocolKind)
        address = try container.decode(String.self, forKey: .address)
        port = try container.decode(Int.self, forKey: .port)
        username = try container.decode(String.self, forKey: .username)
        credentialID = try container.decodeIfPresent(String.self, forKey: .credentialID)
        authMethod = try container.decode(AuthMethod.self, forKey: .authMethod)
        identityFile = try container.decode(String.self, forKey: .identityFile)
        connectTimeout = try container.decode(Int.self, forKey: .connectTimeout)
        keepaliveInterval = try container.decode(Int.self, forKey: .keepaliveInterval)
        startupDirectory = try container.decode(String.self, forKey: .startupDirectory)
        terminalType = try container.decode(String.self, forKey: .terminalType)
        x11Forwarding = try container.decodeIfPresent(X11Forwarding.self, forKey: .x11Forwarding) ?? .off
        addressFamily = try container.decodeIfPresent(SSHAddressFamily.self, forKey: .addressFamily) ?? .automatic
        sftpEnabled = try container.decodeIfPresent(Bool.self, forKey: .sftpEnabled) ?? true
        rdpAudioEnabled = try container.decodeIfPresent(Bool.self, forKey: .rdpAudioEnabled) ?? false
        systemIcon = try container.decodeIfPresent(SSHSystemIcon.self, forKey: .systemIcon) ?? .default
        favorite = try container.decode(Bool.self, forKey: .favorite)
        notes = try container.decode(String.self, forKey: .notes)
        hostKeyAlgorithm = try container.decode(String.self, forKey: .hostKeyAlgorithm)
        hostKeyFingerprint = try container.decode(String.self, forKey: .hostKeyFingerprint)
        serial = try container.decode(SerialConfig.self, forKey: .serial)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }

    public static func newSSH(name: String, address: String, username: String) -> HostProfile {
        var host = HostProfile(name: name, address: address, username: username)
        host.port = 22
        return host
    }

    /// 侧栏展示用的 “地址:端口”、串口设备与速率。
    public var subtitle: String {
        switch protocolKind {
        case .ssh, .telnet, .vnc, .rdp: return "\(address):\(port)"
        case .serial: return serial.device.isEmpty ? L10n.tr(.hostSerialNotSelected) : "\(serial.device) · \(serial.baudRate) baud"
        }
    }

    public var displayName: String {
        name.isEmpty ? subtitle : name
    }

    /// 组名留空时归入 “未分组”，与 webterm 的分组行为一致。
    public var groupName: String {
        group.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? L10n.tr(.hostGroupUngrouped) : group.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func normalized() -> HostProfile {
        var copy = self
        copy.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.identityFile = (identityFile as NSString).expandingTildeInPath
        copy.startupDirectory = (startupDirectory as NSString).expandingTildeInPath
        copy.tags = tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        copy.serial.device = serial.device.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.terminalType = TerminalTypes.sanitized(terminalType)
        // Telnet/串口没有 ssh 可以转发，档位留着只会让人以为窗口会出来。
        if copy.protocolKind != .ssh {
            copy.x11Forwarding = .off
            copy.addressFamily = .automatic
            copy.systemIcon = .default
        }
        if copy.port == 22, copy.protocolKind == .telnet { copy.port = 23 }
        if copy.port == 22, copy.protocolKind == .vnc { copy.port = 5900 }
        if copy.port == 22, copy.protocolKind == .rdp { copy.port = 3389 }
        if copy.port <= 0 || copy.port > 65535 { copy.port = copy.protocolKind.defaultPort ?? 22 }
        copy.connectTimeout = max(1, min(300, copy.connectTimeout))
        copy.keepaliveInterval = max(0, min(600, copy.keepaliveInterval))
        copy.updatedAt = Date()
        return copy
    }

    public enum ValidationError: LocalizedError, Equatable {
        case nameRequired
        case addressRequired
        case rdpDependencyMissing
        case x11DependencyMissing
        case serialDeviceRequired
        case serialDevicePathInvalid
        case serialBaudOutOfRange
        case serialDataBitsOutOfRange
        case serialStopBitsInvalid

        public var errorDescription: String? {
            switch self {
            case .nameRequired: return L10n.tr(.hostValNameRequired)
            case .addressRequired: return L10n.tr(.hostValAddressRequired)
            case .rdpDependencyMissing: return L10n.tr(.rdpDependencyMissing, FreeRDPAvailability.installCommand)
            case .x11DependencyMissing: return L10n.tr(.x11DependencyMissing, X11Availability.installCommand)
            case .serialDeviceRequired: return L10n.tr(.hostValSerialDeviceRequired)
            case .serialDevicePathInvalid: return L10n.tr(.hostValSerialDevicePathInvalid)
            case .serialBaudOutOfRange: return L10n.tr(.hostValSerialBaudOutOfRange, SerialConfig.minimumBaudRate, SerialConfig.maximumBaudRate)
            case .serialDataBitsOutOfRange: return L10n.tr(.hostValSerialDataBitsOutOfRange)
            case .serialStopBitsInvalid: return L10n.tr(.hostValSerialStopBitsInvalid)
            }
        }
    }

    public func validate() throws {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw ValidationError.nameRequired }
        switch protocolKind {
        case .ssh:
            if address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw ValidationError.addressRequired }
            if x11Forwarding != .off && !X11Availability.isInstalled { throw ValidationError.x11DependencyMissing }
        case .telnet, .vnc:
            if address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw ValidationError.addressRequired }
        case .rdp:
            if !FreeRDPAvailability.isInstalled { throw ValidationError.rdpDependencyMissing }
            if address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw ValidationError.addressRequired }
        case .serial:
            if serial.device.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw ValidationError.serialDeviceRequired }
            // 形状先于范围：配置里的字符串最终会进 open()，放过穿越路径就等于
            // 把普通文件当终端读写。
            if !SerialDevices.isAcceptablePath(serial.device) { throw ValidationError.serialDevicePathInvalid }
            if !(SerialConfig.minimumBaudRate...SerialConfig.maximumBaudRate).contains(serial.baudRate) { throw ValidationError.serialBaudOutOfRange }
            if !SerialConfig.supportedDataBits.contains(serial.dataBits) { throw ValidationError.serialDataBitsOutOfRange }
            if !SerialConfig.supportedStopBits.contains(serial.stopBits) { throw ValidationError.serialStopBitsInvalid }
        }
    }
}

public enum HostSorting {
    /// 侧栏顺序：收藏优先，其次按组名与显示名（中文按拼音局部排序）。
    public static func sidebarOrder(_ hosts: [HostProfile]) -> [HostProfile] {
        hosts.sorted { left, right in
            if left.favorite != right.favorite { return left.favorite }
            if left.groupName != right.groupName { return left.groupName.localizedStandardCompare(right.groupName) == .orderedAscending }
            return left.displayName.localizedStandardCompare(right.displayName) == .orderedAscending
        }
    }

    public static func groups(_ hosts: [HostProfile]) -> [(name: String, hosts: [HostProfile])] {
        Dictionary(grouping: hosts, by: { $0.groupName })
            .map { (name: $0.key, hosts: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// 主机表单的分组下拉：列出已有分组名，去重后按中文顺序排列。
    /// 空串代表“未分组”，不作为可选项。
    public static func groupNames(_ hosts: [HostProfile]) -> [String] {
        var seen = Set<String>()
        return hosts
            .map { $0.group.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}
