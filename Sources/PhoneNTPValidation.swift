import AppKit
import ApplicationServices

/// The webpage is an independent NTP receipt recorder. A scheduled mirror click
/// is an optional convenience, not a prerequisite for obtaining a receipt.
final class PhoneNTPValidationController: NSObject {
    unowned let app: AppDelegate
    private(set) var isPreparing = false
    private var token = UUID()
    private var selectedEpoch: Double?
    private var syncInFlight = false
    private var target: TargetWindow?
    private var profile: DamaiRegionProfile?
    private var overlays: [NSWindow] = []
    private var ownControls: [NSControl] = []
    private var advancedPanel: NSStackView?
    private var webEnabled = false
    private var nextClockRefresh: UInt64 = 0
    private var nextResultPoll: UInt64 = 0
    private var resultInFlight = false
    private var receiptDeadline: UInt64 = 0
    private var lastReceiptID = ""
    private var matchedReceiptID: String?
    private var expectedTargetMs: Double?
    private var lastSent: (clockID: String, targetMs: Double, sentMs: Double)?
    private var runSettings: PhoneMinuteValidationSettings?
    private var runClockID: String?
    private let compensationSummary = NSTextField(labelWithString: "测试补偿：使用当前点击模式的提前补偿。")
    let inputReadiness = PhonePageInputReadiness()
    private var presenceInFlight = false
    private var nextPresencePoll: UInt64 = 0
    private var status = NSTextField(wrappingLabelWithString: "手机打开验时页，显示 NTP 已就绪后，再开始单击校验。")
    private var selection = NSTextField(labelWithString: "测试点击：默认镜像窗口中央的蓝色靶区，无需框选；也可调整。")
    private var address = NSTextField(labelWithString: "手机网址：点击‘打开手机验时页’获取。")
    private let diagnostics = NSTextField(wrappingLabelWithString: "测试后显示 Mac 发送时刻、输入路径延迟与测量说明。")

