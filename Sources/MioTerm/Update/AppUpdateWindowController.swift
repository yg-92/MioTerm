import AppKit
import MioTermCore

/// 统一协调启动时自动检查、手动检查、跳过版本与更新弹窗展示。
@MainActor
final class AppUpdateCoordinator {
    static let shared = AppUpdateCoordinator()

    private static let skippedVersionDefaultsKey = "MioTerm.skippedUpdateVersion"
    private let checker = AppUpdateChecker()
    private var windowController: AppUpdateWindowController?
    private var isChecking = false

    private init() {}

    /// 应用启动后静默检查：仅在发现未跳过的更高版本时才弹窗，网络失败静默忽略。
    func checkAutomaticallyIfEnabled(anchorWindow: NSWindow?) {
        guard AppEnvironment.shared.settings.settings.autoCheckUpdates else { return }
        guard !isChecking else { return }
        isChecking = true
        Task { @MainActor [weak self, weak anchorWindow] in
            defer { self?.isChecking = false }
            guard let self else { return }
            do {
                let result = try await self.checker.checkForUpdates()
                if case .updateAvailable(let info) = result {
                    let skipped = UserDefaults.standard.string(forKey: Self.skippedVersionDefaultsKey)
                    if skipped == info.version { return }
                    self.presentUpdateWindow(info: info, anchorWindow: anchorWindow)
                }
            } catch {
                FileLogger.shared.info("自动检查更新失败（已静默忽略）：\(error.localizedDescription)")
            }
        }
    }

    /// 用户手动点击「检查更新…」：无论结果如何都给出明确反馈。
    func checkManually(anchorWindow: NSWindow?) {
        if let existing = windowController, existing.window?.isVisible == true {
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        guard !isChecking else { return }
        isChecking = true

        Task { @MainActor [weak self, weak anchorWindow] in
            defer { self?.isChecking = false }
            guard let self else { return }
            do {
                let result = try await self.checker.checkForUpdates()
                switch result {
                case .updateAvailable(let info):
                    self.presentUpdateWindow(info: info, anchorWindow: anchorWindow)
                case .upToDate(let current):
                    AlertPresenter.notify(
                        title: "已是最新版本",
                        message: "当前版本 v\(current) 已是最新可用版本。",
                        in: anchorWindow ?? NSApp.keyWindow
                    )
                }
            } catch {
                AlertPresenter.fail(
                    title: "检查更新失败",
                    message: error.localizedDescription,
                    in: anchorWindow ?? NSApp.keyWindow
                )
            }
        }
    }

    private func presentUpdateWindow(info: UpdateReleaseInfo, anchorWindow: NSWindow?) {
        let controller = AppUpdateWindowController(
            info: info,
            checker: checker,
            onSkipVersion: { version in
                UserDefaults.standard.set(version, forKey: Self.skippedVersionDefaultsKey)
            }
        )
        controller.onDidClose = { [weak self] in
            self?.windowController = nil
        }
        self.windowController = controller
        controller.show(relativeTo: anchorWindow ?? NSApp.keyWindow)
    }
}

@MainActor
final class AppUpdateWindowController: NSWindowController, NSWindowDelegate {
    var onDidClose: (() -> Void)?

    private let info: UpdateReleaseInfo
    private let checker: AppUpdateChecker
    private let onSkipVersion: (String) -> Void

    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let notesTextView = NSTextView()
    private let progressBar = NSProgressIndicator()
    private let statusLabel = NSTextField(labelWithString: "")
    private let skipButton = NSButton(title: "跳过此版本", target: nil, action: nil)
    private let webButton = NSButton(title: "打开发布页", target: nil, action: nil)
    private let laterButton = NSButton(title: "稍后提醒", target: nil, action: nil)
    private let installButton = NSButton(title: "立即更新并重启", target: nil, action: nil)

    private var downloadTask: Task<Void, Never>?

    init(
        info: UpdateReleaseInfo,
        checker: AppUpdateChecker,
        onSkipVersion: @escaping (String) -> Void
    ) {
        self.info = info
        self.checker = checker
        self.onSkipVersion = onSkipVersion

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 340),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "发现新版本"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError("不使用 xib") }

