import SwiftUI
import UIKit
import AVKit
import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import QuartzCore

/// 四合一拼图画中画引擎：iOS 全局同时只允许一个 PiP 窗口，多格想切出去都看得见，
/// 只能先把各格帧级拼成一张画布，喂给一路 AVSampleBufferDisplayLayer 型 PiP。
/// 管线：每格 AVPlayerItem 挂 AVPlayerItemVideoOutput 取帧 → CIContext 按布局槽位
/// 等比填充拼图 → CMSampleBuffer 喂 displayLayer。音频仍走原出声格 player，本层不带音频；
/// PiP 期间源 players 保持播放不暂停（setPlaying 只转发播放/暂停意图）。
final class CompositePipEngine: NSObject {
    static let shared = CompositePipEngine()

    /// PiP 内容层：必须挂进视图层级（播放页的 CompositeLayerView 负责），否则 PiP 无法启动
    let displayLayer = AVSampleBufferDisplayLayer()

    /// 可能/活跃状态变化（主队列回调）
    var onStateChange: (() -> Void)?
    /// 一次 PiP 会话结束且管线已拆除（主队列回调）：AppState 据此按当前模式重新路由
    var onSessionEnded: (() -> Void)?
    /// PiP 侧播放/暂停意图（主队列回调）：AppState 同步各格 isPausedByUser 标记
    var onSetPlaying: ((Bool) -> Void)?

    private(set) var pipController: AVPictureInPictureController?
    var isActive: Bool { pipController?.isPictureInPictureActive ?? false }
    var isPossible: Bool { pipController?.isPictureInPicturePossible ?? false }

