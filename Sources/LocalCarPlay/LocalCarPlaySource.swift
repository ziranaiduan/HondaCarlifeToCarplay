// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import UIKit
import SwiftUI

/// Where a start attempt currently is, so the home screen can say which step
/// it is stuck on instead of only showing a spinner. Updated at the existing
/// transitions in `LocalCarPlaySource`; kept after a failure for diagnosis.
enum CarPlayStartupStage: String {
    case identityPreflight
    case iap2Link
    case authentication
    case identification
    case waitingControl
    case waitingFirstFrame
    case ready

    var title: String {
        switch self {
        case .identityPreflight: return "检查身份文件"
        case .iap2Link: return "建立 iAP2 链路"
        case .authentication: return "配件认证"
        case .identification: return "配件识别"
        case .waitingControl: return "等待 CarPlay 控制连接"
        case .waitingFirstFrame: return "等待首帧画面"
        case .ready: return "画面已就绪"
        }
    }

    var hint: String {
        switch self {
        case .identityPreflight:
            return "正在确认本机配件身份文件齐全；缺失时无法通过配件认证。"
        case .iap2Link:
            return "正在与 iOS 建立本机配件链路；长时间停在这里多为系统未弹出或未确认“连接 CarPlay 车载”。"
        case .authentication:
            return "iAP2 已连接，正在等待 iOS 接受配件认证；卡住通常是身份文件与证书不匹配。"
        case .identification:
            return "认证已通过，正在等待 iOS 接受配件识别信息。"
        case .waitingControl:
            return "识别已通过，正在等待系统本机 CarPlay 控制连接到达。"
        case .waitingFirstFrame:
            return "控制连接已建立，正在协商会话并等待第一帧真实画面。"
        case .ready:
            return "已收到真实画面。"
        }
    }

    /// Maps `SameDeviceProbe` stage messages onto the coarse startup stages.
    static func fromProbeMessage(_ message: String) -> CarPlayStartupStage? {
        if message.contains("控制连接已建立") { return .waitingFirstFrame }
        if message.contains("已接受配件识别") || message.contains("等待 CarPlay 可用") {
            return .waitingControl
        }
        if message.contains("已接受配件认证") { return .identification }
        if message.contains("等待配件认证") { return .authentication }
        if message.contains("iAP2") { return .iap2Link }
        return nil
    }
}

/// Desktop-first acceptance: a real, decrypted CarPlay stream, not a rendered imitation.
@MainActor
final class LocalCarPlaySource: ObservableObject {
    @Published private(set) var isActive = false
    @Published private(set) var isReady = false
    @Published private(set) var status = "先在桌边测试本机 CarPlay，不需要连接汽车。"
    @Published private(set) var frames = 0
    @Published private(set) var failure: String?
    /// Set when the bundled MFi identity files are absent, so the home screen can explain
    /// the problem and the next step before the user ever taps start.
    @Published private(set) var identityProblem: String?
    /// Current (or, after a failure, last reached) startup stage for the home-screen hint.
    @Published private(set) var startupStage: CarPlayStartupStage?
    let surface = H264Surface()
    let bridge = CarPlayVideoBridge()
    let audioBridge = CarLifeUSBAudioBridge()
    var audioRoute: CarLifeAudioRoute = .bluetooth
    var onNowPlaying: ((IAP2NowPlayingState) -> Void)?
    private let receiver = LocalNativeReceiver()
    private let probe = SameDeviceProbe()
    private let keepAlive = BackgroundKeepAlive()
    @Published private(set) var backgroundIsRunning = false
    @Published private(set) var previewIsPaused = false
    private var run = UUID()
    private var address = ""
    private var totalFrames = 0
    private var readinessPolling = false
    /// Bounded restart budget. A successful picture clears it.
    private var recovery = CarLifeSourceRecoveryPolicy()
    private var restartScheduled = false
    /// True from the moment a recoverable stop is scheduled until the restart completes.
    /// `ProbeModel` reads this so a source restart never closes the head unit's channels.
    private(set) var isRecovering = false
    private var lastStart: (ssid: String, password: String, channel: UInt8, background: Bool)?
    private let previewGate = PreviewFrameGate()
    private var streamReadiness = CarPlaySourceFrameReadiness()
    var onLog: ((String) -> Void)?
    var onReadyChanged: ((Bool) -> Void)?
    var onStopped: (() -> Void)?
    /// A recoverable stop: the car link must keep running while the source restarts.
    var onRestarting: ((String) -> Void)?
    /// The iPhone's current route guidance, joined from 0x5201/0x5202/0x5204.
    @Published private(set) var routeState = IAP2RouteState()
    /// Called whenever the route changes so the CarLife side can forward guidance.
    var onRouteChanged: ((IAP2RouteState) -> Void)?

