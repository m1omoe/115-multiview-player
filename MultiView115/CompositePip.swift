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

    /// PiP 内容层（v1.2.6 按苹果官方示例结构）：不再是游离层/子层，而是拼图宿主视图
    /// CompositeHostView 的 backing layer 本人（layerClass 化），由宿主视图初始化时经 attachHostLayer 交进来；
    /// 宿主视图未挂载前为 nil，configure 会延后到挂载后补跑
    private(set) var displayLayer: AVSampleBufferDisplayLayer?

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
    /// 最近一帧的入队 PTS（秒数，v1.2.6 起为 itemTime→hostTime 换算值）：供 start 全量状态与帧汇总核对 PTS 在走
    private var lastPTSSeconds: Double?
    /// isPlaybackPaused 上次应答（只在变化时记日志，免刷屏）
    private var lastPausedAnswer: Bool?
    /// 宿主视图弱引用：start 全量状态要读它的 isHidden/alpha
    weak var hostView: CompositeHostView?
    /// 最近一帧样本的 timing duration（start 全量状态行用：秒数 + 是否 valid）
    private var lastSampleDuration: CMTime?
    /// v1.2.6：控制器延后创建——configure 只把管线跑起来（帧先入队），首帧入队后才建控制器（与官方示例时序一致）
    private var controllerPending = false
    private var pendingAutoStart = true
    /// configure 时宿主层还没挂载：先存参数，attachHostLayer 时补跑
    private var deferredConfig: (slots: [(player: AVPlayer, rect: CGRect)], canvas: CGSize, focusPlayer: AVPlayer?, autoStart: Bool)?
    /// 最近一次 configure 的完整参数（宿主层中途换人时按它重建管线）
    private var lastConfig: (slots: [(player: AVPlayer, rect: CGRect)], canvas: CGSize, focusPlayer: AVPlayer?, autoStart: Bool)?
    /// v1.2.6：官方时间基——host-clock controlTimebase（configure 时设到显示层，起点=当前 host time，rate=1.0）
    private var controlTimebase: CMTimebase?
    /// 最近一帧合成时由 videoOutput 的 itemTime→hostTime 换算得到的 PTS（入队盖戳用，不再用 tick 时刻现盖）
    private var lastComposedHostPTS: CMTime?
    /// 最近一帧 PTS 的来源（日志用："itemTime→hostTime" / "host clock 兜底"）
    private var lastPTSSource = "无"
    /// 上一帧实际入队的 PTS（保证单调递增，防换算值回退被层拒收）
    private var lastEnqueuedPTS: CMTime?
    /// 宿主视图上报的 frame 与是否在窗口里（轮询日志用；CALayer 无公开 window 属性，看宿主视图的）
    private(set) var hostFrame: CGRect = .zero
    private(set) var hostInWindow = false
    func noteHostFrame(_ frame: CGRect, inWindow: Bool) {
        hostFrame = frame
        hostInWindow = inWindow
    }

    private override init() { super.init() }

    // MARK: 宿主层挂载（v1.2.6 backing layer 化）

    /// CompositeHostView 初始化时把它的 backing layer（layerClass = AVSampleBufferDisplayLayer）交进来。
    /// 层换人且管线已在跑：按最近一次 configure 参数在新层上重建；有延后配置则补跑。
    func attachHostLayer(_ layer: AVSampleBufferDisplayLayer) {
        guard displayLayer !== layer else { return }
        let hadPipeline = pipController != nil || !sources.isEmpty || controllerPending
        displayLayer = layer
        DiagLog.log("拼图 宿主层挂载：backing layer 已接管（layerClass 化）hadPipeline=\(hadPipeline)")
        if hadPipeline, let c = lastConfig {
            teardownPipeline()
            configure(slots: c.slots, canvas: c.canvas, focusPlayer: c.focusPlayer, autoStart: c.autoStart)
        } else if let d = deferredConfig {
            deferredConfig = nil
            DiagLog.log("拼图 宿主层挂载：补跑此前延后的 configure")
            configure(slots: d.slots, canvas: d.canvas, focusPlayer: d.focusPlayer, autoStart: d.autoStart)
        }
    }

    /// 官方时间基：host-clock controlTimebase 设到显示层（起点=当前 host time，rate=1.0）；已设则不重设
    private func setupControlTimebaseIfNeeded(_ layer: AVSampleBufferDisplayLayer) {
        if controlTimebase != nil, layer.controlTimebase != nil {
            DiagLog.log("拼图 configure：controlTimebase 已在（host-clock），不重设；入队 PTS 来源=videoOutput itemTime→hostTime 换算")
            return
        }
        let clock = CMClockGetHostTimeClock()
        var tb: CMTimebase?
        guard CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: clock, timebaseOut: &tb) == noErr,
              let tb else {
            DiagLog.log("拼图 configure：host-clock controlTimebase 创建失败，退回图层默认时间线")
            return
        }
        _ = CMTimebaseSetTime(tb, time: CMClockGetTime(clock))
        _ = CMTimebaseSetRate(tb, rate: 1.0)
        layer.controlTimebase = tb
        controlTimebase = tb
        DiagLog.log("拼图 configure：已设 host-clock controlTimebase（起点=当前 host time，rate=1.0）；入队 PTS 来源=videoOutput itemTime→hostTime 换算")
    }

    // MARK: 配置 / 拆除

    /// 按槽位配置管线（已预热则自动 PiP 可直接触发）。结构未变时只同步焦点与自动标记，不重建。
    func configure(slots: [(player: AVPlayer, rect: CGRect)], canvas: CGSize, focusPlayer: AVPlayer?, autoStart: Bool) {
        lastConfig = (slots: slots, canvas: canvas, focusPlayer: focusPlayer, autoStart: autoStart)
        let key = "\(Int(canvas.width))x\(Int(canvas.height))|" + slots.map {
            "\(ObjectIdentifier($0.player).hashValue)@\(Int($0.rect.minX)),\(Int($0.rect.minY)),\(Int($0.rect.width)),\(Int($0.rect.height))"
        }.joined(separator: ";")
        if key == configKey, pipController != nil || controllerPending {
            self.focusPlayer = focusPlayer
            pendingAutoStart = autoStart
            if let c = pipController { PipAutoStartLog.apply(controller: c, enabled: autoStart, tag: "拼图") }
            return
        }
        teardownPipeline()
        configKey = key
        canvasSize = canvas
        self.focusPlayer = focusPlayer
        guard let layer = displayLayer else {
            // 宿主视图还没挂载（backing layer 不存在）：存参数延后，attachHostLayer 时补跑
            deferredConfig = (slots: slots, canvas: canvas, focusPlayer: focusPlayer, autoStart: autoStart)
            DiagLog.log("拼图 configure：宿主层未挂载，延后配置（等 backing layer 挂载后补跑）slots=\(slots.count)")
            return
        }
        sources = slots.map { Source(player: $0.player, rect: $0.rect) }
        for s in sources { attach(s) }
        setupPoolAndFormat()
        // v1.2.6：官方时间基——host-clock controlTimebase（v1.2.3 起曾去掉，本版按官方示例恢复并固定口径）
        setupControlTimebaseIfNeeded(layer)
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            DiagLog.log("拼图 configure：系统不支持 PiP，未建控制器 slots=\(slots.count)")
            return
        }
        // v1.2.6：控制器延后创建——先让管线跑起来、首帧入队渲染后，tick 里再 createControllerIfNeeded
        controllerPending = true
        pendingAutoStart = autoStart
        startLink()
        DiagLog.log("拼图 configure 完成：管线已启动，控制器延后创建（等首帧入队）slots=\(slots.count) canvas=\(Int(canvas.width))x\(Int(canvas.height))")
        onStateChange?()
    }

    /// 延后建控制器：首帧已入队、宿主表面已进 window 后才创建（tick 入队后调用），与官方示例时序一致。
    /// 创建时点全量记日志：已入队帧数、layerReady、hostInWindow。
    private func createControllerIfNeeded() {
        guard controllerPending, pipController == nil, let layer = displayLayer else { return }
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            controllerPending = false
            DiagLog.log("拼图 PiP 控制器创建：系统不支持 PiP，放弃")
            return
        }
        controllerPending = false
        let contentSource = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: layer, playbackDelegate: self)
        let ctrl = AVPictureInPictureController(contentSource: contentSource) // 非 failable（与 init(playerLayer:) 不同）
        pipController = ctrl
        ctrl.delegate = self
        let layerReady: Bool? = if #available(iOS 17.4, *) { layer.isReadyForDisplay } else { nil }
        DiagLog.log("拼图 PiP 控制器创建（延后，首帧已入队）：slots=\(sources.count) canvas=\(Int(canvasSize.width))x\(Int(canvasSize.height)) autoStart=\(pendingAutoStart) 已入队帧数=\(framesEnqueued) layerReady=\(layerReady.map { "\($0)" } ?? "n/a") layerStatus=\(layer.status.rawValue) hostInWindow=\(hostInWindow) 控制器=\(ObjectIdentifier(ctrl))")
        PipAutoStartLog.apply(controller: ctrl, enabled: pendingAutoStart, tag: "拼图")
        possibleObservation = ctrl.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] c, change in
            DiagLog.log("拼图 KVO：isPictureInPicturePossible → \(change.newValue ?? c.isPictureInPicturePossible)")
            DispatchQueue.main.async { self?.onStateChange?() }
        }
        activeObservation = ctrl.observe(\.isPictureInPictureActive, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.handleActiveChange() }
        }
        startPolling()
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
        framesEnqueued = 0
        firstFrameLogged = false
        lastFrameSummaryAt = 0
        lastPTSSeconds = nil
        lastSampleDuration = nil
        lastPausedAnswer = nil
        controllerPending = false
        deferredConfig = nil
        lastComposedHostPTS = nil
        lastEnqueuedPTS = nil
        lastPTSSource = "无"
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
        displayLayer?.flush()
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
        let layerReady: Bool? = if #available(iOS 17.4, *) { displayLayer?.isReadyForDisplay } else { nil }
        DiagLog.log("拼图 轮询：possible \(prevP)→\(p) active \(prevA)→\(a) layerReady=\(layerReady.map { "\($0)" } ?? "n/a") layerBounds=\(Int(displayLayer?.bounds.width ?? 0))x\(Int(displayLayer?.bounds.height ?? 0)) backingLayer=true hostFrame=\(Int(hostFrame.width))x\(Int(hostFrame.height)) hostWindow=\(hostInWindow)")
        lastPolledPossible = p
        lastPolledActive = a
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
        // v1.2.6：拼图表面已是可见主表面（backing layer），不再需要 v1.2.5 的提层 hack
        let layerReady: Bool? = if #available(iOS 17.4, *) { displayLayer?.isReadyForDisplay } else { nil }
        let sampleDurationText: String = {
            guard let d = lastSampleDuration else { return "无" }
            return d.isValid ? "\(describeTime(d))s valid=true" : "\(describeTime(d)) valid=false"
        }()
        DiagLog.log("拼图 start 全量状态：possible=\(ctrl.isPictureInPicturePossible) active=\(ctrl.isPictureInPictureActive) layerStatus=\(displayLayer.map { "\($0.status.rawValue)" } ?? "无层") layerError=\(displayLayer?.error?.localizedDescription ?? "无") layerReady=\(layerReady.map { "\($0)" } ?? "n/a") 累计入队=\(framesEnqueued) lastPTS=\(lastPTSSeconds.map { String(format: "%.3f", $0) } ?? "无") lastSampleDuration=\(sampleDurationText) controlTimebase=\(displayLayer?.controlTimebase != nil ? "已设" : "未设") hostHidden=\(hostView.map { "\($0.isHidden)" } ?? "hostView=nil") hostAlpha=\(hostView.map { String(format: "%.2f", $0.alpha) } ?? "hostView=nil") hostInWindow=\(hostInWindow) backingLayer=true")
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
        guard !sources.isEmpty, let pool = bufferPool, let fd = formatDescription,
              let layer = displayLayer else { return }
        // 格子换片/切画质后 currentItem 变了：把 output 迁到新 item，旧帧作废
        for s in sources where s.player.currentItem !== s.attachedItem {
            if let old = s.attachedItem { old.remove(s.output) }
            s.attachedItem = s.player.currentItem
            s.lastBuffer = nil
            if let item = s.attachedItem { item.add(s.output) }
            DiagLog.log("拼图 videoOutput 迁移到新 item：槽位(\(Int(s.rect.minX)),\(Int(s.rect.minY))) item=\(s.attachedItem == nil ? "nil" : "有")")
        }
        // 样本层状态只在变化时记（失败时带 error）
        let layerStatus = layer.status
        if layerStatus != lastLayerStatus {
            lastLayerStatus = layerStatus
            if layerStatus == .failed {
                DiagLog.log("拼图 displayLayer status → failed：\(layer.error?.localizedDescription ?? "无错误信息")")
            } else {
                DiagLog.log("拼图 displayLayer status → \(layerStatus.rawValue)")
            }
        }
        if layer.status == .failed { layer.flush(); return }
        guard layer.isReadyForMoreMediaData else { return }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == kCVReturnSuccess,
              let out else { return }
        compose(into: out)
        // v1.2.6：PTS 改用 compose 时由各源 videoOutput 的 itemTime→hostTime 换算值（与 host-clock controlTimebase 同一时钟），
        // 不再用 tick 时刻的 CACurrentMediaTime 现盖；换算不可用时以 host clock 当前时间兜底，并强制单调递增
        var pts = lastComposedHostPTS ?? CMClockGetTime(CMClockGetHostTimeClock())
        if !pts.isValid || !pts.isNumeric { pts = CMClockGetTime(CMClockGetHostTimeClock()) }
        if let last = lastEnqueuedPTS, pts <= last { pts = last + CMTime(value: 1, timescale: 30) }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: out,
                                                       formatDescription: fd, sampleTiming: &timing,
                                                       sampleBufferOut: &sb) == noErr,
              let sb else { return }
        layer.enqueue(sb)
        framesEnqueued += 1
        lastEnqueuedPTS = pts
        lastPTSSeconds = pts.seconds
        lastSampleDuration = timing.duration
        if !firstFrameLogged {
            firstFrameLogged = true
            DiagLog.log("拼图 首帧入队：canvas=\(Int(canvasSize.width))x\(Int(canvasSize.height)) sources=\(sources.count) pts=\(String(format: "%.3f", pts.seconds)) PTS来源=\(lastPTSSource)")
        }
        // v1.2.6：首帧入队后才建控制器（官方示例时序）；后续帧此调用为无操作
        createControllerIfNeeded()
        let now = CACurrentMediaTime()
        if lastFrameSummaryAt == 0 {
            lastFrameSummaryAt = now
        } else if now - lastFrameSummaryAt >= 5 {
            DiagLog.log("拼图 帧汇总：累计入队 \(framesEnqueued) 帧，lastPTS=\(String(format: "%.3f", pts.seconds))，layerStatus=\(layer.status.rawValue)，ready=\(layer.isReadyForMoreMediaData)")
            lastFrameSummaryAt = now
        }
    }

    private func compose(into out: CVPixelBuffer) {
        let W = canvasSize.width, H = canvasSize.height
        var canvas = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1))
            .cropped(to: CGRect(x: 0, y: 0, width: W, height: H))
        let host = CACurrentMediaTime()
        // v1.2.6：顺带把本帧的 PTS 按官方口径换算出来——各源 videoOutput 的 itemTime→hostTime，
        // 焦点源优先，其次任意可用源；都不可用则置 nil，tick 以 host clock 兜底
        var focusHostPTS: CMTime?
        var anyHostPTS: CMTime?
        for s in sources {
            let itemTime = s.output.itemTime(forHostTime: host)
            let hostPTS = s.output.hostTime(forItemTime: itemTime)
            if hostPTS.isValid && hostPTS.isNumeric {
                if anyHostPTS == nil { anyHostPTS = hostPTS }
                if s.player === focusPlayer { focusHostPTS = hostPTS }
            }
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
        if let p = focusHostPTS ?? anyHostPTS {
            lastComposedHostPTS = p
            lastPTSSource = "itemTime→hostTime"
        } else {
            lastComposedHostPTS = nil
            lastPTSSource = "host clock 兜底"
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
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DiagLog.log("拼图 delegate didStop")
        DispatchQueue.main.async { [weak self] in self?.onStateChange?() }
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        DiagLog.log("拼图 delegate restoreUserInterface 询问 → 回 true")
        completionHandler(true)
    }
}

// MARK: 宿主视图（v1.2.6 按官方示例结构）：layerClass 即 AVSampleBufferDisplayLayer，
// 显示层是本视图的 backing layer 本人；拼图模式下本视图就是网格区域的可见主表面

final class CompositeHostView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var sampleBufferLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        sampleBufferLayer.videoGravity = .resizeAspect // App 内显示用；PiP 渲染尺寸由样本格式描述决定
        CompositePipEngine.shared.attachHostLayer(sampleBufferLayer)
        CompositePipEngine.shared.hostView = self
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        CompositePipEngine.shared.noteHostFrame(bounds, inWindow: window != nil)
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        CompositePipEngine.shared.noteHostFrame(bounds, inWindow: window != nil)
    }
}

struct CompositeLayerView: UIViewRepresentable {
    func makeUIView(context: Context) -> CompositeHostView { CompositeHostView(frame: .zero) }
    func updateUIView(_ view: CompositeHostView, context: Context) {}
}
