import AppKit
import MioTermCore

/// 主机配置表单。口令字段留空表示“不修改已保存的值”，避免每次编辑都要重打密码；
/// 机密只进 Keychain，JSON 配置里不落任何口令。
@MainActor
final class HostFormWindowController: NSWindowController, NSWindowDelegate {
    var onDidClose: (() -> Void)?
    var onManageCredentials: (() -> Void)?
    private let original: HostProfile
    private let environment: AppEnvironment
    private var credentialsObserver: NSObjectProtocol?

    private let nameField = NSTextField()
    /// 分组既可从已有分组里挑，也可直接输入新名字。
    private let groupField = NSComboBox()
    private let tagsField = NSTextField()
    private let protocolPopup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 160, height: 24))
    private let addressField = NSTextField()
    private let portField = NSTextField()
    private let credentialPopup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 250, height: 24))
    private let credentialStack = NSStackView()
    private let usernameField = NSTextField()
    private let authPopup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
    private let identityField = NSTextField()
    private let secretField = NSSecureTextField()
    private let clearSecretCheckbox = NSButton(checkboxWithTitle: L10n.tr(.hostFormClearSecret), target: nil, action: nil)
    private let saveToCredentialButton = NSButton()
    private let secretActionsStack = NSStackView()
    private let timeoutField = NSTextField()
    private let keepaliveField = NSTextField()
    private let startupDirectoryField = NSTextField()
    /// 终端类型可从常用 TERM 里挑，也能直接输入；留空表示跟随设置里的默认值。
    private let terminalTypeField = NSComboBox()
    private let addressFamilyPopup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
    /// X11 转发：远端跑图形程序，窗口由本机 XQuartz 显示。
    private let x11Popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
    private let systemIconPopup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
    private let sftpCheckbox = NSButton(checkboxWithTitle: L10n.tr(.hostFormSFTPCheckbox), target: nil, action: nil)
    private let rdpAudioCheckbox = NSButton(checkboxWithTitle: "启用远程音频", target: nil, action: nil)
    private let favoriteCheckbox = NSButton(checkboxWithTitle: L10n.tr(.hostFormFavorite), target: nil, action: nil)
    private let notesView = NSTextView()
    private let fingerprintLabel = NSTextField(labelWithString: "")

    // 串口参数：整块面板作为一行插进主表单，非串口协议时整行隐藏。
    private let devicePopup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 250, height: 24))
    private let baudField = NSTextField()
    private let dataBitsPopup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 60, height: 24))
    private let parityPopup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 110, height: 24))
    private let stopBitsPopup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 60, height: 24))
    private let lineEndingPopup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 90, height: 24))
    private let echoCheckbox = NSButton(checkboxWithTitle: L10n.tr(.hostFormLocalEcho), target: nil, action: nil)
    private let dtrCheckbox = NSButton(checkboxWithTitle: L10n.tr(.hostFormRaiseDTR), target: nil, action: nil)
    private let rtsCheckbox = NSButton(checkboxWithTitle: L10n.tr(.hostFormRaiseRTS), target: nil, action: nil)
    private let serialHintLabel = NSTextField(wrappingLabelWithString: "")
    private let rdpDependencyLabel = NSTextField(wrappingLabelWithString: L10n.tr(.rdpMissingDependencyHint))
    private let x11DependencyLabel = NSTextField(wrappingLabelWithString: L10n.tr(.x11MissingDependencyHint))
    private var saveButton = NSButton()
    private var serialPanel = NSGridView()
    private let identityStack = NSStackView()

    /// 下拉框选项顺序即对应枚举/常量的顺序，读取时按索引反查。
    private static let formDataBits = SerialConfig.supportedDataBits
    private static let formStopBits = SerialConfig.supportedStopBits

    private var grid = NSGridView()

    private var selectedCredentialID: String? {
        credentialPopup.selectedItem?.representedObject as? String
    }

    private var selectedMethod: AuthMethod {
        AuthMethod.allCases[min(max(authPopup.indexOfSelectedItem, 0), AuthMethod.allCases.count - 1)]
    }

    /// 下拉框的顺序就是 ConnectionProtocol.allCases 的顺序。
    /// 协议下拉框的选项顺序，与 buildContents 里的填充顺序一致。
    private static let formProtocols: [ConnectionProtocol] = ConnectionProtocol.allCases

    private var selectedProtocol: ConnectionProtocol {
        Self.formProtocols[min(max(protocolPopup.indexOfSelectedItem, 0), Self.formProtocols.count - 1)]
    }

    private func selected<T>(_ popup: NSPopUpButton, _ values: [T]) -> T {
        values[min(max(popup.indexOfSelectedItem, 0), values.count - 1)]
    }

    private var selectedDataBits: Int { selected(dataBitsPopup, Self.formDataBits) }
    private var selectedStopBits: String { selected(stopBitsPopup, Self.formStopBits) }
    private var selectedParity: Parity { selected(parityPopup, Parity.allCases) }
    private var selectedLineEnding: LineEnding { selected(lineEndingPopup, LineEnding.allCases) }
    private var selectedAddressFamily: SSHAddressFamily { selected(addressFamilyPopup, SSHAddressFamily.allCases) }
    private var selectedX11Forwarding: X11Forwarding { selected(x11Popup, X11Forwarding.allCases) }
    private var selectedSystemIcon: SSHSystemIcon { selected(systemIconPopup, SSHSystemIcon.allCases) }

    init(host: HostProfile, environment: AppEnvironment) {
        self.original = host
        self.environment = environment
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 650),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = host.name.isEmpty ? L10n.tr(.hostFormNewTitle) : L10n.tr(.hostFormEditHostTitle, host.name)
        super.init(window: window)
        window.delegate = self
        buildContents()
        load(from: host)
        window.center()
        credentialsObserver = NotificationCenter.default.addObserver(
            forName: .mioTermCredentialsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.reloadCredentialPopup(selecting: self.selectedCredentialID)
                self.updateRowVisibility()
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("不使用 xib") }

    deinit {
        if let credentialsObserver {
            NotificationCenter.default.removeObserver(credentialsObserver)
        }
    }

    func show(relativeTo anchorWindow: NSWindow?) {
        window?.positionCentered(relativeTo: anchorWindow)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    private func buildContents() {
        guard let window else { return }

        protocolPopup.addItems(withTitles: Self.formProtocols.map { $0.displayName })
        protocolPopup.target = self
        protocolPopup.action = #selector(protocolChanged(_:))

        authPopup.addItems(withTitles: AuthMethod.allCases.map { $0.displayName })
        authPopup.target = self
        authPopup.action = #selector(authChanged(_:))

        clearSecretCheckbox.target = self
        clearSecretCheckbox.action = #selector(clearSecretChanged(_:))

        addressFamilyPopup.autoenablesItems = false
        addressFamilyPopup.addItems(withTitles: SSHAddressFamily.allCases.map { $0.displayName })
        addressFamilyPopup.toolTip = "双栈域名同时存在 IPv4/IPv6 记录时，可强制使用 -4 或 -6。"
        x11Popup.autoenablesItems = false
        x11Popup.addItems(withTitles: X11Forwarding.allCases.map { $0.displayName })
        for iconKind in SSHSystemIcon.allCases {
            systemIconPopup.addItem(withTitle: iconKind.displayName)
            systemIconPopup.lastItem?.image = Theme.iconImage(for: iconKind)
        }
        x11Popup.toolTip = """
        远端运行图形程序、窗口显示在本机。需要本机装有 XQuartz 并在运行，\
        且远端 sshd 开了 X11Forwarding、装了 xauth。文件面板的 SFTP 通道不受这一档影响。
        """

        portField.placeholderString = "22"
        timeoutField.placeholderString = "10"
        keepaliveField.placeholderString = "30"
        terminalTypeField.addItems(withObjectValues: TerminalTypes.options)
        terminalTypeField.numberOfVisibleItems = 8
        terminalTypeField.placeholderString = L10n.tr(.hostFormDefaultTermPlaceholder, environment.settings.settings.terminalType)
        addressField.placeholderString = L10n.tr(.hostFormAddressPlaceholder)
        usernameField.placeholderString = NSUserName()
        startupDirectoryField.placeholderString = "/var/log"
        tagsField.placeholderString = L10n.tr(.hostFormTagsPlaceholder)
        secretField.placeholderString = L10n.tr(.hostFormSecretUnsaved)
        groupField.removeAllItems()
        groupField.addItems(withObjectValues: HostSorting.groupNames(environment.hosts.hosts))
        groupField.numberOfVisibleItems = 8
        groupField.placeholderString = L10n.tr(.hostFormGroupPlaceholder)

        let pickButton = NSButton(title: L10n.tr(.hostFormPickButton), target: self, action: #selector(pickIdentity(_:)))
        pickButton.bezelStyle = .rounded
        identityStack.addArrangedSubview(identityField)
        identityStack.addArrangedSubview(pickButton)
        identityStack.orientation = .horizontal
        identityStack.spacing = 6

        credentialPopup.target = self
        credentialPopup.action = #selector(credentialChanged(_:))
        let manageCredButton = NSButton(title: "管理…", target: self, action: #selector(manageCredentialsTapped(_:)))
        manageCredButton.bezelStyle = .rounded
        manageCredButton.controlSize = .small
        credentialStack.addArrangedSubview(credentialPopup)
        credentialStack.addArrangedSubview(manageCredButton)
        credentialStack.orientation = .horizontal
        credentialStack.spacing = 6

        saveToCredentialButton.title = "存入凭据库…"
        saveToCredentialButton.bezelStyle = .rounded
        saveToCredentialButton.controlSize = .small
        saveToCredentialButton.target = self
        saveToCredentialButton.action = #selector(saveToCredentialVault(_:))
        secretActionsStack.addArrangedSubview(clearSecretCheckbox)
        secretActionsStack.addArrangedSubview(NSView())
        secretActionsStack.addArrangedSubview(saveToCredentialButton)
        secretActionsStack.orientation = .horizontal
        secretActionsStack.spacing = 8

        notesView.isRichText = false
        notesView.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        notesView.isVerticallyResizable = true
        notesView.textContainer?.widthTracksTextView = true
        let notesScroll = NSScrollView()
        notesScroll.documentView = notesView
        notesScroll.hasVerticalScroller = true
        notesScroll.borderType = .bezelBorder
        notesScroll.heightAnchor.constraint(equalToConstant: 76).isActive = true

        saveButton = NSButton(title: L10n.tr(.commonSave), target: self, action: #selector(save(_:)))
        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = "\r"
        rdpDependencyLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        rdpDependencyLabel.textColor = .systemRed
        rdpDependencyLabel.widthAnchor.constraint(equalToConstant: 330).isActive = true
        x11DependencyLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        x11DependencyLabel.textColor = .systemRed
        x11DependencyLabel.widthAnchor.constraint(equalToConstant: 330).isActive = true
        let cancelButton = NSButton(title: L10n.tr(.commonCancel), target: self, action: #selector(cancel(_:)))
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        let buttons = NSStackView(views: [NSView(), saveButton, cancelButton])
        buttons.orientation = .horizontal
        buttons.spacing = 10

        serialPanel = buildSerialPanel()

        grid = NSGridView(views: [
            [label(L10n.tr(.hostFormName)), nameField],
            [label(L10n.tr(.hostFormGroup)), groupField],
            [label(L10n.tr(.hostFormTags)), tagsField],
            [label(L10n.tr(.hostFormProtocol)), protocolPopup],
            [NSView(), rdpDependencyLabel],
            [NSView(), serialPanel],
            [label(L10n.tr(.hostFormAddress)), addressField],
            [label(L10n.tr(.hostFormPort)), portField],
            [label("凭据库"), credentialStack],
            [label(L10n.tr(.hostFormUsername)), usernameField],
            [label(L10n.tr(.hostFormAuthMethod)), authPopup],
            [label(L10n.tr(.hostFormIdentityFile)), identityStack],
            [label(L10n.tr(.hostFormSecret)), secretField],
            [NSView(), secretActionsStack],
            [label(L10n.tr(.hostFormTimeout)), timeoutField],
            [label(L10n.tr(.hostFormKeepalive)), keepaliveField],
            [label(L10n.tr(.hostFormStartupDir)), startupDirectoryField],
            [label(L10n.tr(.hostFormTerminalType)), terminalTypeField],
            [label(L10n.tr(.hostFormAddressFamily)), addressFamilyPopup],
            [label(L10n.tr(.hostFormX11)), x11Popup],
            [NSView(), x11DependencyLabel],
            [label(L10n.tr(.hostFormSystemIcon)), systemIconPopup],
            [NSView(), sftpCheckbox],
            [NSView(), rdpAudioCheckbox],
            [NSView(), favoriteCheckbox],
            [label(L10n.tr(.hostFormNotes)), notesScroll],
            [label(L10n.tr(.hostFormFingerprint)), fingerprintLabel],
            [NSView(), buttons],
        ])
        grid.rowSpacing = 8
        grid.columnSpacing = 10
        grid.column(at: 0).xPlacement = .trailing
        for field in [nameField, groupField, tagsField, addressField, startupDirectoryField, terminalTypeField, secretField] {
            field.widthAnchor.constraint(equalToConstant: 330).isActive = true
        }
        credentialPopup.widthAnchor.constraint(equalToConstant: 266).isActive = true
        identityField.widthAnchor.constraint(equalToConstant: 280).isActive = true

        let container = NSView()
        grid.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            grid.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            grid.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            grid.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -20),
        ])
        window.contentView = container
    }

    private func label(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.alignment = .right
        return field
    }

    /// 串口参数只在协议为串口时显示，整块塞进一行便于统一隐藏。
    private func buildSerialPanel() -> NSGridView {
        let refreshButton = NSButton(title: L10n.tr(.commonRefresh), target: self, action: #selector(refreshSerialDevices(_:)))
        refreshButton.bezelStyle = .rounded
        let deviceStack = NSStackView(views: [devicePopup, refreshButton])
        deviceStack.orientation = .horizontal
        deviceStack.spacing = 6

        dataBitsPopup.addItems(withTitles: Self.formDataBits.map(String.init))
        parityPopup.addItems(withTitles: Parity.allCases.map { $0.displayName })
        stopBitsPopup.addItems(withTitles: Self.formStopBits)
        lineEndingPopup.addItems(withTitles: LineEnding.allCases.map { $0.rawValue })
        devicePopup.widthAnchor.constraint(equalToConstant: 250).isActive = true

        baudField.placeholderString = "115200"
        baudField.alignment = .right
        baudField.widthAnchor.constraint(equalToConstant: 76).isActive = true

        // 帧格式三个下拉并排：拆成三行会让面板比主表单还长。
        // 下拉框不写死宽度，让它们按最长条目自撑——校验位带中文说明，压窄了会截断。
        let frameStack = NSStackView(views: [
            label(L10n.tr(.hostFormDataBits)), dataBitsPopup, label(L10n.tr(.hostFormParity)), parityPopup, label(L10n.tr(.hostFormStopBits)), stopBitsPopup,
        ])
        frameStack.orientation = .horizontal
        frameStack.spacing = 4

        let inputStack = NSStackView(views: [lineEndingPopup, echoCheckbox])
        inputStack.orientation = .horizontal
        inputStack.spacing = 10
        let modemStack = NSStackView(views: [dtrCheckbox, rtsCheckbox])
        modemStack.orientation = .horizontal
        modemStack.spacing = 10

        serialHintLabel.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        serialHintLabel.textColor = .secondaryLabelColor
        serialHintLabel.widthAnchor.constraint(equalToConstant: 380).isActive = true

        let panel = NSGridView(views: [
            [label(L10n.tr(.hostFormDevice)), deviceStack],
            [label(L10n.tr(.hostFormBaudRate)), baudField],
            [label(L10n.tr(.hostFormFrameFormat)), frameStack],
            [label(L10n.tr(.hostFormLineEnding)), inputStack],
            [label(L10n.tr(.hostFormControlLines)), modemStack],
            [NSView(), serialHintLabel],
        ])
        panel.rowSpacing = 6
        panel.columnSpacing = 8
        panel.column(at: 0).xPlacement = .trailing
        return panel
    }

    private static var serialHintNormal: String { L10n.tr(.hostFormSerialHintNormal) }
    private static var serialHintEmpty: String { L10n.tr(.hostFormSerialHintEmpty) }

    /// 刷新设备列表。编辑既有主机时把已保存的设备也留在列表里：
    /// 适配器临时不在（比如换了 USB 口）也不能悄悄改掉用户的配置。
    private func reloadSerialDevices(keeping current: String) {
        let found = SerialDevices.discover()
        var devices = found
        if !current.isEmpty, !devices.contains(current) { devices.append(current) }
        devicePopup.removeAllItems()
        devicePopup.addItems(withTitles: devices)
        if !current.isEmpty { devicePopup.selectItem(withTitle: current) }
        serialHintLabel.stringValue = found.isEmpty ? Self.serialHintEmpty : Self.serialHintNormal
        serialHintLabel.textColor = found.isEmpty ? .systemRed : .secondaryLabelColor
    }

    @objc private func refreshSerialDevices(_ sender: NSButton) {
        reloadSerialDevices(keeping: devicePopup.titleOfSelectedItem ?? "")
    }

    private func load(from host: HostProfile) {
        nameField.stringValue = host.name
        groupField.stringValue = host.group
        tagsField.stringValue = host.tags.joined(separator: ", ")
        protocolPopup.selectItem(at: Self.formProtocols.firstIndex(of: host.protocolKind) ?? 0)
        addressField.stringValue = host.address
        portField.stringValue = "\(host.port)"
        reloadCredentialPopup(selecting: host.credentialID)
        usernameField.stringValue = host.username
        authPopup.selectItem(at: AuthMethod.allCases.firstIndex(of: host.authMethod) ?? 0)
        identityField.stringValue = host.identityFile
        startupDirectoryField.stringValue = host.startupDirectory
        terminalTypeField.stringValue = host.terminalType
        addressFamilyPopup.selectItem(at: SSHAddressFamily.allCases.firstIndex(of: host.addressFamily) ?? 0)
        x11Popup.selectItem(at: X11Forwarding.allCases.firstIndex(of: host.x11Forwarding) ?? 0)
        systemIconPopup.selectItem(at: SSHSystemIcon.allCases.firstIndex(of: host.systemIcon) ?? 0)
        timeoutField.stringValue = "\(host.connectTimeout)"
        keepaliveField.stringValue = "\(host.keepaliveInterval)"
        notesView.string = host.notes
        sftpCheckbox.state = host.sftpEnabled ? .on : .off
        sftpCheckbox.toolTip = L10n.tr(.hostFormSFTPTooltip)
        rdpAudioCheckbox.state = host.rdpAudioEnabled ? .on : .off
        rdpAudioCheckbox.toolTip = "开启后将 Windows 远端声音转发到本机播放；关闭可节省内存与后台线程。"
        favoriteCheckbox.state = host.favorite ? .on : .off
        fingerprintLabel.stringValue = host.hostKeyFingerprint.isEmpty
            ? L10n.tr(.hostFormFingerprintUnconfirmed)
            : "\(host.hostKeyAlgorithm) · \(host.hostKeyFingerprint)"
        dataBitsPopup.selectItem(at: Self.formDataBits.firstIndex(of: host.serial.dataBits) ?? 0)
        stopBitsPopup.selectItem(at: Self.formStopBits.firstIndex(of: host.serial.stopBits) ?? 0)
        parityPopup.selectItem(at: Parity.allCases.firstIndex(of: host.serial.parity) ?? 0)
        lineEndingPopup.selectItem(at: LineEnding.allCases.firstIndex(of: host.serial.lineEnding) ?? 0)
        baudField.stringValue = "\(host.serial.baudRate)"
        echoCheckbox.state = host.serial.localEcho ? .on : .off
        dtrCheckbox.state = host.serial.dtr ? .on : .off
        rtsCheckbox.state = host.serial.rts ? .on : .off
        reloadSerialDevices(keeping: host.serial.device)
        if secretExists(host) {
            secretField.placeholderString = L10n.tr(.hostFormSecretSaved)
        }
        updateRowVisibility()
    }

    private func secretExists(_ host: HostProfile) -> Bool {
        guard let kind = credentialKind(for: host) else { return false }
        return environment.vault.hasSecret(hostID: host.id, kind: kind)
    }

    /// 自动模式交给 ssh 自己处理，没有需要托管的口令字段。
    private func credentialKind(for host: HostProfile) -> KeychainVault.CredentialKind? {
        if host.protocolKind == .vnc || host.protocolKind == .rdp { return .password }
        guard host.protocolKind == .ssh else { return nil }
        switch host.authMethod {
        case .automatic: return nil
        case .password: return .password
        case .privateKey: return .passphrase
        }
    }

    @objc private func authChanged(_ sender: NSPopUpButton) { updateRowVisibility() }

    private func reloadCredentialPopup(selecting credentialID: String?) {
        credentialPopup.removeAllItems()
        let manual = NSMenuItem(title: "手动输入（不使用凭据库）", action: nil, keyEquivalent: "")
        manual.representedObject = nil
        credentialPopup.menu?.addItem(manual)
        let list = environment.credentials.credentials
        if !list.isEmpty {
            credentialPopup.menu?.addItem(.separator())
            for cred in list {
                let item = NSMenuItem(title: cred.menuTitle, action: nil, keyEquivalent: "")
                item.representedObject = cred.id
                credentialPopup.menu?.addItem(item)
            }
        }
        if let credentialID,
           let match = credentialPopup.itemArray.first(where: { ($0.representedObject as? String) == credentialID }) {
            credentialPopup.select(match)
        } else {
            credentialPopup.selectItem(at: 0)
        }
    }

    @objc private func credentialChanged(_ sender: NSPopUpButton) {
        if let credID = selectedCredentialID,
           let cred = environment.credentials.credential(id: credID) {
            if !cred.username.isEmpty {
                usernameField.stringValue = cred.username
            }
            if selectedProtocol == .ssh && selectedMethod == .automatic {
                if let idx = AuthMethod.allCases.firstIndex(of: .password) {
                    authPopup.selectItem(at: idx)
                }
            }
        }
        updateRowVisibility()
    }

    @objc private func manageCredentialsTapped(_ sender: Any?) {
        onManageCredentials?()
    }

    @objc private func saveToCredentialVault(_ sender: Any?) {
        let username = usernameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        var password = secretField.stringValue
        if password.isEmpty, let kind = credentialKind(for: original) {
            password = (try? environment.vault.secret(hostID: original.id, kind: kind)) ?? ""
        }
        guard !username.isEmpty || !password.isEmpty else {
            AlertPresenter.notify(title: "无法存入凭据库", message: "请先填写用户名或密码。", in: window)
            return
        }
        let alert = NSAlert()
        alert.messageText = "保存到凭据库"
        alert.informativeText = "为这组用户名与密码命名，保存后当前主机将自动关联该凭据："
        alert.alertStyle = .informational
        alert.addButton(withTitle: L10n.tr(.commonSave))
        alert.addButton(withTitle: L10n.tr(.commonCancel))
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        let suggestedName = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        input.stringValue = suggestedName.isEmpty ? username : suggestedName
        input.placeholderString = "例如：生产环境 root / Windows 运维账号"
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let credName = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = CredentialProfile(name: credName.isEmpty ? username : credName, username: username)
        do {
            let saved = try environment.credentials.save(profile)
            if !password.isEmpty {
                try environment.vault.setSecret(password, hostID: saved.vaultKey, kind: .password)
            }
            reloadCredentialPopup(selecting: saved.id)
            secretField.stringValue = ""
            updateRowVisibility()
        } catch {
            AlertPresenter.fail(title: "保存到凭据库失败", message: error.localizedDescription, in: window)
        }
    }

    @objc private func protocolChanged(_ sender: NSPopUpButton) {
        // 端口默认值跟着协议走：留着默认端口去连其他协议一定失败，用户不必自己想到。
        let entered = Int(portField.stringValue) ?? 0
        if entered == 0 || entered == 22 || entered == 23 || entered == 5900 || entered == 3389 {
            portField.stringValue = selectedProtocol.defaultPort.map(String.init) ?? ""
        }
        updateRowVisibility()
    }

    @objc private func clearSecretChanged(_ sender: NSButton) {
        secretField.isEnabled = sender.state != .on
        if sender.state == .on { secretField.stringValue = "" }
    }

    // 行按视图查，不按索引：串口面板插进主表单后，硬编码的行号一错就是整片。
    private func updateRowVisibility() {
        let isSerial = selectedProtocol == .serial
        let isSSH = selectedProtocol == .ssh
        let isVNC = selectedProtocol == .vnc
        let isRDP = selectedProtocol == .rdp
        let rdpReady = FreeRDPAvailability.isInstalled
        let x11Ready = X11Availability.isInstalled

        setRowHidden(rdpDependencyLabel, hidden: !isRDP || rdpReady)
        saveButton.isEnabled = !(isRDP && !rdpReady)

        for (index, mode) in X11Forwarding.allCases.enumerated() {
            x11Popup.item(at: index)?.isEnabled = x11Ready || mode == .off
        }
        if !x11Ready && selectedX11Forwarding != .off {
            x11Popup.selectItem(at: 0)
        }
        setRowHidden(x11DependencyLabel, hidden: !isSSH || x11Ready)

        setRowHidden(serialPanel, hidden: !isSerial)
        setRowHidden(addressField, hidden: isSerial)
        setRowHidden(portField, hidden: isSerial)
        setRowHidden(timeoutField, hidden: isSerial)
        setRowHidden(terminalTypeField, hidden: isSerial || isVNC || isRDP)
        let supportsCredentialVault = isSSH || isRDP || isVNC
        setRowHidden(credentialStack, hidden: !supportsCredentialVault)
        setRowHidden(usernameField, hidden: !isSSH && !isRDP)
        setRowHidden(authPopup, hidden: !isSSH)
        setRowHidden(keepaliveField, hidden: !isSSH)
        setRowHidden(startupDirectoryField, hidden: !isSSH)
        setRowHidden(addressFamilyPopup, hidden: !isSSH)
        setRowHidden(x11Popup, hidden: !isSSH)
        setRowHidden(systemIconPopup, hidden: !isSSH)
        setRowHidden(sftpCheckbox, hidden: !isSSH)
        setRowHidden(rdpAudioCheckbox, hidden: !isRDP)
        setRowHidden(fingerprintLabel, hidden: !isSSH)

        let method = selectedMethod
        let boundCredential = supportsCredentialVault ? selectedCredentialID.flatMap { environment.credentials.credential(id: $0) } : nil
        setRowHidden(identityStack, hidden: !isSSH || method == .password)
        let showsSecret = (isSSH && method != .automatic) || isVNC || isRDP
        setRowHidden(secretField, hidden: !showsSecret)
        setRowHidden(secretActionsStack, hidden: !showsSecret || boundCredential != nil)
        if let boundCredential {
            if !boundCredential.username.isEmpty {
                usernameField.stringValue = boundCredential.username
            }
            usernameField.isEnabled = false
            clearSecretCheckbox.state = .off
            clearSecretCheckbox.isEnabled = false
            secretField.isEnabled = false
            secretField.stringValue = ""
            secretField.placeholderString = "使用凭据库「\(boundCredential.displayName)」中的密码（自动同步）"
        } else {
            usernameField.isEnabled = true
            clearSecretCheckbox.isEnabled = showsSecret
            if !showsSecret { clearSecretCheckbox.state = .off }
            secretField.isEnabled = clearSecretCheckbox.state != .on
            secretField.placeholderString = secretExists(original) ? L10n.tr(.hostFormSecretSaved) : ""
        }
        portField.placeholderString = selectedProtocol.defaultPort.map(String.init) ?? "22"
    }

    private func setRowHidden(_ view: NSView, hidden: Bool) {
        guard let row = grid.cell(for: view)?.row else { return }
        row.isHidden = hidden
    }

    @objc private func pickIdentity(_ sender: NSButton) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        panel.message = L10n.tr(.hostFormPickKeyMessage)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        identityField.stringValue = url.path
    }

    @objc private func save(_ sender: NSButton) {
        var host = original
        host.name = nameField.stringValue
        host.group = groupField.stringValue
        host.tags = tagsField.stringValue
            .split(whereSeparator: { $0 == "," || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
        host.protocolKind = selectedProtocol
        host.address = addressField.stringValue
        host.port = Int(portField.stringValue) ?? (selectedProtocol.defaultPort ?? 22)
        let supportsCredVault = selectedProtocol == .ssh || selectedProtocol == .rdp || selectedProtocol == .vnc
        host.credentialID = supportsCredVault ? selectedCredentialID : nil
        if let credID = host.credentialID, let cred = environment.credentials.credential(id: credID), !cred.username.isEmpty {
            host.username = cred.username
        } else {
            host.username = usernameField.stringValue
        }
        host.authMethod = selectedMethod
        host.identityFile = identityField.stringValue
        host.connectTimeout = Int(timeoutField.stringValue) ?? environment.settings.settings.defaultConnectTimeout
        host.keepaliveInterval = Int(keepaliveField.stringValue) ?? environment.settings.settings.defaultKeepaliveInterval
        host.startupDirectory = startupDirectoryField.stringValue
        // 存空串而不是当场填上默认值：这样以后改设置里的默认，未指定的主机会跟着变。
        host.terminalType = TerminalTypes.sanitized(terminalTypeField.stringValue)
        host.addressFamily = selectedAddressFamily
        host.x11Forwarding = selectedX11Forwarding
        host.systemIcon = selectedSystemIcon
        host.sftpEnabled = sftpCheckbox.state == .on
        host.rdpAudioEnabled = rdpAudioCheckbox.state == .on
        host.favorite = favoriteCheckbox.state == .on
        host.notes = notesView.string
        if selectedProtocol == .serial {
            host.serial = SerialConfig(
                device: devicePopup.titleOfSelectedItem ?? "",
                baudRate: Int(baudField.stringValue) ?? 115_200,
                dataBits: selectedDataBits,
                stopBits: selectedStopBits,
                parity: selectedParity,
                lineEnding: selectedLineEnding,
                localEcho: echoCheckbox.state == .on,
                dtr: dtrCheckbox.state == .on,
                rts: rtsCheckbox.state == .on
            )
            // 串口没有地址/端口，留空免得列表副标题混进无意义的 22。
            host.address = ""
        }

        do {
            let saved = try environment.hosts.save(host)
            try storeSecrets(for: saved)
            close()
        } catch {
            AlertPresenter.fail(title: L10n.tr(.hostFormSaveFailedTitle), message: error.localizedDescription, in: window)
        }
    }

    /// 口令写入 Keychain 的时机在配置落盘之后：新建主机的 ID 是那时才定型的，
    /// 先写会留下无人认领的条目。
    private func storeSecrets(for host: HostProfile) throws {
        // 已绑定凭据库时密码统一由凭据库管理，不覆盖主机本地 Keychain 字段。
        guard host.credentialID == nil else { return }
        guard let kind = credentialKind(for: host) else { return }
        if clearSecretCheckbox.state == .on {
            try environment.vault.setSecret(nil, hostID: host.id, kind: kind)
            return
        }
        guard !secretField.stringValue.isEmpty else { return }
        try environment.vault.setSecret(secretField.stringValue, hostID: host.id, kind: kind)
        secretField.stringValue = ""
        secretField.placeholderString = L10n.tr(.hostFormSecretSaved)
    }

    @objc private func cancel(_ sender: NSButton) { close() }

    func windowWillClose(_ notification: Notification) {
        onDidClose?()
    }
}