    private final class Source {
        let player: AVPlayer
        let rect: CGRect // 画布内槽位（左上原点、y 向下，与屏幕布局一致）
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
        ])
        weak var attachedItem: AVPlayerItem?
        var lastBuffer: CVPixelBuffer?
        init(player: AVPlayer, rect: CGRect) { self.player = player; self.rect = rect }
    }

    private var sources: [Source] = []
    private weak var focusPlayer: AVPlayer?
    private var canvasSize = CGSize(width: 1280, height: 720)
    private var configKey = ""
    private var displayLink: CADisplayLink?
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var bufferPool: CVPixelBufferPool?
    private var formatDescription: CMVideoFormatDescription?
    private var possibleObservation: NSKeyValueObservation?
    private var activeObservation: NSKeyValueObservation?
    private var wasActive = false
    private var pendingTeardown = false
    // 诊断日志用：入队帧计数、首帧标记、样本层状态轮询
    private var framesEnqueued = 0
    private var firstFrameLogged = false
    private var lastFrameSummaryAt: CFTimeInterval = 0
    private var lastLayerStatus: AVQueuedSampleBufferRenderingStatus = .unknown
    // v1.2.2 诊断：possible/active 改每秒轮询记变化（KVO 在真机上疑似没生效，不再只靠它）
    private var pollTimer: Timer?
    private var lastPolledPossible: Bool?
    private var lastPolledActive: Bool?
    /// 最近一帧的入队 PTS（CACurrentMediaTime 锚点秒数）：供 start 全量状态与帧汇总核对 PTS 在走
    private var lastPTSSeconds: Double?
    /// isPlaybackPaused 上次应答（只在变化时记日志，免刷屏）
    private var lastPausedAnswer: Bool?
    /// 宿主视图弱引用：start 全量状态要读它的 isHidden/alpha
    weak var hostView: CompositeHostView?
    /// start 瞬间是否已把宿主视图临时摘到 key window 最顶层（v1.2.5 真提层；启动失败/会话结束/管线拆除后放回原位）
    private var hostRaisedToFront = false
    /// 提层前的原父视图与原 index（放回原位用）
    private weak var hostOriginalSuperview: UIView?
    private var hostOriginalIndex = 0
    /// 最近一帧样本的 timing duration（start 全量状态行用：秒数 + 是否 valid）
    private var lastSampleDuration: CMTime?
    /// 宿主视图上报的 frame 与是否在窗口里（轮询日志用；CALayer 无公开 window 属性，看宿主视图的）
    private(set) var hostFrame: CGRect = .zero
    private(set) var hostInWindow = false
    func noteHostFrame(_ frame: CGRect, inWindow: Bool) {
        hostFrame = frame
        hostInWindow = inWindow
    }

    private override init() { super.init() }

    // MARK: 配置 / 拆除

    /// 按槽位配置管线（已预热则自动 PiP 可直接触发）。结构未变时只同步焦点与自动标记，不重建。
    func configure(slots: [(player: AVPlayer, rect: CGRect)], canvas: CGSize, focusPlayer: AVPlayer?, autoStart: Bool) {
        let key = "\(Int(canvas.width))x\(Int(canvas.height))|" + slots.map {
            "\(ObjectIdentifier($0.player).hashValue)@\(Int($0.rect.minX)),\(Int($0.rect.minY)),\(Int($0.rect.width)),\(Int($0.rect.height))"
        }.joined(separator: ";")
        if key == configKey, pipController != nil {
            self.focusPlayer = focusPlayer
            if let c = pipController { PipAutoStartLog.apply(controller: c, enabled: autoStart, tag: "拼图") }
            return
        }
        teardownPipeline()
        configKey = key
        canvasSize = canvas
        self.focusPlayer = focusPlayer
        sources = slots.map { Source(player: $0.player, rect: $0.rect) }
        for s in sources { attach(s) }
        setupPoolAndFormat()
        // v1.2.3：不再自设 host-clock controlTimebase，用图层默认时间线；入队 PTS 以 CACurrentMediaTime() 锚定
        DiagLog.log("拼图 configure：controlTimebase 不设（图层默认时间线），PTS 锚点 CACurrentMediaTime")
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            DiagLog.log("拼图 configure：系统不支持 PiP，未建控制器 slots=\(slots.count)")
            return
        }
        let contentSource = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: displayLayer, playbackDelegate: self)
        let ctrl = AVPictureInPictureController(contentSource: contentSource) // 非 failable（与 init(playerLayer:) 不同）
        pipController = ctrl
        ctrl.delegate = self
        DiagLog.log("拼图 PiP 控制器创建：slots=\(slots.count) canvas=\(Int(canvas.width))x\(Int(canvas.height)) autoStart=\(autoStart) 控制器=\(ObjectIdentifier(ctrl))")
        PipAutoStartLog.apply(controller: ctrl, enabled: autoStart, tag: "拼图")
        possibleObservation = ctrl.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] c, change in
            DiagLog.log("拼图 KVO：isPictureInPicturePossible → \(change.newValue ?? c.isPictureInPicturePossible)")
            DispatchQueue.main.async { self?.onStateChange?() }
        }
        activeObservation = ctrl.observe(\.isPictureInPictureActive, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.handleActiveChange() }
        }
        startPolling()
        startLink()
        onStateChange?()
    }

    /// 模式切走/总开关关/参与格不足时拆除。正在 PiP 的不强退：只关自动标记，会话结束再拆。
    func teardown() {
        if isActive {
            if let c = pipController { PipAutoStartLog.apply(controller: c, enabled: false, tag: "拼图") }
            pendingTeardown = true
            return
        }
        teardownPipeline()
        onStateChange?()
    }

    private func teardownPipeline() {
        if pipController != nil || !sources.isEmpty {
            DiagLog.log("拼图管线拆除：sources=\(sources.count) wasActive=\(wasActive) 累计入队=\(framesEnqueued) 帧")
        }
        restoreHostViewOrder(reason: "管线拆除")
        framesEnqueued = 0
        firstFrameLogged = false
        lastFrameSummaryAt = 0
        lastPTSSeconds = nil
        lastSampleDuration = nil
        lastPausedAnswer = nil
        stopPolling()
        displayLink?.invalidate(); displayLink = nil
        possibleObservation?.invalidate(); possibleObservation = nil
        activeObservation?.invalidate(); activeObservation = nil
        if let c = pipController, c.isPictureInPictureActive { c.stopPictureInPicture() }
        pipController = nil
        for s in sources { detach(s) }
        sources = []
        bufferPool = nil
        formatDescription = nil
        configKey = ""
        wasActive = false
        pendingTeardown = false
        displayLayer.flush()
    }

    private func handleActiveChange() {
        DiagLog.log("拼图 KVO：isPictureInPictureActive → \(isActive)")
        if isActive { wasActive = true }
        onStateChange?()
        guard !isActive, wasActive else { return }
        wasActive = false
        // 会话结束：跳出 KVO 回调再干净拆除，随后通知 AppState 按当前模式重新路由
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.teardownPipeline()
            self.onStateChange?()
            self.onSessionEnded?()
        }
    }

    // MARK: 状态轮询（v1.2.2 诊断：每秒读一次控制器实际值，变化才记；同时记样本层与宿主视图状态）

    private func startPolling() {
        pollTimer?.invalidate()
        lastPolledPossible = nil
        lastPolledActive = nil
        pollTick() // 先播种一次当前值
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.pollTick() }
    }
    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
        lastPolledPossible = nil
        lastPolledActive = nil
    }
    private func pollTick() {
        guard let ctrl = pipController else { return }
        let p = ctrl.isPictureInPicturePossible
        let a = ctrl.isPictureInPictureActive
        guard p != lastPolledPossible || a != lastPolledActive else { return }
        let prevP = lastPolledPossible.map { "\($0)" } ?? "-"
        let prevA = lastPolledActive.map { "\($0)" } ?? "-"
        let layerReady: Bool? = if #available(iOS 17.4, *) { displayLayer.isReadyForDisplay } else { nil }
        DiagLog.log("拼图 轮询：possible \(prevP)→\(p) active \(prevA)→\(a) layerReady=\(layerReady.map { "\($0)" } ?? "n/a") layerBounds=\(Int(displayLayer.bounds.width))x\(Int(displayLayer.bounds.height)) layerInHierarchy=\(displayLayer.superlayer != nil) hostFrame=\(Int(hostFrame.width))x\(Int(hostFrame.height)) hostWindow=\(hostInWindow)")
        lastPolledPossible = p
        lastPolledActive = a
    }

    // MARK: 宿主视图提层（嫌疑②：样本层被四格不透明播放器图层盖住时系统可能以 -1001 拒启，官方示例里样本层是最前面的可见画面。
    // v1.2.4 的 bringSubviewToFront 是空操作：宿主视图被 SwiftUI 包裹层独占一层，真机日志 index 恒 0→0、父视图共 1 个子视图。
    // v1.2.5 改真提层：start 前把宿主视图从当前父视图临时摘下、加到 key window 最顶层（frame 对齐窗口 bounds）；
    // failedToStart 立刻放回原位；didStart 后保持不动（App 已退后台无妨），didStop/restore 时放回原位再让界面显示）

    /// 当前 key window：优先宿主视图所在窗口，其次前台场景的 keyWindow
    private func keyWindow() -> UIWindow? {
        if let w = hostView?.window { return w }
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene,
                  ws.activationState == .foregroundActive || ws.activationState == .foregroundInactive else { continue }
            if let w = ws.keyWindow { return w }
            if let w = ws.windows.first(where: { $0.isKeyWindow }) { return w }
        }
        return nil
    }

    /// 把宿主视图临时摘到 key window 最顶层并记日志；取不到 window 或原父视图为空时记日志并放弃提层（调用方照常 start，别崩）
    private func raiseHostViewToFront() {
        guard let hv = hostView else {
            DiagLog.log("拼图 升层：hostView 为 nil，跳过提层")
            return
        }
        if hostRaisedToFront {
            DiagLog.log("拼图 升层：已提层，跳过")
            return
        }
        guard let parent = hv.superview else {
            DiagLog.log("拼图 升层：宿主视图无父视图（原父视图为空），跳过提层直接 start")
            return
        }
        guard let window = keyWindow() else {
            DiagLog.log("拼图 升层：取不到 key window，跳过提层直接 start")
            return
        }
        hostOriginalSuperview = parent
        hostOriginalIndex = parent.subviews.firstIndex(of: hv) ?? 0
        window.addSubview(hv)
        hv.frame = window.bounds
        hostRaisedToFront = true
        let idx = window.subviews.firstIndex(of: hv) ?? -1
        DiagLog.log("拼图 升层：宿主视图已摘到 key window 最顶层 window子视图=\(window.subviews.count) 宿主index=\(idx)（原父视图子视图=\(parent.subviews.count) 原index=\(hostOriginalIndex)）")
    }
    /// 把宿主视图放回原父视图的原 index 并记日志；failedToStart / didStop / restoreUserInterface / 管线拆除时调用
    private func restoreHostViewOrder(reason: String) {
        guard hostRaisedToFront else { return }
        hostRaisedToFront = false
        guard let hv = hostView else {
            DiagLog.log("拼图 降层：提层标记已复位，但 hostView 为 nil（\(reason)）")
            hostOriginalSuperview = nil
            return
        }
        guard let parent = hostOriginalSuperview else {
            DiagLog.log("拼图 降层：原父视图已释放，宿主视图留在当前父视图（\(reason)）")
            return
        }
        parent.insertSubview(hv, at: min(hostOriginalIndex, parent.subviews.count))
        hostOriginalSuperview = nil
        let idx = parent.subviews.firstIndex(of: hv) ?? -1
        DiagLog.log("拼图 降层：宿主视图已放回原父视图原位（\(reason)）index=\(idx)/共\(parent.subviews.count) 个子视图")
    }

    // MARK: 手动启停

    func start() {
        guard let ctrl = pipController else {
            DiagLog.log("拼图 start：控制器为 nil，未启动")
            return
        }
        guard ctrl.isPictureInPicturePossible else {
            DiagLog.log("拼图 start：possible=false，未启动")
            return
        }
        CellController.stopAnySinglePip() // 全局只许一个 PiP：先停单格那路
        raiseHostViewToFront() // 启动瞬间让样本层成为最前面的可见画面（嫌疑②验证）
        let layerReady: Bool? = if #available(iOS 17.4, *) { displayLayer.isReadyForDisplay } else { nil }
        let hostIndexText: String = {
            guard let hv = hostView, let parent = hv.superview, let idx = parent.subviews.firstIndex(of: hv) else { return "n/a" }
            return "\(idx)/\(parent.subviews.count)"
        }()
        let sampleDurationText: String = {
            guard let d = lastSampleDuration else { return "无" }
            return d.isValid ? "\(describeTime(d))s valid=true" : "\(describeTime(d)) valid=false"
        }()
        DiagLog.log("拼图 start 全量状态：possible=\(ctrl.isPictureInPicturePossible) active=\(ctrl.isPictureInPictureActive) layerStatus=\(displayLayer.status.rawValue) layerError=\(displayLayer.error?.localizedDescription ?? "无") layerReady=\(layerReady.map { "\($0)" } ?? "n/a") 累计入队=\(framesEnqueued) lastPTS=\(lastPTSSeconds.map { String(format: "%.3f", $0) } ?? "无") lastSampleDuration=\(sampleDurationText) controlTimebase=\(displayLayer.controlTimebase != nil ? "已设" : "未设") hostHidden=\(hostView.map { "\($0.isHidden)" } ?? "hostView=nil") hostAlpha=\(hostView.map { String(format: "%.2f", $0.alpha) } ?? "hostView=nil") hostRaised=\(hostRaisedToFront) hostIndex=\(hostIndexText)")
        DiagLog.log("拼图 start：已调用 startPictureInPicture")
        ctrl.startPictureInPicture()
    }
    func stop() {
        DiagLog.log("拼图 stop：调用 stopPictureInPicture active=\(isActive)")
        pipController?.stopPictureInPicture()
    }
    func stopIfActive() { if isActive { stop() } }

    // MARK: 源帧接入

    private func attach(_ s: Source) {
        s.attachedItem = s.player.currentItem
        s.lastBuffer = nil
        if let item = s.attachedItem { item.add(s.output) }
        DiagLog.log("拼图 videoOutput 挂载：槽位(\(Int(s.rect.minX)),\(Int(s.rect.minY)) \(Int(s.rect.width))x\(Int(s.rect.height))) item=\(s.attachedItem == nil ? "nil" : "有")")
    }
    private func detach(_ s: Source) {
        if let item = s.attachedItem { item.remove(s.output) }
        s.attachedItem = nil
        s.lastBuffer = nil
        DiagLog.log("拼图 videoOutput 摘除：槽位(\(Int(s.rect.minX)),\(Int(s.rect.minY)) \(Int(s.rect.width))x\(Int(s.rect.height)))")
    }

    private func setupPoolAndFormat() {
        bufferPool = nil; formatDescription = nil
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: Int(canvasSize.width),
            kCVPixelBufferHeightKey as String: Int(canvasSize.height),
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool) == kCVReturnSuccess,
              let pool else { return }
        bufferPool = pool
        var pb: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb) == kCVReturnSuccess,
              let pb else { return }
        var fd: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &fd) == noErr,
              let fd else { return }
        formatDescription = fd
    }

    private func startLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func tick() {
        guard !sources.isEmpty, let pool = bufferPool, let fd = formatDescription else { return }
        // 格子换片/切画质后 currentItem 变了：把 output 迁到新 item，旧帧作废
        for s in sources where s.player.currentItem !== s.attachedItem {
            if let old = s.attachedItem { old.remove(s.output) }
            s.attachedItem = s.player.currentItem
            s.lastBuffer = nil
            if let item = s.attachedItem { item.add(s.output) }
            DiagLog.log("拼图 videoOutput 迁移到新 item：槽位(\(Int(s.rect.minX)),\(Int(s.rect.minY))) item=\(s.attachedItem == nil ? "nil" : "有")")
        }
        // 样本层状态只在变化时记（失败时带 error）
        let layerStatus = displayLayer.status
        if layerStatus != lastLayerStatus {
            lastLayerStatus = layerStatus
            if layerStatus == .failed {
                DiagLog.log("拼图 displayLayer status → failed：\(displayLayer.error?.localizedDescription ?? "无错误信息")")
            } else {
                DiagLog.log("拼图 displayLayer status → \(layerStatus.rawValue)")
            }
        }
        if displayLayer.status == .failed { displayLayer.flush(); return }
        guard displayLayer.isReadyForMoreMediaData else { return }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == kCVReturnSuccess,
              let out else { return }
        compose(into: out)
        // PTS 以 CACurrentMediaTime() 单调时钟锚定，与图层默认时间线（未设 controlTimebase）一致
        let pts = CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 90000)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: out,
                                                       formatDescription: fd, sampleTiming: &timing,
                                                       sampleBufferOut: &sb) == noErr,
              let sb else { return }
        displayLayer.enqueue(sb)
        framesEnqueued += 1
        lastPTSSeconds = pts.seconds
        lastSampleDuration = timing.duration
        if !firstFrameLogged {
            firstFrameLogged = true
            DiagLog.log("拼图 首帧入队：canvas=\(Int(canvasSize.width))x\(Int(canvasSize.height)) sources=\(sources.count) pts=\(String(format: "%.3f", pts.seconds))")
        }
        let now = CACurrentMediaTime()
        if lastFrameSummaryAt == 0 {
            lastFrameSummaryAt = now
        } else if now - lastFrameSummaryAt >= 5 {
            DiagLog.log("拼图 帧汇总：累计入队 \(framesEnqueued) 帧，lastPTS=\(String(format: "%.3f", pts.seconds))，layerStatus=\(displayLayer.status.rawValue)，ready=\(displayLayer.isReadyForMoreMediaData)")
            lastFrameSummaryAt = now
        }
    }

    private func compose(into out: CVPixelBuffer) {
        let W = canvasSize.width, H = canvasSize.height
        var canvas = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1))
            .cropped(to: CGRect(x: 0, y: 0, width: W, height: H))
        let host = CACurrentMediaTime()
        for s in sources {
            let itemTime = s.output.itemTime(forHostTime: host)
            if s.output.hasNewPixelBuffer(forItemTime: itemTime),
               let pb = s.output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) {
                s.lastBuffer = pb
            }
            guard let pb = s.lastBuffer else { continue } // 无帧的格留黑
            // 槽位是左上原点（y 向下），CI 是左下原点：翻 y
            let rect = CGRect(x: s.rect.minX, y: H - s.rect.maxY, width: s.rect.width, height: s.rect.height)
            var img = CIImage(cvPixelBuffer: pb)
            let iw = img.extent.width, ih = img.extent.height
            guard iw > 0, ih > 0 else { continue }
            let scale = max(rect.width / iw, rect.height / ih) // 等比填充槽位（与屏幕填充口径一致）
            img = img.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            img = img.transformed(by: CGAffineTransform(translationX: rect.midX - img.extent.midX,
                                                        y: rect.midY - img.extent.midY))
            canvas = img.cropped(to: rect).composited(over: canvas)
        }
        ciContext.render(canvas, to: out)
    }
}

