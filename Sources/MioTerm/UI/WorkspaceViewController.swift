import AppKit
import MioTermCore

/// 工作区：左侧是主机列表/远端文件树双模面板，右侧是欢迎页或终端标签。
/// 两侧内容都随会话状态切换：没连接时看主机、看欢迎页，进入主机后看文件树、看终端。
/// 所有连接与配置操作的入口都在这里，菜单项与工具栏按钮用 nil target 走响应链命中本控制器。
@MainActor
final class WorkspaceViewController: NSSplitViewController {
    private let environment = AppEnvironment.shared
    private let sessions = SessionTabViewController()
    private let mainArea = ContainerViewController()
    private let sidePanel = SidePanelViewController()
    private let commands = CommandLibraryViewController()
    private var commandPopover: NSPopover?
    /// 右上角命令按钮的位置：菜单或快捷键触发时也贴在它下面弹出。
    private(set) weak var commandAnchorView: NSView?
    private lazy var coordinator = ConnectionCoordinator(environment: environment)

    /// 主机列表相关代码沿用旧名字，实际视图由侧栏面板持有。
    private var sidebar: HostSidebarViewController { sidePanel.hosts }

    private var hostForm: HostFormWindowController?
    private var preferences: PreferencesWindowController?
    private var credentialLibrary: CredentialLibraryWindowController?
    private var detachedVNCWindows: [UUID: VNCWindowController] = [:]
    /// 连接是异步的，同一主机连点两次会开出两个会话，用这个集合去重。
    private var pendingConnects: Set<String> = []
    /// 重连也要去重：指纹确认期间连点会同时拉起两条 ssh。
    private var reconnectingSessions: Set<UUID> = []
    /// 当前是否停在某个终端上：工具栏据此在“主机动作”和“主页”之间切换。
    var onPresentationChange: (((any SessionControlling)?) -> Void)?
    var isShowingDesktopSession: Bool { sessions.hasVisibleDesktopSession }

    func applyFrameOpacity(_ opacity: CGFloat, blur: CGFloat = 0) {
        sidePanel.view.alphaValue = 1.0
        sidePanel.applyBackgroundOpacity(opacity, blur: blur)
        sessions.applyFrameOpacity(opacity, blur: blur)
    }

    /// 侧栏折叠态与分栏宽度都要跨启动保留，对齐 webterm 记住面板布局的行为。
    private static let splitAutosaveName = "MioTermWorkspaceSplit"
    private static let sidebarCollapsedDefault = "MioTerm.sidebarCollapsed"
    private var panelItem: NSSplitViewItem?
    private let sidebarExpandButton = SidebarEdgeExpandButton()
    private var sidebarExpandTopConstraint: NSLayoutConstraint?
    private var sidebarExpandLeadingConstraint: NSLayoutConstraint?
    private var isSidebarExpandVisible = false