    init() {
        identityProblem = AccessoryIdentityStore.bundledIdentityProblem()
        keepAlive.onLog = { [weak self] line in
            DispatchQueue.main.async { [weak self] in self?.onLog?(line) }
        }
        audioBridge.onLog = { [weak self] line in DispatchQueue.main.async { self?.onLog?(line) } }
        probe.onNowPlaying = { [weak self] state in self?.onNowPlaying?(state) }
        surface.onFrameEnqueued = { [weak self] in self?.checkDisplayReady() }
        surface.onLog = { [weak self] in self?.onLog?($0) }
        surface.onTouches = { [weak self] points in self?.receiver.touches(source: "phone", points) }
        surface.onKeyframeNeeded = { [weak self] _ in self?.receiver.requestKeyFrame() }
        bridge.onKeyframeNeeded = { [weak receiver] in receiver?.requestKeyFrame() }
    }
    func start(ssid: String, password: String, channel: UInt8, backgroundEnabled: Bool = true) {
        guard !isActive else { return }
        startupStage = .identityPreflight
        // Preflight: without the identity files the accessory handshake can never succeed.
        // Fail here with the reason on screen instead of silently into the diagnostics log.
        identityProblem = AccessoryIdentityStore.bundledIdentityProblem()
        if let identityProblem {
            fail(identityProblem)
            return
        }
        lastStart = (ssid, password, channel, backgroundEnabled)
        // A user start begins a new budget; only an automatic restart keeps counting.
        recovery.reset()
        startNow(ssid: ssid, password: password, channel: channel, backgroundEnabled: backgroundEnabled)
    }
    /// An automatic restart calls this directly. `teardownRun()` deliberately leaves the restart
    /// budget alone: routing a restart through `stop()` would clear it, so the storm cap that
    /// the 0.6.0 log needed would never apply.
    private func startNow(ssid: String, password: String, channel: UInt8, backgroundEnabled: Bool) {
        startupStage = .identityPreflight
        do {
            guard let address = ReceiverConfiguration.wifiIPv4Address() else { throw SourceStartError.wifiUnavailable }
            var config = ReceiverConfiguration(address: address, ssid: ssid, password: password, deviceID: ReceiverConfiguration.persistentDeviceID())
            config.wifiChannel = channel
            config.audioEnabled = audioRoute == .usbPCM
            probe.nowPlayingEnabled = config.audioEnabled
            do { try config.validate() }
            catch { throw SourceStartError.wifiUnavailable }
            // Automatic recovery already has these credentials in memory. Do not write a
            // WhenUnlocked keychain item while the phone is locked and fail an otherwise
            // recoverable CarPlay session with errSecInteractionNotAllowed.
            if recovery.attempts == 0 { try WiFiCredentials.save(password, for: ssid) }
            let identity: AccessoryIdentity
            do { identity = try AccessoryIdentityStore.loadFromBundle() }
            catch { throw SourceStartError.identityMissing(error.localizedDescription) }
            // Constructor proves the bundled P-256 key matches the certificate before opening sockets.
            teardownRun(preserveBackground: backgroundEnabled)
            let epoch = UUID(); run = epoch
            if config.audioEnabled {
                audioBridge.begin(epoch)
                receiver.onUSBAudio = { [weak audioBridge] descriptor, buffer, stamp in
                    audioBridge?.append(descriptor, buffer, timestampMicros: stamp, epoch: epoch)
                }
                receiver.onUSBAudioEnd = { [weak audioBridge] id in audioBridge?.end(id, epoch: epoch) }
            } else {
                audioBridge.stop(); receiver.onUSBAudio = nil; receiver.onUSBAudioEnd = nil
            }
            self.address = address
            if backgroundEnabled { backgroundIsRunning = keepAlive.start() }
            isActive = true; isReady = false; frames = 0; failure = nil
            startupStage = .iap2Link
            status = "正在建立本机 CarPlay；系统弹出“连接 CarPlay 车载”时请点连接。"
            previewGate.reset()
            let gate = previewGate, bridge = bridge
            receiver.onLog = { [weak self] line in guard let self, self.run == epoch else { return }; self.onLog?(line) }
            receiver.onStopReason = { [weak self] reason in
                guard let self, self.run == epoch, self.isActive else { return }
                self.stopped(reason)
            }
            receiver.onListening = { [weak self] port in
                guard let self, self.run == epoch, self.isActive else { return }
                var listening = config; listening.port = port
                self.startupStage = .iap2Link
                self.onLog?("carplay_accessory_probe_start port=\(port)")
                self.probe.start(configuration: listening, identity: identity)
            }
            receiver.onControlConnected = { [weak self] in
                guard let self, self.run == epoch else { return }
                self.startupStage = .waitingFirstFrame
                self.probe.didConnectControl()
            }
            receiver.onVideo = { [weak self] data, codec in
                guard let units = try? AnnexB.units(in: data) else { return }
                bridge.append(data, codec: codec, parsedUnits: units)
                let ticket = gate.admit(keyframe: units.contains { codec.isRandomAccess($0) })
                DispatchQueue.main.async { [weak self] in
                    defer { if let ticket { gate.finish(ticket) } }
                    guard let self, self.run == epoch, self.isActive else { return }
                    if !self.isReady { self.observeBackgroundFrame(data, codec: codec) }
                    guard ticket != nil else { return }
                    do {
                        try self.surface.enqueue(accessUnit: data, codec: codec, parsedUnits: units)
                        self.totalFrames += 1
                        if self.totalFrames == 1 || self.totalFrames % 30 == 0 { self.frames = self.totalFrames }
                    } catch {
                        self.onLog?("carplay_preview_error \(error.localizedDescription)")
                        self.receiver.requestKeyFrame()
                    }
                }
            }
            probe.onLog = { [weak self] line in guard let self, self.run == epoch else { return }; self.onLog?(line) }
            probe.onRouteChanged = { [weak self] state in
                guard let self, self.run == epoch else { return }
                self.routeState = state
                self.onRouteChanged?(state)
            }
            probe.onStage = { [weak self] stage in
                guard let self, self.run == epoch, !self.isReady else { return }
                self.status = stage
                if let mapped = CarPlayStartupStage.fromProbeMessage(stage) {
                    self.startupStage = mapped
                }
            }
            probe.onFinished = { [weak self] message in
                guard let self, self.run == epoch else { return }
                if message.contains("未收到 CarPlay 控制连接") {
                    self.stopped(.accessoryTimeout("配件认证已完成，但系统本机连接尚未到达"))
                } else if message.contains("拒绝了配件") {
                    self.stopped(.accessoryRejected(message))
                } else { self.stopped(.accessoryFailed(message)) }
            }
            receiver.start(configuration: config, identity: identity)
            onLog?("carplay_source_start size=1280x720 fps=30 channel=\(channel) audio=\(config.audioEnabled ? "usb_pcm" : "phone")")
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                guard let self, self.run == epoch, self.isActive, !self.isReady else { return }
                self.stopped(.noVideoTimeout)
            }
        } catch let error as SourceStartError {
            if case .wifiUnavailable = error, recovery.attempts > 0 {
                stopped(.wifiAddressChanged)
            } else { fail(CarLifeSourceRecoveryPolicy.describe(error.reason)) }
        } catch { fail(error.localizedDescription) }
    }
    private enum SourceStartError: Error {
        case wifiUnavailable
        case identityMissing(String)
        var reason: CarLifeSourceStopReason {
            switch self {
            case .wifiUnavailable: return .wifiUnavailable
            case .identityMissing(let detail): return .identityMissing(detail)
            }
        }
    }
    /// A recoverable stop restarts the source and leaves the CarLife link untouched.
    private func stopped(_ reason: CarLifeSourceStopReason) {
        let message = CarLifeSourceRecoveryPolicy.describe(reason)
        onLog?("carplay_source_stopped reason=\(message)")
        let action = recovery.decide(reason)
        switch action {
        case .giveUp(let detail):
            fail(detail)
        case .restart(let attempt, let delay):
            isReady = false
            isRecovering = true
            status = "\(message)。\(Int(delay)) 秒后自动重启本机 CarPlay（第 \(attempt)/\(CarLifeSourceRecoveryPolicy.maxAttempts) 次），车机连接保持。"
            onRestarting?(message)
            scheduleRestart(after: delay)
        }
        // A restart is silent on purpose: `onReadyChanged(false)` would make `ProbeModel`
        // close the head unit's seven channels while the source is only rebuilding.
        if CarLifeSourceStopNotification.forAction(action) == .silent {
            onLog?("carplay_source_link_kept notification=silent")
        }
    }
    private func scheduleRestart(after delay: Double) {
        guard !restartScheduled, let last = lastStart else { return }
        restartScheduled = true
        // A phone-side stop must never close the head unit's CarLife channels, so
        // onReadyChanged/onStopped are deliberately not called here.
        teardownRun(preserveBackground: last.background)
        let epoch = run
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.run == epoch else { return }
            self.restartScheduled = false
            self.isRecovering = false
            guard !self.isActive else { return }
            self.onLog?("carplay_source_restart ssid_set=\(!last.ssid.isEmpty)")
            self.startNow(ssid: last.ssid, password: last.password, channel: last.channel,
                          backgroundEnabled: last.background)
        }
    }
    private func checkDisplayReady() {
        guard isActive, !isReady, !readinessPolling else { return }
        readinessPolling = true
        pollDisplayReady(epoch: run, attempts: 30)
    }
    private func pollDisplayReady(epoch: UUID, attempts: Int) {
        guard run == epoch, isActive, !isReady else { return }
        if surface.isReadyForPictureInPicture {
            readinessPolling = false; isReady = true; failure = nil; recovery.reset()
            startupStage = .ready
            status = "本机 CarPlay 显示层已就绪。请确认下方桌面和触控，再连接车机。"
            onLog?("carplay_first_real_video display_ready=1 codec=h264 frames=\(totalFrames)")
            onReadyChanged?(true)
            return
        }
        guard attempts > 0 else { readinessPolling = false; receiver.requestKeyFrame(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.pollDisplayReady(epoch: epoch, attempts: attempts - 1) }
    }
    private func observeBackgroundFrame(_ data: Data, codec: VideoCodec) {
        do {
            guard let avcC = try streamReadiness.configurationForRandomAccess(data, codec: codec),
                  UIApplication.shared.applicationState != .active,
                  (try? CarLifeNal.parameterSets(fromAvcC: avcC)) != nil else { return }
            readinessPolling = false; isReady = true; isRecovering = false; failure = nil; recovery.reset()
            startupStage = .ready
            status = "已收到真实关键帧，后台车机转发已就绪；手机预览保持暂停。"
            onLog?("carplay_first_real_video forwarding_ready=1 display_ready=0 source=validated_h264_idr background=true")
            onReadyChanged?(true)
        } catch { /* malformed source data cannot mark the car bridge ready */ }
    }
    private func fail(_ message: String) {
        restartScheduled = false; isRecovering = false
        teardownRun(); failure = message; status = message; onLog?("carplay_source_failed \(message)")
        onReadyChanged?(false); onStopped?()
    }
    func stop(notify: Bool = true) {
        restartScheduled = false; isRecovering = false; recovery.reset()
        teardownRun()
        // A user stop clears the hint; `fail()` deliberately keeps the last stage.
        startupStage = nil
        if notify { onReadyChanged?(false); onStopped?(); onLog?("carplay_source_stopped") }
    }
    /// Closes every socket and resets the per-run state without touching the restart budget or
    /// notifying the CarLife side, so an automatic restart cannot tear the car link down.
    private func teardownRun(preserveBackground: Bool = false) {
        if !preserveBackground { keepAlive.stop(); backgroundIsRunning = false }
        run = UUID(); previewGate.reset(); probe.stop(); receiver.stop(); bridge.resetSource()
        audioBridge.stop()
        streamReadiness = CarPlaySourceFrameReadiness()
        surface.releaseAllTouches(); surface.reset()
        isActive = false; isReady = false; frames = 0; totalFrames = 0; readinessPolling = false; failure = nil
        previewIsPaused = false
        status = "本机 CarPlay 已停止。"; address = ""
    }
    func resume() {
        // A restart scheduled while the process was suspended never fires, so returning to the
        // foreground performs it immediately instead of leaving the car link without a source.
        if !isActive {
            guard restartScheduled, let last = lastStart else { return }
            onLog?("carplay_source_resume_restart")
            restartScheduled = false; isRecovering = false
            startNow(ssid: last.ssid, password: last.password, channel: last.channel,
                     backgroundEnabled: last.background)
            return
        }
        // A roam or a hotspot re-assignment changes the address without ending the session,
        // so the listener is revived instead of failing the whole run.
        if ReceiverConfiguration.wifiIPv4Address() != address {
            onLog?("carplay_source_roamed previous=\(address) current=\(ReceiverConfiguration.wifiIPv4Address() ?? "none")")
        }
        receiver.reviveIfNeeded()
        let skippedFrames = previewGate.setEnabled(true)
        previewIsPaused = false
        surface.resumeAfterBackground(skippedFrames: skippedFrames)
        if skippedFrames { receiver.requestKeyFrame() }
        onLog?("local_preview_resume skipped_frames=\(skippedFrames)")
    }
    func suspendLocalPreview() {
        guard isActive else { return }
        guard !previewIsPaused else { return }
        previewIsPaused = true
        previewGate.setEnabled(false)
        surface.suspendForExternalOutput()
        onLog?("local_preview_suspended background_keepalive=\(backgroundIsRunning)")
    }
    /// The picture is being forwarded to the head unit, so the phone-side preview may be
    /// suspended without touching the bridge. The old build always suspended here, and the
    /// following iOS suspension is what produced the defunct listener.
    func suspendPreviewOnly() {
        guard isActive else { return }
        guard !previewIsPaused else { return }
        previewIsPaused = true
        previewGate.setEnabled(false)
        surface.suspendForExternalOutput()
        onLog?("local_preview_suspended background_keepalive=\(backgroundIsRunning) bridge=kept")
    }
    func press(_ control: CarPlayControl) { receiver.press(control) }
    func showPreview() {
        guard isActive else { return }
        let skipped = previewGate.setEnabled(true); previewIsPaused = false
        surface.resumeAfterBackground(skippedFrames: skipped)
        if skipped { receiver.requestKeyFrame() }
    }
    func setBackgroundEnabled(_ enabled: Bool) {
        if var last = lastStart { last.background = enabled; lastStart = last }
        guard isActive || isRecovering else { return }
        if enabled {
            backgroundIsRunning = keepAlive.start()
        } else { keepAlive.stop(); backgroundIsRunning = false }
    }
    func carTouches(_ contacts: [CarLifeTouchContact], width: Int, height: Int) {
        let geometry = CarLifeProjectionGeometry(sourceWidth: 1280, sourceHeight: 720, outputWidth: width, outputHeight: height)
        let points = contacts.filter(\.pressed).compactMap { contact -> TouchPoint? in
            guard let p = geometry.sourcePoint(x: contact.x, y: contact.y) else { return nil }
            return TouchPoint(id: contact.id, x: p.x, y: p.y)
        }
        receiver.touches(source: "car", points)
    }
    func releaseCarTouches() { receiver.touches(source: "car", []) }
    func requestKeyFrame() { receiver.requestKeyFrame(); bridge.requestKeyFrame() }
}


struct LocalCarPlayPreview: UIViewRepresentable {
    @ObservedObject var source: LocalCarPlaySource
    func makeUIView(context: Context) -> H264Surface { source.surface }
    func updateUIView(_ uiView: H264Surface, context: Context) {}
    static func dismantleUIView(_ uiView: H264Surface, coordinator: ()) { uiView.releaseAllTouches() }
}