    init(app: AppDelegate) { self.app = app; super.init() }
    private static func time(_ epoch: Double) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai"); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f.string(from: Date(timeIntervalSince1970: epoch))
    }
    var phoneURL: String? {
        guard let server = app.server, server.isRunning, let port = server.boundPort else { return nil }
        let host = app.localIP()
        guard host != "本机局域网IP" else { return nil }
        return "http://\(host):\(port)"
    }

    func makePanel() -> NSView {
        let open = makeButton("① 打开手机验时页", #selector(openPage))
        let next = makeButton("② 下一整分单击校验", #selector(startNextMinute))
        let selected = makeButton("按所设整分校验", #selector(startSelected))
        let read = makeButton("读取收到时刻", #selector(readResult))
        let pick = makeButton("调整测试位置（可选）", #selector(selectTarget))
        let receipt = makeButton("挂单回执复盘…", #selector(reviewReceipt))
        let copy = makeButton("复制手机网址", #selector(copyAddress))
        ownControls = [open, next, selected, read, pick, receipt, copy]
        let first = NSStackView(views: [open, next, copy]); first.orientation = .horizontal; first.spacing = 8
        let second = NSStackView(views: [selected, read, pick, receipt]); second.orientation = .horizontal; second.spacing = 8
        for field in [selection, address, compensationSummary, status, diagnostics] {
            field.font = .systemFont(ofSize: 12); field.textColor = .secondaryLabelColor
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        address.isSelectable = true; address.setAccessibilityIdentifier("phone.ntp.address")
        selection.setAccessibilityIdentifier("phone.ntp.selection")
        compensationSummary.setAccessibilityIdentifier("phone.ntp.compensation")
        status.preferredMaxLayoutWidth = 825; status.setAccessibilityIdentifier("phone.ntp.result")
        diagnostics.preferredMaxLayoutWidth = 825; diagnostics.setAccessibilityIdentifier("phone.ntp.diagnostics")
        let details = NSStackView(views: [second, selection, diagnostics])
        details.orientation = .vertical; details.alignment = .leading; details.spacing = 7
        advancedPanel = details
        let stack = NSStackView(views: [first, address, compensationSummary, status, details])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 7
        return stack
    }
    func addAdvancedViews(_ views: [NSView]) { views.forEach { advancedPanel?.addArrangedSubview($0) } }
    private func makeButton(_ title: String, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action); b.bezelStyle = .rounded; return b
    }
    @objc func openPage() {
        prepareWeb(showInstructions: true)
    }
    func prepareWeb(showInstructions: Bool) {
        guard !app.normalBusy, !app.damai.isActive, !app.serverStarting else { return }
        let id = UUID(); token = id; isPreparing = true; syncInFlight = true
        expectedTargetMs = nil; lastReceiptID = ""; matchedReceiptID = nil; receiptDeadline = 0
        setBusy(true); status.stringValue = "正在开启网页并取得 NTP 时间…"
        app.launchServer { [weak self] result in
            guard let self, self.token == id, self.isPreparing else { return }
            if case .failure(let error) = result { self.failed(error.localizedDescription); return }
            self.app.synchronizeClock { [weak self] snapshot in
                guard let self, self.token == id, self.isPreparing else { return }
                self.isPreparing = false; self.syncInFlight = false; self.webEnabled = true
                self.setBusy(false); self.updateAddress()
                if let snapshot {
                    do { try self.publishClock(snapshot, id: "web-" + UUID().uuidString) }
                    catch { self.status.stringValue = error.localizedDescription }
                } else {
                    self.status.stringValue = "网页已开启，但 NTP 授时失败；网页会明确显示未就绪，不能给出 NTP 点击时刻。稍后自动重试。"
                    self.nextClockRefresh = PrecisionClock.nowNs() + 10_000_000_000
                }
                if showInstructions { self.showAddress() }
                self.app.writeJSON(["phoneURL":self.phoneURL ?? "", "clock":self.app.server?.clockMetadata ?? [:]], name:"phone-web-service.json")
            }
        }
    }
    private func publishClock(_ snapshot: NetworkTimeSnapshot, id: String) throws {
        guard snapshot.isUsable(), let server = app.server, server.isRunning else {
            throw ClickEngineError.invalid("NTP 时间尚未就绪，请重新授时。")
        }
        try server.useTimeReference(CalibrationTimeReference(id: id, epochMs: snapshot.referenceEpoch*1000,
            monoNs: snapshot.referenceMonoNs, uncertaintyMs: snapshot.baseUncertaintyMs,
            validityMs: snapshot.validitySeconds*1000, driftPPM: snapshot.driftPPM, source: snapshot.sourceSummary))
        nextClockRefresh = PrecisionClock.nowNs() + 30_000_000_000
        if lastReceiptID.isEmpty && expectedTargetMs == nil {
            status.stringValue = "Mac NTP 已就绪。在手机打开下方网址，页面自动校时；点击蓝色区域即可立即看到收到的北京时间。整分测试无需先做锚定或 30 次采样。"
        }
    }
    private func updateAddress() {
        address.stringValue = phoneURL.map { "手机网址：\($0)（请在手机地址栏打开，保持本软件运行）" }
            ?? "未找到局域网地址；请连接 Wi-Fi 后重新打开手机验时页。"
    }
    @objc private func copyAddress() {
        guard let url = phoneURL else { openPage(); return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(url, forType: .string)
        status.stringValue = "手机网址已复制：\(url)；Mac 与 iPhone 使用同一 Wi-Fi。"
    }
    private func showAddress() {
        guard let url = phoneURL else { return }
        let a = NSAlert(); a.messageText = "在手机打开 NTP 点击验时页"
        a.informativeText = "1. Mac 和 iPhone 连同一个 Wi-Fi。\n2. 在手机浏览器地址栏打开下方网址，等页面显示‘NTP 已就绪’。\n3. 保持网页前台，锁定实体 iPhone，在 Mac 连接 iPhone 镜像。\n4. 点‘下一整分单击校验’；默认点击镜像中央蓝色靶区，收到时刻会立即显示并回传。\n\n\(url)\n\n请复制这个局域网地址。127.0.0.1 在手机上指向手机自身。"
        let field = NSTextField(string: url); field.isEditable = false; field.isSelectable = true
        field.frame = NSRect(x: 0, y: 0, width: 410, height: 26); a.accessoryView = field
        a.addButton(withTitle: "复制手机网址"); a.addButton(withTitle: "在 Mac 预览"); a.addButton(withTitle: "关闭")
        let response = a.runModal()
        if response == .alertFirstButtonReturn { copyAddress() }
        else if response == .alertSecondButtonReturn { NSWorkspace.shared.open(URL(string: url)!) }
    }
    @objc private func selectTarget() {
        guard !app.normalBusy, !app.damai.isActive else { return }
        for screen in NSScreen.screens {
            let window = OverlayWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isOpaque = false; window.backgroundColor = .clear; window.level = .screenSaver
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]; window.isReleasedWhenClosed = false
            let view = SelectView(frame: CGRect(origin: .zero, size: screen.frame.size))
            view.regionName = "可选：手机验时页的蓝色靶区（与大麦三区独立）"
            view.finish = { [weak self] rect in self?.finishSelection(rect) }
            window.contentView = view; overlays.append(window); window.makeKeyAndOrderFront(nil); window.makeFirstResponder(view)
        }
    }
    private func finishSelection(_ rect: CGRect?) {
        overlays.forEach { $0.orderOut(nil) }; overlays.removeAll()
        guard let rect, rect.width >= 12, rect.height >= 12 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now()+0.12) { [weak self] in
            guard let self, !self.app.normalBusy, !self.app.damai.isActive else { return }
            guard let t = self.mirrorWindows().first(where: { $0.frame.contains(rect) }) else {
                self.app.fail("请框选 iPhone 镜像里验时网页的蓝色区域。"); return
            }
            self.target = t; self.profile = DamaiRegionProfile(regions: [rect, rect, rect], windowFrame: t.frame)
            self.selection.stringValue = String(format: "测试位置：镜像窗口内 x %.0f / y %.0f · %.0f × %.0f 点；与大麦三区独立。", rect.minX-t.frame.minX, rect.minY-t.frame.minY, rect.width, rect.height)
            self.app.window.makeKeyAndOrderFront(nil); NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }
    private func mirrorWindows() -> [TargetWindow] {
        windowList().filter { ($0[kCGWindowLayer as String] as? Int ?? -1) == 0 && ($0[kCGWindowAlpha as String] as? Double ?? 1) > 0.05 }
            .compactMap(metadata).filter { NSRunningApplication(processIdentifier: $0.pid)?.bundleIdentifier == "com.apple.ScreenContinuity" && PhoneMinuteValidationPolicy.defaultPoint(in: $0.frame) != nil }
    }
    private func resolvedTarget() -> (TargetWindow, CGPoint)? {
        let windows = mirrorWindows()
        if let old = target, let profile, let current = windows.first(where: { $0.id == old.id && $0.pid == old.pid }),
           let mapped = profile.mappedRegions(to: current.frame), let region = mapped[0] {
            return (current, CGPoint(x: region.midX, y: region.midY))
        }
        guard windows.count == 1, let current = windows.first,
              let point = PhoneMinuteValidationPolicy.defaultPoint(in: current.frame) else { return nil }
        return (current, point)
    }
    @objc private func startNextMinute() { requestStart(atSelectedMinute: false) }
    @objc private func startSelected() { requestStart(atSelectedMinute: true) }
    @objc private func readResult() { readLatestResult(showEmpty: true) }
    @objc private func reviewReceipt() {
        guard !app.normalBusy, !app.damai.isActive else { return }
        BusinessReceiptReview.present(reportDirectory: app.reports, defaultTargetEpoch: app.targetField.dateValue.timeIntervalSince1970) { [weak self] url in
            self?.app.log("挂单回执复盘已保存：\(url.lastPathComponent)；不自动改变点击补偿。")
        }
    }
    private func requestStart(atSelectedMinute: Bool) {
        guard !app.normalBusy, !app.damai.isActive, !app.serverStarting else { return }
        guard AXIsProcessTrusted() else { app.fail("整分单击需要当前 App 的辅助功能权限；网页单独记时不需要这项权限。"); return }
        guard resolvedTarget() != nil else { app.fail("请先连接 Mac 的 iPhone 镜像，并让手机验时网页保持前台。默认点击镜像中央蓝色区域，无需框选。"); return }
        guard app.window.makeFirstResponder(nil) else { return }
        let settings: PhoneMinuteValidationSettings
        do { settings = try selectedSettings() }
        catch { app.fail(error.localizedDescription); return }
        runSettings = settings; runClockID = nil
        let requested = atSelectedMinute ? app.targetField.dateValue.timeIntervalSince1970 : nil
        let id = UUID(); token = id; isPreparing = true; syncInFlight = true; lastSent = nil
        expectedTargetMs = nil; lastReceiptID = ""; matchedReceiptID = nil; receiptDeadline = 0
        setBusy(true); status.stringValue = "正在准备 NTP 整分单击…；Esc 可取消。"
        app.launchServer { [weak self] result in
            guard let self, self.token == id, self.isPreparing else { return }
            if case .failure(let error) = result { self.failed(error.localizedDescription); return }
            self.webEnabled = true; self.updateAddress()
            self.app.synchronizeClock { [weak self] snapshot in
                guard let self, self.token == id, self.isPreparing else { return }
                self.syncInFlight = false
                guard let snapshot else { self.failed("NTP 授时失败；未发送测试点击。"); return }
                let now = snapshot.utcEpoch()
                do {
                    let epoch = try requested.map { try PhoneMinuteValidationPolicy.selectedMinute($0, now: now, settings: settings) }
                        ?? PhoneMinuteValidationPolicy.nextMinute(after: now,
                            minimumLead: max(10, settings.minimumTargetLead(minimumPressLead: 5)), settings: settings)
                    guard settings.hasDispatchLead(targetEpoch: epoch, now: now, minimumLead: 5) else {
                        self.failed("距离补偿后的首次按下不足 5 秒。请选择更晚的整分，或点‘下一整分单击校验’。"); return
                    }
                    self.selectedEpoch = epoch; self.app.targetField.dateValue = Date(timeIntervalSince1970: epoch)
                    if epoch-now <= 45 { self.arm(snapshot, epoch: epoch, id: id) }
                    else { self.status.stringValue = "等待 \(Self.time(epoch))；临近 25 秒重新授时。手机保持验时网页前台。Esc 可取消。" }
                } catch { self.failed(error.localizedDescription) }
            }
        }
    }
    func tick() {
        let now = PrecisionClock.nowNs()
        ownControls.forEach { $0.isEnabled = !app.normalBusy && !app.damai.isActive }
        if isPreparing || (app.engine.isRunning && app.currentMode == "phone-ntp-validation"), let settings = runSettings {
            compensationSummary.stringValue = String(format: "本轮补偿已冻结：%@ %+.3f 毫秒（正数提前，负数延后）。", settings.source, settings.compensationMs)
        } else if let settings = try? selectedSettings() {
            compensationSummary.stringValue = String(format: "下次测试使用：%@ %+.3f 毫秒（正数提前，负数延后；填 0 测原始延迟）。", settings.source, settings.compensationMs)
        } else { compensationSummary.stringValue = "提前补偿无效；请填写 −5000～5000 毫秒的有效数字。" }
        if app.engine.isRunning, app.currentMode == "phone-ntp-validation", now >= nextPresencePoll {
            nextPresencePoll = now + 300_000_000; checkPhonePresence()
        }
        if isPreparing, !syncInFlight, let epoch = selectedEpoch, let snapshot = app.networkTime,
           epoch-snapshot.utcEpoch(atMonoNs: now) <= 25 {
            syncInFlight = true; let id = token
            app.synchronizeClock { [weak self] snapshot in
                guard let self, self.token == id, self.isPreparing else { return }
                guard let snapshot else { self.failed("临近整分的 NTP 授时失败；未发送点击。"); return }
                self.arm(snapshot, epoch: epoch, id: id)
            }
        }
        guard webEnabled, app.server?.isRunning == true, !isPreparing, !app.damai.isActive else { return }
        if receiptDeadline > 0, now > receiptDeadline {
            receiptDeadline = 0; expectedTargetMs = nil
            status.stringValue = "已发出测试点击，但 15 秒内未读到对应手机回执。请确认手机网页保持前台、NTP 已就绪，且镜像中央是蓝色靶区；也可调整测试位置后重试。"
        }
        if now >= nextResultPoll {
            nextResultPoll = now + 500_000_000; readLatestResult(showEmpty: false)
        }
        guard !app.normalBusy, now >= nextClockRefresh, now > receiptDeadline, !syncInFlight else { return }
        syncInFlight = true; let id = token
        app.synchronizeClock { [weak self] snapshot in
            guard let self, self.token == id else { return }
            self.syncInFlight = false
            guard self.webEnabled, !self.isPreparing, !self.app.normalBusy, !self.app.damai.isActive else { return }
            if let snapshot { try? self.publishClock(snapshot, id: "web-" + UUID().uuidString) }
            else { self.nextClockRefresh = PrecisionClock.nowNs() + 10_000_000_000 }
        }
    }
    private func arm(_ snapshot: NetworkTimeSnapshot, epoch: Double, id: UUID) {
        syncInFlight = true
        guard let settings = runSettings, snapshot.isUsable(), settings.hasDispatchLead(targetEpoch: epoch, now: snapshot.utcEpoch(), minimumLead: 5),
              let server = app.server, server.isRunning, resolvedTarget() != nil else {
            failed("授时或镜像窗口无效；未发送点击。请连接镜像后重试。"); return
        }
        let run = UUID().uuidString
        runClockID = run
        do { try publishClock(snapshot, id: run) } catch { failed(error.localizedDescription); return }
        let body: [String: Any] = ["runId": run, "clockId": run, "timeBasis": "ntp-utc", "targetsMs": [epoch*1000],
                                  "compensationMs": settings.compensationMs, "label": String(format: "NTP 整分单击验时 · 补偿 %+.3f 毫秒", settings.compensationMs)]
        app.api("/test-plan", body: body) { [weak self] response in
            guard let self, self.token == id, self.isPreparing else { return }
            guard response != nil, response?["error"] == nil else { self.failed("整分目标发布失败；未发送点击。"); return }
            self.status.stringValue = "目标：\(Self.time(epoch))。等待手机网页 NTP 就绪；手机网址 \(self.phoneURL ?? "请重新打开验时页")。"
            self.awaitPhoneClock(snapshot, epoch: epoch, id: id, run: run)
        }
    }
    private func awaitPhoneClock(_ snapshot: NetworkTimeSnapshot, epoch: Double, id: UUID, run: String) {
        guard token == id, isPreparing else { return }
        guard let settings = runSettings, settings.hasDispatchLead(targetEpoch: epoch, now: snapshot.utcEpoch(), minimumLead: 2) else {
            failed("手机验时页未就绪，已取消且未点击。请在手机打开下方局域网网址，看到 NTP 已就绪后，再点‘下一整分单击校验’。"); return
        }
        app.api("/simple-status") { [weak self] response in
            guard let self, self.token == id, self.isPreparing else { return }
            if let response, response["clockId"] as? String == run, response["clockFresh"] as? Bool == true,
               response["phoneReady"] as? Bool == true {
                let local = response["clockUncertaintyEstimateMs"] as? Double ?? .infinity
                guard local + snapshot.estimatedUncertaintyMs() <= 100 else {
                    self.failed("手机与 NTP 合计校时不确定度超过 100 毫秒；未点击。请改善网络后重试。"); return
                }
                guard let (target, point) = self.resolvedTarget() else { self.failed("未找到已连接的 iPhone 镜像；未点击。"); return }
                guard settings.hasDispatchLead(targetEpoch: epoch, now: snapshot.utcEpoch()) else {
                    self.failed("手机就绪响应到达太晚，本次未点击。请重新选择下一整分。"); return
                }
                let config = ClickConfiguration(targetWallEpoch: epoch, point: point, frequencyHz: 1, count: 1, compensationMs: settings.compensationMs, holdMs: settings.holdMs)
                do {
                    self.isPreparing = false; self.syncInFlight = false; self.expectedTargetMs = epoch*1000
                    self.inputReadiness.requirePhone(verifiedAt: PrecisionClock.nowNs())
                    self.receiptDeadline = PrecisionClock.nowNs() + UInt64(max(0, settings.receiptDeadlineEpoch(for: epoch)-snapshot.utcEpoch())*1e9)
                    try self.app.begin(config, target: target, mode: "phone-ntp-validation", networkSnapshot: snapshot)
                    self.app.currentRunID = run; self.app.phoneRunClockID = run
                    self.status.stringValue = "已就绪：目标 \(Self.time(epoch))；本轮使用\(settings.source) \(settings.compensationMs) 毫秒。计划抬起 \(Self.time(settings.plannedUpEpoch(for: epoch)))；网页仍与原整分目标比较早晚。Esc 可取消。"
                } catch { self.failed(error.localizedDescription) }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now()+0.3) { [weak self] in self?.awaitPhoneClock(snapshot, epoch: epoch, id: id, run: run) }
            }
        }
    }
    func clickFinished(sentEpochMs: Double?, targetMs: Double, clockID: String?, reason: String) {
        inputReadiness.stop()
        lastReceiptID = ""
        if let sentEpochMs, let clockID { lastSent = (clockID, targetMs, sentEpochMs) }
        if sentEpochMs == nil {
            status.stringValue = "本次未发出完整点击：\(reason)。网页仍可单独记录有效 NTP 收到时刻。"
            receiptDeadline = 0; expectedTargetMs = nil
        } else {
            status.stringValue = "Mac 已发出：\(Self.time(sentEpochMs!/1000))；正在读取手机收到时刻…"
            receiptDeadline = PrecisionClock.nowNs() + 15_000_000_000
        }
        readLatestResult(showEmpty: false)
    }
    func readLatestResult(showEmpty: Bool) {
        guard !resultInFlight, app.server?.isRunning == true else {
            if showEmpty, app.server?.isRunning != true { status.stringValue = "请先点‘打开手机验时页’。" }
            return
        }
        resultInFlight = true
        let requestedToken = token
        app.api("/simple-phone-click") { [weak self] result in
            guard let self else { return }; self.resultInFlight = false
            guard self.token == requestedToken, !self.isPreparing else { return }
            guard let result, result["hasResult"] as? Bool == true else {
                if showEmpty { self.status.stringValue = "尚无收到时刻。请在手机打开验时页，等 NTP 就绪后点击蓝色区域；也可运行下一整分单击。" }
                return
            }
            let id = result["id"] as? String ?? ""
            if !showEmpty, let expected = self.expectedTargetMs,
               (abs((result["targetMs"] as? Double ?? .infinity)-expected) > 0.01 || result["clockId"] as? String != self.app.phoneRunClockID) { return }
            guard showEmpty || id != self.lastReceiptID else { return }
            self.lastReceiptID = id; self.consumeSimpleReceipt(result)
        }
    }
    private func consumeSimpleReceipt(_ json: [String: Any]) {
        guard let target = json["targetMs"] as? Double, let received = json["receivedMs"] as? Double,
              json["clockValidAtEvent"] as? Bool == true, json["timeBasis"] as? String == "ntp-utc" else {
            status.stringValue = "网页回执缺少有效 NTP 时间；本次不能作为到点校验。"; return
        }
        let error = received-target
        var text = "目标整分：\(Self.time(target/1000))\n手机收到：\(Self.time(received/1000))\n"
        text += String(format: "相对整分：%@ %.3f 毫秒", error >= 0 ? "晚" : "早", abs(error))
        if let uncertainty = json["totalUncertaintyEstimateMs"] as? Double {
            text += String(format: "；估计校时不确定度 ±%.3f 毫秒", uncertainty)
        }
        var saved = json
        let baseResult = text
        var appliedText = ""
        if let sent = lastSent, sent.clockID == json["clockId"] as? String, abs(sent.targetMs-target) < 0.01,
           received >= sent.sentMs-5, matchedReceiptID == nil || matchedReceiptID == json["id"] as? String {
            matchedReceiptID = json["id"] as? String
            if runClockID == json["clockId"] as? String, let settings = runSettings {
                appliedText = String(format: "\n本轮已用补偿：%@ %+.3f 毫秒。", settings.source, settings.compensationMs)
                text += appliedText
                saved["appliedCompensationMs"] = settings.compensationMs
                saved["compensationSource"] = settings.source
                saved["plannedSendMs"] = settings.plannedUpEpoch(for: target/1000)*1000
            }
            text += "\nMac 发出：\(Self.time(sent.sentMs/1000))"
            text += String(format: "；发送→网页回调 %.3f 毫秒", received-sent.sentMs)
            receiptDeadline = 0; expectedTargetMs = nil
        } else {
            text += "\n网页独立记录；本条未匹配 Mac 发送记录，不能确认应用了补偿。"
        }
        text += "\n终点为网页触摸回调；结果回传时间不计入，不代表券商或大麦受理时间。"
        status.stringValue = baseResult + appliedText
        diagnostics.stringValue = text
        app.calibrationLabel.isHidden = true
        app.writeJSON(saved, name: "phone-ntp-validation-latest.json"); app.log(text)
    }
    /// Kept for old reports; new receipts do not require a matched Mac send.
    func consumeSummary(_ json: [String: Any]) {
        readLatestResult(showEmpty: true)
    }
    func pauseWebClock() {
        webEnabled = false; token = UUID(); syncInFlight = false
    }
    private func selectedSettings() throws -> PhoneMinuteValidationSettings {
        if app.regionMode?.selectedSegment == 2 {
            return try PhoneMinuteValidationSettings(compensationText: app.damai.compensation.stringValue, source: "大麦整分首击提前")
        }
        return try PhoneMinuteValidationSettings(compensationText: app.compensationField.stringValue,
            source: app.regionMode?.selectedSegment == 1 ? "双区域提前补偿" : "单区域提前补偿")
    }
    func cancel() {
        overlays.forEach { $0.orderOut(nil) }; overlays.removeAll()
        let wasPreparing = isPreparing
        inputReadiness.invalidate()
        token = UUID(); isPreparing = false; syncInFlight = false; selectedEpoch = nil
        receiptDeadline = 0; expectedTargetMs = nil
        if wasPreparing {
            setBusy(false); status.stringValue = "已取消整分测试；未发出的点击不会补发。网页仍可单独记时。"
        }
    }
    private func checkPhonePresence() {
        guard !presenceInFlight else { return }
        presenceInFlight = true; let run = app.currentRunID
        app.api("/simple-status") { [weak self] response in
            guard let self else { return }; self.presenceInFlight = false
            guard self.app.engine.isRunning, self.app.currentMode == "phone-ntp-validation", self.app.currentRunID == run else { return }
            if let response, response["phoneReady"] as? Bool == true,
               response["clockFresh"] as? Bool == true, response["clockId"] as? String == self.app.phoneRunClockID {
                self.inputReadiness.requirePhone(verifiedAt: PrecisionClock.nowNs())
            } else {
                self.inputReadiness.invalidate(); self.app.stop()
                self.status.stringValue = "手机验时页离开前台、失去连接或校时过期，本次已停止；请保持蓝色验时页前台后重试。"
            }
        }
    }
    private func failed(_ text: String) {
        token = UUID(); isPreparing = false; syncInFlight = false; selectedEpoch = nil; receiptDeadline = 0
        setBusy(false); status.stringValue = text; app.log(text); app.fail(text)
    }
    private func setBusy(_ busy: Bool) {
        app.controls.forEach { $0.isEnabled = !busy }; app.startButton.isEnabled = !busy; app.stopButton.isEnabled = busy
        if busy, app.activity == nil {
            app.activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "NTP 手机整分校验")
        } else if !busy, let activity = app.activity {
            ProcessInfo.processInfo.endActivity(activity); app.activity = nil
        }
        app.updateRegionControls()
    }
}