    override func viewDidLoad() {
        super.viewDidLoad()
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        // NSSplitView 只认带 identifier 的子视图存宽度，缺了就每次回到默认比例。
        sidePanel.view.identifier = NSUserInterfaceItemIdentifier("mio.sidebar")
        mainArea.view.identifier = NSUserInterfaceItemIdentifier("mio.main")
        splitView.autosaveName = Self.splitAutosaveName

        let panelItem = NSSplitViewItem(viewController: sidePanel)
        panelItem.canCollapse = true
        panelItem.minimumThickness = 180
        panelItem.maximumThickness = 420
        panelItem.preferredThicknessFraction = 0.24
        panelItem.holdingPriority = .init(260)
        addSplitViewItem(panelItem)
        self.panelItem = panelItem
        panelItem.isCollapsed = UserDefaults.standard.bool(forKey: Self.sidebarCollapsedDefault)

        let mainItem = NSSplitViewItem(viewController: mainArea)
        mainItem.minimumThickness = 480
        addSplitViewItem(mainItem)

        sidebar.delegate = self
        sessions.onSessionsChange = { [weak self] controller in
            self?.apply(selected: controller)
        }
        // 标签里的“重新连接”和工作区菜单走同一条路径：原地重连，不换标签。
        sessions.onReconnect = { [weak self] controller in
            self?.reconnect(controller)
        }
        sessions.onSplitHost = { [weak self] host, baseID in
            self?.connect(host: host, beside: baseID)
        }
        sessions.onDetachDesktop = { [weak self] controller, screenPoint in
            self?.presentDetachedDesktop(controller, at: screenPoint)
        }
        // 标签栏与主页都归会话控制器管：没有选中会话时它自己显示欢迎页。
        mainArea.show(sessions)
        installSidebarExpandButton()
        updateSidebarExpandButton()
        NotificationCenter.default.addObserver(
            forName: .mioTermSettingsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updateTitlebar(for: self.contextController)
                self.updateSidebarExpandButton()
            }
        }
    }

    /// viewDidLoad 时视图还没进窗口，折叠态只能等 appear 以后再挂关闭钩子。
    /// ⌘Q 不一定走窗口 close，所以退出通知也听一份。
    private var collapseObserverInstalled = false

    override func viewDidAppear() {
        super.viewDidAppear()
        guard !collapseObserverInstalled, let window = view.window else { return }
        collapseObserverInstalled = true
        // 选择器形式的观察者会在本控制器释放时自动摘掉，不会把窗口吊在通知中心上。
        NotificationCenter.default.addObserver(
            self, selector: #selector(noteSidebarCollapse),
            name: NSWindow.willCloseNotification, object: window
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(noteSidebarCollapse),
            name: NSApplication.willTerminateNotification, object: nil
        )
    }

    @objc private func noteSidebarCollapse() {
        guard let panelItem else { return }
        UserDefaults.standard.set(
            sidebarCollapse.preferredCollapsed(current: panelItem.isCollapsed),
            forKey: Self.sidebarCollapsedDefault
        )
    }

    /// 会话增删与选中变化统一走这里，保证左右两侧的状态一次到位。
    private func apply(selected controller: (any SessionControlling)?) {
        mainArea.show(sessions)
        commands.bind(to: controller)
        if let controller {
            sidePanel.bind(to: controller)
        } else {
            sidePanel.bind(to: nil)
            // 主页就是“欢迎页 + 主机列表”，不再把主机藏在分段控件后面。
            sidePanel.showHosts()
        }
        applySidebarCollapse(for: controller)
        observeContext(of: controller)
        updateSidebarExpandButton()
        onPresentationChange?(controller)
    }

    // MARK: - 侧栏自动收起

    /// 本地 shell、串口、Telnet、VNC 没有文件通道，开启时自动收起侧栏把宽度让给内容。
    private var sidebarCollapse = SidebarAutoCollapse()

    private func applySidebarCollapse(for controller: (any SessionControlling)?) {
        guard let panelItem else { return }
        guard let collapsed = sidebarCollapse.selectionChanged(
            sessionID: controller?.sessionID,
            canBrowseFiles: SidePanelViewController.supportsFiles(controller),
            isCollapsed: panelItem.isCollapsed
        ) else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panelItem.animator().isCollapsed = collapsed
        }
    }

    /// 手动开合就是新的意图，自动收起记下的还原值作废。
    override func toggleSidebar(_ sender: Any?) {
        sidebarCollapse.userToggled()
        if let panelItem {
            let nextCollapsed = !panelItem.isCollapsed
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.22
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panelItem.animator().isCollapsed = nextCollapsed
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.updateSidebarExpandButton(animated: true)
                }
            })
        }
        updateSidebarExpandButton(animated: true)
    }

    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        updateSidebarExpandButton(animated: true)
    }

    private func installSidebarExpandButton() {
        sidebarExpandButton.onTap = { [weak self] in
            self?.expandSidebarTapped(nil)
        }
        sidebarExpandButton.translatesAutoresizingMaskIntoConstraints = false
        sidebarExpandButton.alphaValue = 0
        sidebarExpandButton.isHidden = true
        mainArea.view.addSubview(sidebarExpandButton)
        let top = sidebarExpandButton.topAnchor.constraint(
            equalTo: mainArea.view.topAnchor,
            constant: SessionTabBarView.height + 12
        )
        let leading = sidebarExpandButton.leadingAnchor.constraint(equalTo: mainArea.view.leadingAnchor, constant: -16)
        sidebarExpandTopConstraint = top
        sidebarExpandLeadingConstraint = leading
        NSLayoutConstraint.activate([
            top,
            leading,
            sidebarExpandButton.widthAnchor.constraint(equalToConstant: 16),
            sidebarExpandButton.heightAnchor.constraint(equalToConstant: 32),
        ])
    }

    @objc private func expandSidebarTapped(_ sender: Any?) {
        guard panelItem?.isCollapsed == true else { return }
        toggleSidebar(sender)
    }

    private func updateSidebarExpandButton(animated: Bool = false) {
        let collapsed = panelItem?.isCollapsed == true
        let applicable = contextController == nil || SidePanelViewController.supportsFiles(contextController)
        let shouldShow = collapsed && applicable

        sidebarExpandButton.toolTip = L10n.tr(contextController == nil ? .sidebarExpandHosts : .sidebarExpandFiles)
        sidebarExpandTopConstraint?.constant = SessionTabBarView.height + 12
        sidebarExpandButton.refreshColors()

        guard shouldShow != isSidebarExpandVisible else { return }
        isSidebarExpandVisible = shouldShow

        if shouldShow {
            sidebarExpandButton.isHidden = false
            if animated {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.2
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    sidebarExpandButton.animator().alphaValue = 1
                    sidebarExpandLeadingConstraint?.animator().constant = 0
                }
            } else {
                sidebarExpandButton.alphaValue = 1
                sidebarExpandLeadingConstraint?.constant = 0
            }
        } else if animated {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.15
                context.timingFunction = CAMediaTimingFunction(name: .easeIn)
                sidebarExpandButton.animator().alphaValue = 0
                sidebarExpandLeadingConstraint?.animator().constant = -16
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.isSidebarExpandVisible else { return }
                    self.sidebarExpandButton.isHidden = true
                }
            })
        } else {
            sidebarExpandButton.alphaValue = 0
            sidebarExpandLeadingConstraint?.constant = -16
            sidebarExpandButton.isHidden = true
        }
    }

    // MARK: - 标题栏

    private var contextController: (any SessionControlling)?
    private var contextToken: UUID?

    /// 只订阅当前标签：其余标签还在输出，不能拿来改标题。
    private func observeContext(of controller: (any SessionControlling)?) {
        guard controller !== contextController else {
            updateTitlebar(for: controller)
            return
        }
        contextController?.removeContextObserver(contextToken)
        contextToken = nil
        contextController = controller
        contextToken = controller?.addContextObserver { [weak self] _ in
            guard let self, self.contextController === controller else { return }
            self.updateTitlebar(for: controller)
        }
        updateTitlebar(for: controller)
    }

    /// 标签页自己已经带了主机名与状态点，标题栏补的是“此刻在哪个目录”。
    private func updateTitlebar(for controller: (any SessionControlling)?) {
        guard let window = view.window else { return }
        guard let controller else {
            window.title = "MioTerm"
            window.subtitle = ""
            return
        }
        window.title = controller.title
        window.subtitle = controller.context.displayDirectory
            ?? controller.workingDirectory
            ?? controller.state.label
    }

    @objc func showFilePanel(_ sender: Any?) {
        guard SidePanelViewController.supportsFiles(sessions.selectedController) else {
            AlertPresenter.notify(
                title: L10n.tr(.workspaceNoSFTPTitle),
                message: L10n.tr(.workspaceNoSFTPMsg),
                in: view.window
            )
            return
        }
        mainArea.show(sessions)
        sidePanel.bind(to: sessions.selectedController)
        sidePanel.select(.files)
    }

    @objc func showHostList(_ sender: Any?) {
        sidePanel.showHosts()
    }

    /// 主页：欢迎页 + 主机列表。后台会话不关闭，标签栏里点回来即可。
    @objc func showHome(_ sender: Any?) {
        sessions.showHome()
        sidePanel.showHosts()
    }

    /// 命令库从左侧面板移到了右上角按钮：点击后在按钮下方弹出，选完即关。
    @objc func showCommandLibrary(_ sender: Any?) {
        if let popover = commandPopover, popover.isShown {
            popover.performClose(sender)
            return
        }
        let anchor = (sender as? NSView) ?? commandAnchorView
        guard let anchor, anchor.window != nil else { return }
        if commandPopover == nil {
            let popover = NSPopover()
            popover.behavior = .transient
            popover.animates = true
            popover.contentViewController = commands
            popover.contentSize = NSSize(width: 320, height: 440)
            commandPopover = popover
        }
        commands.bind(to: sessions.selectedController)
        commandPopover?.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }

    /// 工具栏每次重建都会换新按钮，这里记下最新位置供菜单触发时复用。
    func attachCommandAnchor(_ view: NSView) {
        commandAnchorView = view
    }

    /// 关闭整个工作区前回收所有子进程，避免残留 ssh 与 askpass 临时文件。
    func prepareForClose() {
        sessions.closeAll()
    }

    var hasActiveSessions: Bool {
        sessions.controllers.contains { $0.state.isAlive }
    }

    @objc func selectNextTerminalTab(_ sender: Any?) {
        sessions.selectNextTab()
    }

    @objc func selectPreviousTerminalTab(_ sender: Any?) {
        sessions.selectPreviousTab()
    }

    /// 菜单项的 tag 从 1 开始，对应标签栏里的第 1…9 个会话。
    @objc func selectTerminalTab(_ sender: NSMenuItem) {
        sessions.selectTab(at: sender.tag - 1)
    }

    @objc func testSelectedHost(_ sender: Any?) {
        guard let host = sidebar.selectedHost else { return }
        Task { @MainActor in
            await coordinator.test(host: host, in: view.window)
        }
    }

    @objc func refreshFingerprintSelectedHost(_ sender: Any?) {
        guard let host = sidebar.selectedHost else { return }
        Task { @MainActor in
            await coordinator.refreshFingerprint(host: host, in: view.window)
        }
    }

    @objc func adjustTerminalFontSize(_ sender: NSMenuItem) {
        let step = sender.tag > 0 ? 1.0 : -1.0
        try? environment.settings.update { settings in
            settings.terminalFontSize += step
        }
    }

    @objc func resetTerminalFontSize(_ sender: Any?) {
        try? environment.settings.update { settings in
            settings.terminalFontSize = AppSettings.default.terminalFontSize
        }
    }

    // MARK: - 会话动作

    @objc func newLocalTerminal(_ sender: Any?) {
        openLocalTerminal()
    }

    func openLocalTerminal(workingDirectory: String? = nil, initialCommand: String? = nil) {
        let controller = TerminalController(host: nil, settings: environment.settings.settings)
        environment.register(controller)
        controller.startLocalShell(initialDirectory: workingDirectory, initialCommand: initialCommand)
        sessions.append(controller)
    }

    @objc func connectSelectedHost(_ sender: Any?) {
        let hosts = sidebar.selectedHosts
        guard !hosts.isEmpty else {
            AlertPresenter.notify(
                title: L10n.tr(.workspaceNoHostSelectedTitle),
                message: L10n.tr(.workspaceNoHostSelectedMsg),
                in: view.window
            )
            return
        }
        for host in hosts {
            connect(host: host)
        }
    }

    /// 串口控制台的 BREAK：交换机与老设备靠它唤出提示符。
    @objc func sendSerialBreak(_ sender: Any?) {
        (sessions.selectedController as? TerminalController)?.sendBreak()
    }

    @objc func configureTerminalSplit(_ sender: Any?) {
        sessions.showSplitChooser()
    }

    @objc func closeTerminalTab(_ sender: Any?) {
        sessions.closeSelectedTab()
    }

    @objc func reconnectTerminal(_ sender: Any?) {
        guard let controller = sessions.selectedController else { return }
        reconnect(controller)
    }

    /// 断线后原地重连：标签位置、滚动历史和当前目录都不动，换掉的只有传输通道。
    private func reconnect(_ controller: any SessionControlling) {
        guard !controller.state.isAlive else {
            AlertPresenter.notify(
                title: L10n.tr(.workspaceSessionRunningTitle),
                message: L10n.tr(.workspaceSessionRunningMsg),
                in: view.window
            )
            return
        }
        guard !reconnectingSessions.contains(controller.sessionID) else { return }
        // 本地 shell 没有远端可连：同一个视图里重开一个登录 shell 就够。
        guard controller.host != nil else {
            (controller as? TerminalController)?.startLocalShell()
            return
        }
        reconnectingSessions.insert(controller.sessionID)
        sessions.setReconnecting(controller, busy: true)
        detachedVNCWindows[controller.sessionID]?.setReconnecting(true)
        environment.logger.info("重连 \(controller.title)：开始")
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.reconnectingSessions.remove(controller.sessionID)
                self.sessions.setReconnecting(controller, busy: false)
                self.detachedVNCWindows[controller.sessionID]?.setReconnecting(false)
            }
            await self.coordinator.reconnect(controller, in: self.view.window)
            guard controller.state.isAlive else {
                self.environment.logger.info("重连 \(controller.title)：没连上，状态 \(controller.state.label)")
                return
            }
            self.environment.logger.info("重连 \(controller.title)：已连上，换一条新的文件通道")
            // 旧文件通道挂在已经断开的那条 ssh 上，重连成功后换一条新的。
            if let terminal = controller as? TerminalController {
                self.environment.closeSFTPSession(for: terminal)
            }
            self.sidePanel.bind(to: controller)
        }
    }

    func connect(host: HostProfile, beside baseID: UUID? = nil) {
        if host.protocolKind == .rdp, activateExistingRDPSession(forAddress: host.address) {
            return
        }
        guard !pendingConnects.contains(host.id) else { return }
        pendingConnects.insert(host.id)
        let controller = coordinator.prepareController(for: host)
        sessions.append(controller, beside: baseID)
        Task { @MainActor [weak self] in
            defer { self?.pendingConnects.remove(host.id) }
            guard let self else { return }
            await self.coordinator.start(controller, in: self.view.window)
        }
    }

    /// 相同 IP 的 RDP 仅允许存在一个连接：已有会话时直接切到该标签或激活对应的独立窗口。
    private func activateExistingRDPSession(forAddress rawAddress: String) -> Bool {
        let target = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !target.isEmpty else { return false }

        if let existing = sessions.controllers.first(where: { controller in
            guard controller is RDPController,
                  let addr = controller.host?.address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
                return false
            }
            return addr == target
        }) {
            sessions.select(controller: existing)
            view.window?.makeKeyAndOrderFront(nil)
            existing.focus()
            if !existing.state.isAlive {
                reconnect(existing)
            }
            return true
        }

        if let detached = detachedVNCWindows.values.first(where: { winController in
            guard winController.sessionController is RDPController,
                  let addr = winController.sessionController.host?.address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
                return false
            }
            return addr == target
        }) {
            if detached.window?.isMiniaturized == true {
                detached.window?.deminiaturize(nil)
            }
            detached.present()
            if !detached.sessionController.state.isAlive {
                reconnect(detached.sessionController)
            }
            return true
        }

        return false
    }

    // MARK: - 主机配置动作

    @objc func newHost(_ sender: Any?) {
        presentHostForm(HostProfile(authMethod: .password,
                                    connectTimeout: environment.settings.settings.defaultConnectTimeout,
                                    keepaliveInterval: environment.settings.settings.defaultKeepaliveInterval))
    }

    @objc func editSelectedHost(_ sender: Any?) {
        guard let host = sidebar.selectedHost else { return }
        presentHostForm(host)
    }

    @objc func duplicateSelectedHost(_ sender: Any?) {
        guard let host = sidebar.selectedHost else { return }
        duplicate(host: host)
    }

    @objc func deleteSelectedHost(_ sender: Any?) {
        guard let host = sidebar.selectedHost else { return }
        delete(host: host)
    }

    @objc func showStylePreferences(_ sender: Any?) {
        let controller = ensurePreferencesController()
        controller.showStyles(relativeTo: view.window)
    }

    @objc func showCredentialLibrary(_ sender: Any?) {
        let controller: CredentialLibraryWindowController
        if let existing = credentialLibrary {
            controller = existing
        } else {
            let fresh = CredentialLibraryWindowController(environment: environment)
            fresh.onDidClose = { [weak self] in
                self?.credentialLibrary = nil
            }
            credentialLibrary = fresh
            controller = fresh
        }
        controller.show(relativeTo: view.window)
    }

    @objc func showPreferences(_ sender: Any?) {
        let controller = ensurePreferencesController()
        controller.show(relativeTo: view.window)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func ensurePreferencesController() -> PreferencesWindowController {
        if let preferences { return preferences }
        let controller = PreferencesWindowController(store: environment.settings)
        controller.onDidClose = { [weak self] in
            self?.preferences = nil
        }
        preferences = controller
        return controller
    }

    private func presentDetachedDesktop(_ controller: any SessionControlling, at screenPoint: NSPoint?) {
        let winController = VNCWindowController(
            controller: controller,
            screenPoint: screenPoint,
            anchorWindow: view.window
        )
        winController.onReconnect = { [weak self] session in
            self?.reconnect(session)
        }
        winController.onReattach = { [weak self] session in
            self?.reattachDetachedDesktop(session)
        }
        winController.onDidClose = { [weak self] id in
            self?.detachedVNCWindows.removeValue(forKey: id)
        }
        detachedVNCWindows[controller.sessionID] = winController
        winController.present()
    }

    private func reattachDetachedDesktop(_ controller: any SessionControlling) {
        sessions.append(controller)
        view.window?.makeKeyAndOrderFront(nil)
        controller.focus()
    }

    private func presentHostForm(_ host: HostProfile) {
        let controller = HostFormWindowController(host: host, environment: environment)
        controller.onManageCredentials = { [weak self] in
            self?.showCredentialLibrary(nil)
        }
        controller.onDidClose = { [weak self] in
            self?.hostForm = nil
        }
        hostForm = controller
        controller.show(relativeTo: view.window)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func duplicate(host: HostProfile) {
        do {
            guard let copy = try environment.hosts.duplicate(id: host.id) else { return }
            copySecrets(from: host.id, to: copy.id)
            sidebar.reload()
            presentHostForm(copy)
        } catch {
            AlertPresenter.fail(
                title: L10n.tr(.workspaceDuplicateFailedTitle),
                message: error.localizedDescription,
                in: view.window
            )
        }
    }

    /// 副本沿用同一套凭据，省掉重新输入；Keychain 写失败只记日志，
    /// 因为副本本身已经可用。
    private func copySecrets(from sourceID: String, to targetID: String) {
        for kind in KeychainVault.CredentialKind.allCases {
            if let value = try? environment.vault.secret(hostID: sourceID, kind: kind), !value.isEmpty {
                try? environment.vault.setSecret(value, hostID: targetID, kind: kind)
            }
        }
    }

    private func delete(host: HostProfile) {
        let alert = NSAlert()
        alert.messageText = L10n.tr(.workspaceDeleteHostTitle, host.displayName)
        alert.informativeText = L10n.tr(.workspaceDeleteHostMsg)
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n.tr(.commonDelete))
        alert.addButton(withTitle: L10n.tr(.commonCancel))
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try environment.hosts.delete(id: host.id)
            environment.vault.removeSecrets(hostID: host.id)
            // 主机没了，它的命令统计与本机忽略规则就成了孤儿数据。
            environment.commands.prune(validScopes: Set(environment.hosts.hosts.map(\.id)))
            sidebar.reload()
        } catch {
            AlertPresenter.fail(
                title: L10n.tr(.workspaceDeleteFailedTitle),
                message: error.localizedDescription,
                in: view.window
            )
        }
    }

    private func toggleFavorite(host: HostProfile) {
        try? environment.hosts.setFavorite(id: host.id, !host.favorite)
        sidebar.reload()
    }
}

