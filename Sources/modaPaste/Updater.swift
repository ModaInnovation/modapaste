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
    @ObservedObject var center = UpdateCenter.shared
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                Image(nsImage: Theme.appIcon).resizable().frame(width: 92, height: 92)
                    .shadow(color: Theme.ink.opacity(0.08), radius: 6, y: 3).accessibilityHidden(true)
                BrandName(size: 26)
                Text(tr("版本 ", "Version ") + center.version).font(.system(size: 12)).monospacedDigit().foregroundStyle(Theme.quiet)
            }.padding(.vertical, 15)
            status.font(.system(size: 13)).foregroundStyle(Theme.quiet)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            if let progress = center.progress {
                ProgressView(value: progress).progressViewStyle(.linear).frame(width: 218).padding(.top, 12)
            }
            HStack(spacing: 12) { controls }.frame(minHeight: 34).padding(.top, 14).padding(.bottom, 24)
            Divider()
            SettingRow(tr("每天自动检测更新", "Check for updates daily"), "arrow.triangle.2.circlepath") {
                Toggle(tr("每天自动检测更新", "Check for updates daily"), isOn: Binding(get: { center.automatic }, set: center.setAutomatic))
                    .labelsHidden()
            }
            Divider()
            HStack(spacing: 26) {
                Link(destination: URL(string: "https://github.com/ModaInnovation/modapaste/releases")!) {
                    HStack(spacing: 4) { Text(tr("版本记录", "Version history")); Image(systemName: "arrow.up.right").font(.caption) }
                }
                Link(destination: URL(string: "https://github.com/ModaInnovation/modapaste")!) {
                    HStack(spacing: 4) { Text(tr("GitHub 仓库", "GitHub repository")); Image(systemName: "arrow.up.right").font(.caption) }
                }
            }.font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.quiet).padding(.top, 17)
        }.padding(.horizontal, 9)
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
        case .available(let version): Text(tr("发现新版本 ", "New version ") + version).foregroundStyle(Theme.tint)
        case .downloading: Text(tr("正在下载更新…", "Downloading update…"))
        case .extracting: Text(tr("正在准备安装…", "Preparing update…"))
        case .ready: Text(tr("更新已就绪", "Ready to install"))
        case .installing: Text(tr("正在安装更新…", "Installing update…"))
        case .installed: Text(tr("更新已安装", "Update installed"))
        case .failed(let message): Text(message).foregroundStyle(Theme.warning)
        }
    }

    @ViewBuilder private var controls: some View {
        switch center.phase {
        case .checking, .downloading:
            if center.progress == nil { ProgressView().controlSize(.small) }
            Button(tr("取消", "Cancel"), action: center.cancel).buttonStyle(ActionStyle())
        case .available, .ready:
            Button(tr("稍后", "Later"), action: center.cancel).buttonStyle(ActionStyle())
            Button(tr("安装并重启", "Install and relaunch"), action: center.install).buttonStyle(ActionStyle(prominent: true))
        case .extracting, .installing:
            if center.progress == nil { ProgressView().controlSize(.small) }
        case .failed:
            Button(tr("重试", "Retry"), action: center.check).buttonStyle(ActionStyle())
        case .idle, .current, .installed:
            Button(tr("检测更新", "Check for updates"), action: center.check)
                .buttonStyle(ActionStyle(prominent: true)).disabled(!center.canCheck)
        }
    }
}