// MARK: 样本缓冲 PiP 播放委托：播放意图转发给各源 player，时间范围/暂停态看焦点格

extension CompositePipEngine: AVPictureInPictureSampleBufferPlaybackDelegate {
    /// CMTime 日志描述：indefinite / ±inf / invalid 明示，不让无效值伪装成数字
    private func describeTime(_ t: CMTime) -> String {
        if t.isPositiveInfinity { return "+inf" }
        if t.isNegativeInfinity { return "-inf" }
        if t.isIndefinite { return "indefinite" }
        if !t.isValid { return "invalid" }
        return String(format: "%.3f", t.seconds)
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        let active = pictureInPictureController.isPictureInPictureActive
        let focusRate = focusPlayer.map { "\($0.rate)" } ?? "nil"
        if playing {
            DiagLog.log("拼图 delegate setPlaying：playing=true pipActive=\(active)（焦点格 rate=\(focusRate)），转发播放 \(sources.count) 格")
            for s in sources { s.player.play() }
            DispatchQueue.main.async { [weak self] in self?.onSetPlaying?(true) }
        } else if active {
            // PiP 会话中用户在 PiP 窗口按了暂停：真意图，转发暂停并同步意图标记
            DiagLog.log("拼图 delegate setPlaying：playing=false pipActive=true（PiP 窗口内暂停，焦点格 rate=\(focusRate)），转发暂停 \(sources.count) 格")
            for s in sources { s.player.pause() }
            DispatchQueue.main.async { [weak self] in self?.onSetPlaying?(false) }
        } else {
            // v1.2.5：PiP 未 active 时的 setPlaying(false) 是启动失败/切后台时系统的误伤（v1.2.4 真机回归：
            // 无条件转发把全部源 player 暂停、意图标记也被同步成暂停，回前台无人恢复）。只记日志，不执行、意图不动。
            DiagLog.log("拼图 delegate setPlaying：playing=false pipActive=false（非 PiP 会话内的暂停回调，疑似系统误伤，只记不转发；焦点格 rate=\(focusRate)）")
        }
    }
    func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        guard let item = focusPlayer?.currentItem else {
            DiagLog.log("拼图 delegate timeRange：分支=兜底（无焦点 item） 返回 start=0.000 duration=+inf")
            return CMTimeRange(start: .zero, duration: .positiveInfinity)
        }
        // ① 优先 seekable 范围：115 的 HLS item.duration 常为 indefinite，但 seekable 通常是有限实数；
        //    旧写法直接拿 indefinite duration 拼范围、或兜底 start=-inf，都可能被系统判无效而拒启（-1001）
        let ranges = item.seekableTimeRanges.map { $0.timeRangeValue }
        let valid = ranges.filter { $0.start.isValid && $0.start.isNumeric && $0.duration.isValid && $0.duration.isNumeric && $0.duration.seconds > 0 }
        if !valid.isEmpty {
            var start = valid[0].start
            var end = CMTimeRangeGetEnd(valid[0])
            for r in valid.dropFirst() {
                if r.start.seconds < start.seconds { start = r.start }
                let e = CMTimeRangeGetEnd(r)
                if e.seconds > end.seconds { end = e }
            }
            let result = CMTimeRange(start: start, duration: CMTimeSubtract(end, start))
            DiagLog.log("拼图 delegate timeRange：分支=seekable（\(valid.count)/\(ranges.count) 段有效） 返回 start=\(describeTime(result.start)) duration=\(describeTime(result.duration))")
            return result
        }
        // ② duration 为有限正数时用 (0, duration)
        let d = item.duration
        if d.isValid && d.isNumeric && !d.isIndefinite && d.seconds > 0 {
            DiagLog.log("拼图 delegate timeRange：分支=duration 返回 start=0.000 duration=\(describeTime(d))")
            return CMTimeRange(start: .zero, duration: d)
        }
        // ③ 兜底：(0, +inf)，不再用 -inf 起点
        DiagLog.log("拼图 delegate timeRange：分支=兜底 返回 start=0.000 duration=+inf（item.duration=\(describeTime(d)) seekable=\(ranges.count) 段）")
        return CMTimeRange(start: .zero, duration: .positiveInfinity)
    }
    func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        let paused: Bool
        let basis: String
        if let fp = focusPlayer {
            // v1.2.4：只认 .paused 为暂停。.waitingToPlayAtSpecifiedRate 是缓冲中（115 的 HLS 常态），
            // 旧判法把 waiting 也算 paused（rate=1.0 却回 true），系统在这种时刻采样到 paused 会拒启（-1001 嫌疑①）
            paused = fp.timeControlStatus == .paused
            basis = "焦点格 rate=\(fp.rate) timeControlStatus=\(fp.timeControlStatus.rawValue)"
        } else {
            paused = sources.allSatisfy { $0.player.timeControlStatus == .paused }
            basis = "无焦点格，全 \(sources.count) 格皆 paused=\(paused)"
        }
        if paused != lastPausedAnswer {
            lastPausedAnswer = paused
            DiagLog.log("拼图 delegate isPlaybackPaused → \(paused)（\(basis)）")
        }
        return paused
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        guard let fp = focusPlayer, fp.currentItem != nil else {
            DiagLog.log("拼图 delegate skipByInterval：interval=\(describeTime(skipInterval)) 无焦点 item，直接完成")
            completionHandler(); return
        }
        DiagLog.log("拼图 delegate skipByInterval：interval=\(describeTime(skipInterval)) 焦点格当前=\(String(format: "%.3f", fp.currentTime().seconds))")
        fp.seek(to: fp.currentTime() + skipInterval, toleranceBefore: .zero, toleranceAfter: .zero) { _ in completionHandler() }
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
}