    func show(relativeTo anchorWindow: NSWindow?) {
        window?.positionCentered(relativeTo: anchorWindow)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    private func buildUI() {
        guard let window else { return }
        let content = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false

        let iconView = NSImageView()
        iconView.image = NSApp.applicationIconImage
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 48),
            iconView.heightAnchor.constraint(equalToConstant: 48),
        ])

        titleLabel.stringValue = "MioTerm v\(info.version) 已发布"
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)

        let currentVer = AppUpdateChecker.currentBundleVersion
        subtitleLabel.stringValue = "当前版本 v\(currentVer) → 最新版本 v\(info.version) · 更新源：\(info.source.rawValue)"
        subtitleLabel.font = .systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabelColor

        let headerTextStack = NSStackView(views: [titleLabel, subtitleLabel])
        headerTextStack.orientation = .vertical
        headerTextStack.alignment = .leading
        headerTextStack.spacing = 4

        let headerRow = NSStackView(views: [iconView, headerTextStack])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 12

        notesTextView.isEditable = false
        notesTextView.isSelectable = true
        notesTextView.font = .systemFont(ofSize: 12)
        notesTextView.textContainerInset = NSSize(width: 8, height: 8)
        notesTextView.string = info.releaseNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "该版本包含稳定性与体验改进。"
            : info.releaseNotes

        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        scrollView.documentView = notesTextView
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.heightAnchor.constraint(equalToConstant: 155).isActive = true

        progressBar.style = .bar
        progressBar.controlSize = .small
        progressBar.minValue = 0
        progressBar.maxValue = 100
        progressBar.isHidden = true

        statusLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.isHidden = true

        skipButton.bezelStyle = .rounded
        skipButton.target = self
        skipButton.action = #selector(skipTapped)

        webButton.bezelStyle = .rounded
        webButton.target = self
        webButton.action = #selector(openReleasePageTapped)

        laterButton.bezelStyle = .rounded
        laterButton.keyEquivalent = "\u{1b}"
        laterButton.target = self
        laterButton.action = #selector(laterTapped)

        installButton.bezelStyle = .rounded
        installButton.keyEquivalent = "\r"
        installButton.target = self
        installButton.action = #selector(installTapped)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttonRow = NSStackView(views: [skipButton, webButton, spacer, laterButton, installButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8

        let mainStack = NSStackView(views: [headerRow, scrollView, progressBar, statusLabel, buttonRow])
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 10
        mainStack.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(mainStack)
        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            mainStack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            mainStack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            mainStack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            scrollView.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            progressBar.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            statusLabel.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            buttonRow.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
        ])

        window.contentView = content
        window.setContentSize(NSSize(width: 490, height: 320))
    }

    @objc private func skipTapped() {
        onSkipVersion(info.version)
        close()
    }

    @objc private func openReleasePageTapped() {
        NSWorkspace.shared.open(info.htmlURL)
    }

    @objc private func laterTapped() {
        downloadTask?.cancel()
        close()
    }

    @objc private func installTapped() {
        guard downloadTask == nil else { return }
        setDownloadingUI(true)

        downloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let zipURL = try await self.checker.downloadUpdate(self.info) { received, total in
                    Task { @MainActor [weak self] in
                        self?.updateProgress(received: received, total: total)
                    }
                }
                guard !Task.isCancelled else { return }
                self.statusLabel.stringValue = "正在校验并安装更新，完成后将自动重启…"
                self.progressBar.isIndeterminate = true
                self.progressBar.startAnimation(nil)

                try AppUpdateChecker.installAndRelaunch(zipURL: zipURL)
                NSApp.terminate(nil)
            } catch is CancellationError {
                self.setDownloadingUI(false)
            } catch {
                self.setDownloadingUI(false)
                AlertPresenter.fail(
                    title: "更新失败",
                    message: error.localizedDescription,
                    in: self.window
                )
            }
        }
    }

    private func setDownloadingUI(_ downloading: Bool) {
        if !downloading {
            downloadTask = nil
        }
        installButton.isEnabled = !downloading
        skipButton.isEnabled = !downloading
        laterButton.title = downloading ? "取消下载" : "稍后提醒"
        progressBar.isHidden = !downloading
        statusLabel.isHidden = !downloading
        if downloading {
            progressBar.isIndeterminate = true
            progressBar.startAnimation(nil)
            statusLabel.stringValue = "正在从 \(info.source.rawValue) 下载 \(info.assetName)…"
        } else {
            progressBar.stopAnimation(nil)
        }
    }

    private func updateProgress(received: Int64, total: Int64) {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB]
        formatter.countStyle = .file
        let recStr = formatter.string(fromByteCount: received)
        if total > 0 {
            progressBar.isIndeterminate = false
            progressBar.stopAnimation(nil)
            let fraction = min(1.0, Double(received) / Double(total))
            progressBar.doubleValue = fraction * 100.0
            let pct = Int(fraction * 100.0)
            let totStr = formatter.string(fromByteCount: total)
            statusLabel.stringValue = "正在下载 \(pct)% (\(recStr) / \(totStr))…"
        } else {
            statusLabel.stringValue = "已下载 \(recStr)…"
        }
    }

    func windowWillClose(_ notification: Notification) {
        downloadTask?.cancel()
        downloadTask = nil
        onDidClose?()
    }
}