// MARK: - HostSidebarDelegate

extension WorkspaceViewController: HostSidebarDelegate {
    func hostSidebar(_ sidebar: HostSidebarViewController, didRequestConnect host: HostProfile) {
        connect(host: host)
    }

    func hostSidebar(_ sidebar: HostSidebarViewController, didRequestEdit host: HostProfile) {
        presentHostForm(host)
    }

    func hostSidebar(_ sidebar: HostSidebarViewController, didRequestDuplicate host: HostProfile) {
        duplicate(host: host)
    }

    func hostSidebar(_ sidebar: HostSidebarViewController, didRequestDelete host: HostProfile) {
        delete(host: host)
    }

    func hostSidebar(_ sidebar: HostSidebarViewController, didRequestFavorite host: HostProfile) {
        toggleFavorite(host: host)
    }

    func hostSidebar(_ sidebar: HostSidebarViewController, didRequestFingerprintRefresh host: HostProfile) {
        Task { @MainActor in
            await coordinator.refreshFingerprint(host: host, in: view.window)
        }
    }

    func hostSidebar(_ sidebar: HostSidebarViewController, didRequestTest host: HostProfile) {
        Task { @MainActor in
            await coordinator.test(host: host, in: view.window)
        }
    }

    func hostSidebarDidRequestNewHost(_ sidebar: HostSidebarViewController) {
        newHost(nil)
    }

