import AppKit
import Combine
import Sparkle
import SwiftUI

@MainActor
final class UpdateCenter: NSObject, ObservableObject, SPUUpdaterDelegate, SPUUserDriver {
    static let shared = UpdateCenter()
    enum Phase: Equatable {
        case idle, checking, current, available(String), downloading, extracting, ready, installing, installed, failed(String)
    }

    private var updater: SPUUpdater?
    private var cancellation: (() -> Void)?
    private var choice: ((SPUUserUpdateChoice) -> Void)?
    private var expected: UInt64 = 0
    private var received: UInt64 = 0
    @Published private(set) var phase = Phase.idle
    @Published private(set) var progress: Double?
    @Published private(set) var canCheck = false
    @Published private(set) var lastCheck: Date?
    @Published private(set) var automatic = false
    var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? tr("开发版", "Development")
    }

    var availableVersion: String? {
        if case .available(let version) = phase { return version }
        return nil
    }

    func start() {
        guard updater == nil, Bundle.main.bundleURL.pathExtension == "app" else { return }
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: self)
        do {
            try updater.start()
            self.updater = updater
            updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
            updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$automatic)
            updater.publisher(for: \.lastUpdateCheckDate).assign(to: &$lastCheck)
        } catch { phase = .failed(error.localizedDescription) }
    }

    func check() {
        guard let updater, updater.canCheckForUpdates, choice == nil, cancellation == nil else { return }
        updater.checkForUpdates()
    }

    func setAutomatic(_ value: Bool) {
        updater?.automaticallyChecksForUpdates = value
    }

    func install() {
        guard let choice else { return }
        self.choice = nil
        phase = .installing
        choice(.install)
    }

    func cancel() {
        let cancelAction = cancellation
        let reply = choice
        dismissUpdateInstallation()
        cancelAction?()
        reply?(.dismiss)
    }

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: automatic, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        self.cancellation = cancellation
        phase = .checking
    }

    func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState,
                         reply: @escaping (SPUUserUpdateChoice) -> Void) {
        cancellation = nil
        guard !item.isInformationOnlyUpdate else {
            phase = .failed(tr("请前往 GitHub 发布页查看此版本。", "Visit GitHub Releases to view this version."))
            reply(.dismiss)
            return
        }
        choice = reply
        phase = .available(item.displayVersionString)
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}

    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        let info = (error as NSError).userInfo
        let code = info[SPUNoUpdateFoundReasonKey] as? Int32
        switch code.flatMap(SPUNoUpdateFoundReason.init(rawValue:)) {
        case .onLatestVersion, .onNewerThanLatestVersion: phase = .current
        default: phase = .failed((error as NSError).localizedRecoverySuggestion ?? error.localizedDescription)
        }
        acknowledgement()
    }

    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        phase = .failed(error.localizedDescription)
        acknowledgement()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        self.cancellation = cancellation
        expected = 0
        received = 0
        progress = nil
        phase = .downloading
    }

    func showDownloadDidReceiveExpectedContentLength(_ length: UInt64) { expected = length }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        received += length
        if expected > 0 { progress = min(1, Double(received) / Double(expected)) }
    }

    func showDownloadDidStartExtractingUpdate() {
        cancellation = nil
        progress = nil
        phase = .extracting
    }

    func showExtractionReceivedProgress(_ progress: Double) { self.progress = progress }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        progress = nil
        choice = reply
        phase = .ready
        install()
    }

    func showInstallingUpdate(withApplicationTerminated terminated: Bool,
                              retryTerminatingApplication: @escaping () -> Void) {
        phase = .installing
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        phase = .installed
        acknowledgement()
    }

    func dismissUpdateInstallation() {
        choice = nil
        cancellation = nil
        progress = nil
        switch phase {
        case .current, .failed, .installed: break
        default: phase = .idle
        }
    }
}

struct UpdatePreferences: View {
    @ObservedObject private var center = UpdateCenter.shared
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        BrandName(size: 16)
                        Text(center.version).foregroundStyle(.secondary).monospacedDigit()
                    }
                    status
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.quiet)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                controls
            }

            if let progress = center.progress {
                ProgressView(value: progress).progressViewStyle(.linear)
            }

            Divider()

            HStack {
                Label(tr("每天自动检测更新", "Check for updates daily"), systemImage: "arrow.triangle.2.circlepath")
                    .font(.system(size: 12))
                Spacer()
                Toggle("", isOn: Binding(get: { center.automatic }, set: center.setAutomatic))
                    .labelsHidden()
            }

            HStack(spacing: 16) {
                Link(destination: URL(string: "https://github.com/ModaInnovation/modapaste/releases")!) {
                    Text(tr("版本记录", "Version history"))
                }
                Link(destination: URL(string: "https://github.com/ModaInnovation/modapaste")!) {
                    Text(tr("GitHub 仓库", "GitHub repository"))
                }
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Theme.quiet)
        }
        .onAppear { center.start() }
    }

    @ViewBuilder private var status: some View {
        switch center.phase {
        case .idle:
            if let last = center.lastCheck {
                let style = Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale)
                Text(tr("上次检测　", "Last checked  ") + last.formatted(style))
            }
        case .checking: Text(tr("正在检测更新…", "Checking for updates…"))
        case .current: Label(tr("已是最新版本", "Up to date"), systemImage: "checkmark.circle.fill").foregroundStyle(Theme.success)
        case .available(let version): Text(tr("发现新版本 ", "New version ") + version).foregroundStyle(Theme.accent)
        case .downloading: Text(tr("正在下载更新…", "Downloading update…"))
        case .extracting: Text(tr("正在准备安装…", "Preparing update…"))
        case .ready: Text(tr("更新已就绪", "Ready to install"))
        case .installing: Text(tr("正在安装更新…", "Installing update…"))
        case .installed: Text(tr("更新已安装", "Update installed"))
        case .failed(let message): Text(message).foregroundStyle(Theme.accent)
        }
    }

    @ViewBuilder private var controls: some View {
        switch center.phase {
        case .checking, .downloading:
            if center.progress == nil { ProgressView().controlSize(.small) }
            Button(tr("取消", "Cancel"), action: center.cancel).buttonStyle(.bordered)
        case .available, .ready:
            HStack(spacing: 6) {
                Button(tr("稍后", "Later"), action: center.cancel).buttonStyle(.bordered)
                Button(tr("安装并重启", "Install and relaunch"), action: center.install)
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
            }
        case .extracting, .installing:
            ProgressView().controlSize(.small)
        case .failed:
            Button(tr("重试", "Retry"), action: center.check).buttonStyle(.bordered)
        case .idle, .current, .installed:
            Button(tr("检测更新", "Check for updates"), action: center.check)
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .disabled(!center.canCheck)
        }
    }
}