// MARK: PiP 系统回调（v1.2.2 诊断：只记日志，尤其 failedToStart 的完整 error；restore 询问照常回 true）

extension CompositePipEngine: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DiagLog.log("拼图 delegate willStart")
    }
    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DiagLog.log("拼图 delegate didStart")
        DispatchQueue.main.async { [weak self] in self?.onStateChange?() }
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        let e = error as NSError
        DiagLog.log("拼图 delegate failedToStart：\(error.localizedDescription)（domain=\(e.domain) code=\(e.code)）")
        DispatchQueue.main.async { [weak self] in self?.restoreHostViewOrder(reason: "failedToStart") }
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DiagLog.log("拼图 delegate didStop")
        DispatchQueue.main.async { [weak self] in
            self?.restoreHostViewOrder(reason: "didStop")
            self?.onStateChange?()
        }
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        DiagLog.log("拼图 delegate restoreUserInterface 询问 → 先把宿主视图放回原位再回 true")
        restoreHostViewOrder(reason: "restoreUserInterface")
        completionHandler(true)
    }
}

// MARK: 宿主视图：把合成层挂进播放页视图层级并跟随尺寸

final class CompositeHostView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        layer.addSublayer(CompositePipEngine.shared.displayLayer)
        CompositePipEngine.shared.hostView = self
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        CompositePipEngine.shared.displayLayer.frame = bounds
        CompositePipEngine.shared.noteHostFrame(bounds, inWindow: window != nil)
    }
}

struct CompositeLayerView: UIViewRepresentable {
    func makeUIView(context: Context) -> CompositeHostView { CompositeHostView(frame: .zero) }
    func updateUIView(_ view: CompositeHostView, context: Context) {}
}