    func hostSidebar(_ sidebar: HostSidebarViewController, didRequestNewHostInGroup group: String) {
        presentHostForm(HostProfile(
            group: group,
            authMethod: .password,
            connectTimeout: environment.settings.settings.defaultConnectTimeout,
            keepaliveInterval: environment.settings.settings.defaultKeepaliveInterval
        ))
    }

    func hostSidebarDidRequestNewLocalTerminal(_ sidebar: HostSidebarViewController) {
        newLocalTerminal(nil)
    }
}

// MARK: - 菜单可用性

extension WorkspaceViewController: NSMenuItemValidation {
    /// 只有 SSH 会话才配得上文件树，其余时候把菜单项灰掉而不是弹窗。
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(showFilePanel(_:)):
            return SidePanelViewController.supportsFiles(sessions.selectedController)
        case #selector(connectSelectedHost(_:)), #selector(editSelectedHost(_:)),
             #selector(duplicateSelectedHost(_:)), #selector(deleteSelectedHost(_:)),
             #selector(testSelectedHost(_:)), #selector(refreshFingerprintSelectedHost(_:)):
            return sidebar.selectedHost != nil
        case #selector(reconnectTerminal(_:)):
            // 只有在跑完了才给重连；运行中的会话不该被 ⌘R 悄悄换掉。
            return sessions.selectedController.map { !$0.state.isAlive } ?? false
        case #selector(configureTerminalSplit(_:)):
            menuItem.title = sessions.isSplit ? L10n.tr(.menuConfigureSplit) : L10n.tr(.menuSplitLeftRight)
            menuItem.state = sessions.isSplit ? .on : .off
            return sessions.selectedController != nil
        case #selector(closeTerminalTab(_:)):
            return sessions.selectedController != nil
        case #selector(selectNextTerminalTab(_:)), #selector(selectPreviousTerminalTab(_:)):
            return !sessions.isEmpty
        case #selector(selectTerminalTab(_:)):
            return sessions.controllers.count >= menuItem.tag
        case #selector(sendSerialBreak(_:)):
            return (sessions.selectedController as? TerminalController)?.supportsBreak == true
        case #selector(showCommandLibrary(_:)):
            return !sessions.isEmpty
        default:
            return true
        }
    }
}

