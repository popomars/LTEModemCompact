import AppKit
import SwiftUI
import UserNotifications
import ServiceManagement
import ModemCore
import NetworkCore
import LaunchSupport

enum WorkspaceSection: String, CaseIterable { case sms = "短信", network = "网卡", setup = "初始化" }

@MainActor final class Controller: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    @Published var snapshot = ModemSnapshot(status: "正在启动后台…", sim: nil, carrier: "", registered: false, network: "", messages: [], newMessages: [])
    @Published var section: WorkspaceSection = .sms
    @Published var network = NetworkSnapshot.preview
    @Published var priority = NetworkPriorityState.unavailable
    @Published var setupReport: DeviceSetupReport?
    @Published var setupActive = false
    @Published var setupBusy = false
    @Published var setupNotice = ""
    @Published var networkBusy = false
    @Published var networkNotice = ""
    @Published var traffic = TrafficSnapshot()
    @Published var notificationStatus = "正在读取通知权限…"
    @Published var notificationsAuthorized = false
    @Published var notificationNeedsPermission = true
    @Published var notificationBusy = false
    @Published var notificationNotice = ""
    @Published var notificationEnabled = UserDefaults.standard.object(forKey: "smsNotificationsEnabled") as? Bool ?? true
    @Published var notificationSound = UserDefaults.standard.object(forKey: "smsNotificationSound") as? Bool ?? true
    @Published var notificationMessageID: String?
    private let trafficTracker: TrafficTracker
    private var networkRefreshing = false
    private let directory: URL
    private var networkTask: Task<Void, Never>?
    @Published var error = ""
    @Published var sending = false
    @Published var loginStatus = ""
    @Published var deviceLaunchMode = DeviceLaunchPolicy.mode(UserDefaults.standard.string(forKey: DeviceLaunchPolicy.modeKey))
    @Published var deviceLaunchStatus = ""
    @Published var deviceLaunchBusy = false
    let demo: Bool
    private let engine: ModemEngine
    private var task: Task<Void, Never>?
    var onStatus: ((String) -> Void)?
    var onOpen: (() -> Void)?
    private(set) var sleeping = false
    @Published private(set) var recoveryBusy = false
    @Published private(set) var recoveryNotice = ""
    @Published private(set) var wakeLink: WakeLink?
    @Published var recoverOnWake = UserDefaults.standard.object(forKey: "recoverOnWake") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(recoverOnWake, forKey: "recoverOnWake")
            if !recoverOnWake { wakeTask?.cancel(); pendingRecovery = nil }
        }
    }
    @Published var restartAfterReconnect = UserDefaults.standard.bool(forKey: "restartAfterReconnect") {
        didSet {
            UserDefaults.standard.set(restartAfterReconnect, forKey: "restartAfterReconnect")
            if !restartAfterReconnect { wakeTask?.cancel() }
        }
    }
    private func recordRecovery(_ event: String) {
        // Fixed status codes only. No device identity, locations, addresses or messages.
        UserDefaults.standard.set(event, forKey: "lastWakeRecovery")
        UserDefaults.standard.set(Date(), forKey: "lastWakeRecoveryDate")
    }
    private var pendingRecovery: WakeRecovery?
    private var wakeTask: Task<Void, Never>?
    private var sleepTask: Task<Void, Never>?
    private var powerGeneration = 0
    private var recoveringFromSleep = false
    var canRecover: Bool {
        !demo && !sleeping && !recoveringFromSleep && !recoveryBusy && !setupActive &&
            !networkBusy && !sending && wakeLink?.state == .inactive
    }
    init(directory: URL, demo: Bool) throws {
        self.demo = demo
        self.directory = directory
        self.network = demo ? .preview : NetworkMonitor.read()
        engine = try ModemEngine(directory: directory)
        trafficTracker = TrafficTracker(directory: directory)
        super.init()
    }
    func start() {
        if demo {
            snapshot = ModemSnapshot(status: "演示模式 · 未访问设备", sim: "demo", carrier: "中国联通", registered: true, network: "en15 · 192.0.2.2 · 示例本地链路", messages: [], newMessages: [])
            network = .preview
            priority = NetworkPriorityState(summary: "Wi-Fi 优先 · 演示", canPreferWiFi: false, canPreferCellular: false, canRestore: false, detail: "演示模式不会修改系统网络")
            notificationStatus = "演示模式 · 不发送通知"
            onStatus?(snapshot.status); return
        }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let reply = UNTextInputNotificationAction(identifier: "reply", title: "回复", options: [], textInputButtonTitle: "发送", textInputPlaceholder: "短信内容")
        center.setNotificationCategories([UNNotificationCategory(identifier: "incomingSMS", actions: [reply], intentIdentifiers: [], options: [])])
        task = Task { [weak self] in
            while !Task.isCancelled {
                if let self, !self.sleeping, !self.recoveryBusy, !self.recoveringFromSleep {
                    let generation = self.powerGeneration
                    let next = await self.engine.poll()
                    guard !Task.isCancelled else { return }
                    if generation == self.powerGeneration && !self.sleeping && !self.recoveryBusy {
                        self.snapshot = next; self.onStatus?(next.status)
                    }
                    for message in next.newMessages { await self.notify(message) }
                }
                do { try await Task.sleep(nanoseconds: 4_000_000_000) } catch { return }
            }
        }
        networkTask = Task { [weak self] in
            while !Task.isCancelled {
                if let self, !self.sleeping { await self.refreshNetwork() }
                do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            }
        }
        // Permissions and login startup remain explicit user choices.
        refreshLogin()
        refreshDeviceLaunch()
        Task { await refreshNotifications() }
    }
    func inspectSetup() {
        guard !demo, !setupBusy, !sending, !recoveryBusy, !sleeping, !recoveringFromSleep else { return }
        setupActive = true; setupBusy = true; setupReport = nil
        setupNotice = "正在检查设备，短信暂时暂停…"
        Task {
            defer { setupBusy = false }
            do {
                setupReport = try await engine.inspectDeviceSetup()
                setupNotice = setupReport?.detail ?? ""
            } catch { setupNotice = error.localizedDescription }
            snapshot = await engine.current()
        }
    }
    func applySetup(token: UUID, restoring: Bool) {
        guard !demo, !setupBusy, setupActive else { return }
        setupBusy = true; setupReport = nil; setupNotice = "正在备份并处理配置…"
        Task {
            defer { setupBusy = false }
            do { setupNotice = try await engine.applyDeviceSetup(token: token, restoring: restoring) }
            catch { setupNotice = error.localizedDescription }
            snapshot = await engine.current()
        }
    }
    func endSetup() {
        guard !setupBusy else { return }
        setupBusy = true
        Task {
            await engine.endDeviceSetup()
            setupReport = nil; setupActive = false; setupBusy = false
            setupNotice = "已退出初始化，短信后台已恢复。"
            snapshot = await engine.poll()
        }
    }
    func refreshNetwork() async {
        guard !demo, !networkRefreshing, !sleeping else { return }
        let generation = powerGeneration
        networkRefreshing = true
        defer { networkRefreshing = false }
        let directory = self.directory
        let values = await Task.detached(priority: .utility) {
            let network = NetworkMonitor.read()
            let counters = TrafficMonitor.read(names: network.links.filter(\.active).map(\.name))
            return (network, NetworkPriority.read(directory: directory), counters, ProcessInfo.processInfo.systemUptime, WakeLink.read())
        }.value
        guard !Task.isCancelled, !sleeping, generation == powerGeneration else { return }
        network = values.0; priority = values.1
        wakeLink = values.4
        if !recoveryNotice.isEmpty, wakeLink?.state == .ready, recoveryNotice != "模块网卡已取得本地地址" {
            recordRecovery("address-acquired")
            recoveryNotice = "模块网卡已取得本地地址"
        }
        traffic = await trafficTracker.sample(values.2, uptime: values.3)
    }
    func resetTraffic() {
        guard !demo else { return }
        Task {
            do { traffic = try await trafficTracker.reset() }
            catch { self.error = "清零失败：\(error.localizedDescription)" }
        }
    }
    func setNetworkPreference(_ preference: NetworkPreference?) {
        guard !demo, !networkBusy, !recoveryBusy else { return }
        networkBusy = true; networkNotice = "等待系统应用网络设置…"
        let directory = self.directory
        Task {
            defer { networkBusy = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    if let preference { try NetworkPriority.apply(preference, directory: directory) }
                    else { try NetworkPriority.restore(directory: directory) }
                }.value
                networkNotice = preference == nil ? "已恢复上次切换前的顺序" : "网络服务优先级已保存；实际出口请查看系统主接口，VPN/分流可能另行选择路径"
            } catch { networkNotice = error.localizedDescription }
            await refreshNetwork()
        }
    }
    func refreshLogin() {
        switch SMAppService.mainApp.status {
        case .enabled: loginStatus = "登录自动启动：已启用"
        case .requiresApproval: loginStatus = "登录自动启动：等待系统批准"
        case .notRegistered: loginStatus = "登录自动启动：未启用"
        case .notFound: loginStatus = "登录自动启动：应用位置或签名不可用"
        @unknown default: loginStatus = "登录自动启动：状态未知"
        }
    }
    func enableLogin() {
        guard !demo else { return }
        do { try SMAppService.mainApp.register(); refreshLogin() }
        catch { refreshLogin(); self.error = "后台启动注册失败：\(error.localizedDescription)" }
    }
    func disableLogin() {
        guard !demo else { return }
        Task {
            do { try await SMAppService.mainApp.unregister(); refreshLogin() }
            catch { self.error = "取消自动启动失败：\(error.localizedDescription)" }
        }
    }
    func send(to number: String, text: String, sim: String) async -> Bool {
        guard !demo else { error = "演示模式不会发送短信"; return false }
        guard !sleeping, !recoveringFromSleep, !recoveryBusy else { error = "正在恢复模块连接，请稍后再发送"; return false }
        guard !sending, !setupActive else { error = "初始化期间短信暂停，请先结束初始化"; return false }
        sending = true; error = ""
        defer { sending = false }
        do { snapshot = try await engine.send(to: number, text: text, expectedSIM: sim); return true }
        catch { self.error = error.localizedDescription; snapshot = await engine.current(); return false }
    }
    func notify(_ message: Message) async {
        guard notificationEnabled else { return }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
        let content = UNMutableNotificationContent()
        content.title = "收到短信"
        // Avoid putting private SMS bodies or verification codes on the lock screen.
        content.body = "点击查看；展开可快捷回复"
        content.categoryIdentifier = "incomingSMS"
        content.userInfo = ["messageID": message.id]
        content.sound = notificationSound ? .default : nil
        do { try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: message.id, content: content, trigger: nil)) }
        catch { self.error = "短信已保存，通知发送失败：\(error.localizedDescription)" }
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) { completionHandler([.banner, .list, .sound]) }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.content.userInfo["messageID"] as? String
        let text = (response as? UNTextInputNotificationResponse)?.userText
        let action = response.actionIdentifier
        Task { @MainActor in
            defer { completionHandler() }
            if let id { self.notificationMessageID = id }
            self.section = .sms
            if action == "reply", let id, let text {
                do {
                    let (peer, sim) = try await self.engine.replyTarget(id: id)
                    let sent = await self.send(to: peer, text: text, sim: sim)
                    let result = UNMutableNotificationContent()
                    result.title = sent ? "短信已提交给模块" : "短信回复未确认"
                    result.body = sent ? "送达尚未确认；可点击查看记录" : self.error
                    try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: result, trigger: nil))
                } catch { self.error = error.localizedDescription; self.onOpen?() }
            } else if action == UNNotificationDefaultActionIdentifier { self.onOpen?() }
        }
    }
    func stop() async {
        wakeTask?.cancel()
        networkTask?.cancel(); networkTask = nil; task?.cancel(); task = nil
        await engine.disconnect()
    }

    func releaseForSleep() {
        guard !demo, !sleeping else { return }
        powerGeneration += 1
        sleeping = true
        wakeTask?.cancel()
        pendingRecovery = recoverOnWake && !setupActive && !sending && !recoveryBusy && !networkBusy
            ? WakeRecovery(beforeSleep: wakeLink) : nil
        recoveryNotice = ""
        let previous = sleepTask
        sleepTask = Task {
            await previous?.value
            await engine.disconnect()
            await trafficTracker.suspend()
        }
    }

    func resumeAfterWake() {
        guard !demo, sleeping else { return }
        sleeping = false
        recoveringFromSleep = true
        let generation = powerGeneration
        let plan = pendingRecovery
        pendingRecovery = nil
        let cleanup = sleepTask
        wakeTask = Task {
            await cleanup?.value
            guard generation == powerGeneration, !sleeping else { return }
            recoveringFromSleep = false
            guard !Task.isCancelled else { return }
            await refreshNetwork()
            guard var plan, recoverOnWake, !Task.isCancelled else { return }
            recordRecovery("observing")
            let start = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled && !sleeping && recoverOnWake {
                let link = WakeLink.read()
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                switch plan.observe(link, elapsed: elapsed, busy: sending || setupActive || networkBusy || recoveryBusy) {
                case .stop:
                    recordRecovery(link?.state == .ready ? "ready-without-intervention" : "skipped")
                    return
                case .wait: break
                case .reconnect(let port):
                    let fallback = restartAfterReconnect
                    guard let ticket = await recover(port: port, reboot: false, allowFallback: fallback),
                          fallback, !Task.isCancelled else { return }
                    await waitForReconnect(ticket)
                    return
                }
                do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
            }
        }
    }

    private func waitForReconnect(_ ticket: ModemEngine.RecoveryTicket) async {
        let start = ProcessInfo.processInfo.systemUptime
        var fallback = RestartFallback()
        while !Task.isCancelled && !sleeping && recoverOnWake && restartAfterReconnect {
            let link = WakeLink.read()
            let decision = fallback.observe(link, elapsed: ProcessInfo.processInfo.systemUptime - start,
                                            busy: sending || setupActive || networkBusy || recoveryBusy)
            switch decision {
            case .wait: break
            case .stop: return
            case .restart(let port):
                _ = await recover(port: port, reboot: true, ticket: ticket)
                return
            }
            do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
        }
    }

    func manualRecovery(port: ModemPort, reboot: Bool) {
        guard canRecover, wakeLink?.port == port else { return }
        wakeTask?.cancel()
        wakeTask = Task { _ = await recover(port: port, reboot: reboot) }
    }

    private func recover(port: ModemPort, reboot: Bool, allowFallback: Bool = false,
                         ticket: ModemEngine.RecoveryTicket? = nil) async -> ModemEngine.RecoveryTicket? {
        guard !demo, !sleeping, !sending, !setupActive, !networkBusy, !recoveryBusy, !Task.isCancelled else { return nil }
        recoveryBusy = true
        recordRecovery(reboot ? "restart-check" : "usb-check")
        defer { recoveryBusy = false }
        recoveryNotice = reboot ? "正在请求模块重启…" : "正在重新连接 USB…"
        let generation = powerGeneration
        let offline: @Sendable () -> Bool = {
            guard let live = WakeLink.read() else { return false }
            return live.port == port && live.state == .inactive
        }
        var result: ModemEngine.RecoveryTicket?
        do {
            let message: String
            if reboot {
                message = try await engine.restartOfflineModem(registryID: port.registryID, after: ticket, stillOffline: offline)
            } else {
                let request = try await engine.reconnectUSB(registryID: port.registryID, allowFallback: allowFallback, stillOffline: offline)
                result = request
                message = request.message
            }
            if generation == powerGeneration {
                recoveryNotice = message
                recordRecovery(reboot ? "restart-attempted" : "usb-attempted")
            }
        } catch {
            if generation == powerGeneration {
                recoveryNotice = error.localizedDescription
                recordRecovery("stopped-before-request")
            }
        }
        await refreshNetwork()
        return result
    }
}