/// 贴在主区域左上方边框的半圆形展开按钮：用完整圆形液态玻璃向左偏移一半裁切，
/// 避免圆角矩形在窄宽下出现上下缺口锯齿。
@MainActor
private final class SidebarEdgeExpandButton: NSView {
    var onTap: (() -> Void)?
    private let iconView = NSImageView()
    private var glassView: NSView?
    private var blurView: NSVisualEffectView?
    private var trackingAreaRef: NSTrackingArea?
    private var hovered = false {
        didSet { refreshColors() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true

        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 10, weight: .bold)
        iconView.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig)
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        if #available(macOS 26.0, *) {
            let host = NSView()
            host.translatesAutoresizingMaskIntoConstraints = false

            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = 16
            glass.contentView = host
            glass.translatesAutoresizingMaskIntoConstraints = false
            addSubview(glass)
            glassView = glass
            NSLayoutConstraint.activate([
                glass.topAnchor.constraint(equalTo: topAnchor),
                glass.bottomAnchor.constraint(equalTo: bottomAnchor),
                glass.leadingAnchor.constraint(equalTo: leadingAnchor, constant: -16),
                glass.widthAnchor.constraint(equalToConstant: 32),
            ])
        } else {
            let blur = NSVisualEffectView()
            blur.material = .popover
            blur.blendingMode = .withinWindow
            blur.state = .active
            blur.wantsLayer = true
            blur.layer?.cornerRadius = 16
            blur.layer?.masksToBounds = true
            blur.layer?.borderWidth = 0.5
            blur.translatesAutoresizingMaskIntoConstraints = false
            addSubview(blur)
            blurView = blur
            NSLayoutConstraint.activate([
                blur.topAnchor.constraint(equalTo: topAnchor),
                blur.bottomAnchor.constraint(equalTo: bottomAnchor),
                blur.leadingAnchor.constraint(equalTo: leadingAnchor, constant: -16),
                blur.widthAnchor.constraint(equalToConstant: 32),
            ])
        }

        addSubview(iconView)
        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor, constant: -0.5),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 10),
            iconView.heightAnchor.constraint(equalToConstant: 12),
        ])
        refreshColors()
    }

    required init?(coder: NSCoder) { fatalError("不使用 xib") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef { removeTrackingArea(trackingAreaRef) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func mouseDown(with event: NSEvent) {
        onTap?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    func refreshColors() {
        if #available(macOS 26.0, *), let glass = glassView as? NSGlassEffectView {
            glass.tintColor = hovered ? Theme.accent.withAlphaComponent(0.28) : Theme.accentSoft
        }
        blurView?.layer?.borderColor = Theme.layerColor(hovered ? Theme.accent : Theme.border, for: self)
        iconView.contentTintColor = hovered ? Theme.accent : Theme.textPrimary
    }
}
