import SwiftUI
import UIKit
import AVKit
import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import QuartzCore

/// 拼图画面合成引擎 + 拼图画中画（v1.2.9 按深度调研清单再战）：拼图模式下把各格帧级拼成一张画布，
/// 显示在网格区域的可见主表面（CompositeHostView 的 backing layer）上，并可把这张拼图表面
/// 作为样本缓冲内容源开画中画（全部画面拼进一个 PiP 窗口）。
/// 管线：每格 AVPlayerItem 挂 AVPlayerItemVideoOutput 取帧 → CIContext 按布局槽位
/// 等比填充拼图 → CMSampleBuffer 经 sampleBufferRenderer 喂 displayLayer。音频仍走原出声格 player。
/// v1.2.0–v1.2.6 六版拼图 PiP 全被系统 -1001 拒、v1.2.7 曾收尾删除；调研证实同技术有上架 App
/// 在用，我方缺的是成功案例的标配项，本版逐项落实：
/// ①failedToStart 记完整 NSError（failureReason/userInfo 全量）；②播放委托 timeRange 恒 (0,+inf)、
/// 控制器 requiresLinearPlayback=true、状态变化与创建后调 invalidatePlaybackState()；
/// ③入队 PTS 改帧计数（timescale 30、无 controlTimebase、DTS invalid）；
/// ④入队/就绪/状态改走 layer.sampleBufferRenderer（iOS 17+ 现行 API）；
/// ⑤format description 按画布尺寸缓存一份复用；⑥主动调起失败走 350/600/900/1200ms 重试阶梯。
final class CompositePipEngine: NSObject {
    static let shared = CompositePipEngine()

    /// 拼图内容层（v1.2.6 按苹果官方示例结构）：拼图宿主视图 CompositeHostView 的 backing layer 本人
    /// （layerClass 化），由宿主视图初始化时经 attachHostLayer 交进来；
    /// 宿主视图未挂载前为 nil，configure 会延后到挂载后补跑
    private(set) var displayLayer: AVSampleBufferDisplayLayer?
    /// 样本缓冲渲染器（iOS 17+ 现行入口）：入队、就绪、状态都经它，不再直用 layer 的旧 API
    private var renderer: AVSampleBufferVideoRenderer? { displayLayer?.sampleBufferRenderer }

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
    private var canvasSize = CGSize(width: 1280, height: 720)
    private var configKey = ""
    private var displayLink: CADisplayLink?
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var bufferPool: CVPixelBufferPool?
    /// format description 缓存：按画布尺寸只建一份复用，尺寸变了才重建（跨管线重建也复用）
    private var formatDescription: CMVideoFormatDescription?
    private var formatDescriptionCanvas: CGSize = .zero
    // 诊断日志用：入队帧计数、首帧标记、渲染器状态
    private var framesEnqueued = 0
    private var firstFrameLogged = false
    private var lastFrameSummaryAt: CFTimeInterval = 0
    private var lastRendererStatus: AVQueuedSampleBufferRenderingStatus = .unknown
    /// 帧计数 PTS（清单③）：帧序号自增、timescale 30；控制器存活期内不归零（保单调）
    private var frameCounter: Int64 = 0
    private var lastFramePTS: CMTime = .invalid
    /// configure 时宿主层还没挂载：先存参数，attachHostLayer 时补跑
    private var deferredConfig: (slots: [(player: AVPlayer, rect: CGRect)], canvas: CGSize)?
    /// 最近一次 configure 的完整参数（宿主层中途换人时按它重建管线）
    private var lastConfig: (slots: [(player: AVPlayer, rect: CGRect)], canvas: CGSize)?
    /// 宿主视图上报的 frame 与是否在窗口里（日志用；CALayer 无公开 window 属性，看宿主视图的）
    private(set) var hostFrame: CGRect = .zero
    private(set) var hostInWindow = false
    func noteHostFrame(_ frame: CGRect, inWindow: Bool) {
        hostFrame = frame
        hostInWindow = inWindow
    }

    // MARK: 拼图画中画状态（v1.2.9）

    private var pipController: AVPictureInPictureController?
    /// 本轮管线是否已尝试过建控制器（防每帧重试刷日志）；管线拆除时复位
    private var pipCreateAttempted = false
    /// 本引擎是否为自动画中画目标（AppState 路由维护：拼图路由时 true，其余 false）
    private var pipAutoStartDesired = false
    /// 焦点（出声格）player：播放委托的暂停判定与 setPlaying 转发都以它为准
    private weak var focusPlayer: AVPlayer?
    private var focusStatusObserver: NSKeyValueObservation?
    /// start 重试阶梯的待执行项（清单⑥）
    private var startRetryItems: [DispatchWorkItem] = []
    /// 拼图 PiP 停止回调（AppState 挂：didStop 后立即跑对账恢复播放，不等 scenePhase）
    var onPipStopped: (() -> Void)?
    /// 拼图 PiP 窗口播放/暂停转发（AppState 挂：作用于出声格并同步其意图标记）
    var onPipSetPlaying: ((Bool) -> Void)?

    var pipPossible: Bool { pipController?.isPictureInPicturePossible ?? false }
    var pipActive: Bool { pipController?.isPictureInPictureActive ?? false }

    private override init() { super.init() }

    private func tcsText(_ player: AVPlayer?) -> String {
        guard let player else { return "无" }
        switch player.timeControlStatus {
        case .playing: return "playing"
        case .paused: return "paused"
        case .waitingToPlayAtSpecifiedRate: return "waiting"
        @unknown default: return "unknown"
        }
    }

    /// 日志用 layerReady 取值：isReadyForDisplay 需 iOS 17.4+，部署目标 17.0 必须守卫
    /// （v1.2.2 踩过同一坑）；低版本回退用 renderer.status 是否 .rendering 代替
    private func layerReadyValue(_ layer: AVSampleBufferDisplayLayer?) -> Bool {
        guard let layer else { return false }
        if #available(iOS 17.4, *) {
            return layer.isReadyForDisplay
        }
        return layer.sampleBufferRenderer.status == .rendering
    }

    // MARK: 宿主层挂载（v1.2.6 backing layer 化）

    /// CompositeHostView 初始化时把它的 backing layer（layerClass = AVSampleBufferDisplayLayer）交进来。
    /// 层换人且管线已在跑：按最近一次 configure 参数在新层上重建；有延后配置则补跑。
    func attachHostLayer(_ layer: AVSampleBufferDisplayLayer) {
        guard displayLayer !== layer else { return }
        let hadPipeline = !sources.isEmpty
        displayLayer = layer
        DiagLog.log("拼图 宿主层挂载：backing layer 已接管（layerClass 化）hadPipeline=\(hadPipeline)")
        if hadPipeline, let c = lastConfig {
            teardownPipeline()
            configure(slots: c.slots, canvas: c.canvas)
        } else if let d = deferredConfig {
            deferredConfig = nil
            DiagLog.log("拼图 宿主层挂载：补跑此前延后的 configure")
            configure(slots: d.slots, canvas: d.canvas)
        }
    }

    // MARK: 配置 / 拆除

    /// 按槽位配置管线。结构未变时直接返回，不重建。
    func configure(slots: [(player: AVPlayer, rect: CGRect)], canvas: CGSize) {
        lastConfig = (slots: slots, canvas: canvas)
        let key = "\(Int(canvas.width))x\(Int(canvas.height))|" + slots.map {
            "\(ObjectIdentifier($0.player).hashValue)@\(Int($0.rect.minX)),\(Int($0.rect.minY)),\(Int($0.rect.width)),\(Int($0.rect.height))"
        }.joined(separator: ";")
        if key == configKey, !sources.isEmpty || deferredConfig != nil {
            return
        }
        teardownPipeline()
        configKey = key
        canvasSize = canvas
        guard let layer = displayLayer else {
            // 宿主视图还没挂载（backing layer 不存在）：存参数延后，attachHostLayer 时补跑
            deferredConfig = (slots: slots, canvas: canvas)
            DiagLog.log("拼图 configure：宿主层未挂载，延后配置（等 backing layer 挂载后补跑）slots=\(slots.count)")
            return
        }
        sources = slots.map { Source(player: $0.player, rect: $0.rect) }
        for s in sources { attach(s) }
        setupPoolAndFormat()
        // 清单③：帧计数 PTS 方案不用 controlTimebase——v1.2.6 设过的 host-clock timebase 在此清掉
        if layer.controlTimebase != nil {
            layer.controlTimebase = nil
            DiagLog.log("拼图 configure：controlTimebase 已清为 nil（帧计数 PTS 方案）")
        } else {
            DiagLog.log("拼图 configure：controlTimebase=nil（帧计数 PTS 方案）")
        }
        startLink()
        DiagLog.log("拼图 configure 完成：管线已启动，控制器待首帧入队后创建 slots=\(slots.count) canvas=\(Int(canvas.width))x\(Int(canvas.height))")
    }

    /// 模式切走/总开关关/参与格不足时全拆（含拼图 PiP 控制器）
    func teardown() {
        cancelStartRetries()
        if pipActive {
            DiagLog.log("拼图 teardown：PiP 进行中，先 stopPictureInPicture")
            pipController?.stopPictureInPicture()
        }
        destroyPipController(reason: "teardown")
        teardownPipeline()
    }

    private func teardownPipeline() {
        if !sources.isEmpty {
            DiagLog.log("拼图管线拆除：sources=\(sources.count) 累计入队=\(framesEnqueued) 帧")
        }
        // 控制器处置：进行中保留（层是宿主 backing layer、身份不变，重建管线继续喂同一层）；
        // 未进行则销毁，下一轮管线首帧后按新结构重建
        let controllerKept = pipController != nil && pipActive
        if pipController != nil && !controllerKept {
            destroyPipController(reason: "管线拆除")
        } else if controllerKept {
            DiagLog.log("拼图管线拆除：PiP 进行中，控制器保留（继续喂同一层）")
        }
        if !controllerKept {
            // 帧计数归零只在控制器已销毁时做（新控制器配新时间线）；控制器存活期内归零会破坏单调
            frameCounter = 0
            lastFramePTS = .invalid
        }
        pipCreateAttempted = false
        framesEnqueued = 0
        firstFrameLogged = false
        lastFrameSummaryAt = 0
        deferredConfig = nil
        displayLink?.invalidate(); displayLink = nil
        for s in sources { detach(s) }
        sources = []
        bufferPool = nil
        configKey = ""
        renderer?.flush()
    }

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
        bufferPool = nil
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
        // 清单⑤：format description 按画布尺寸缓存一份，尺寸未变直接复用，禁止逐帧/逐轮新建
        if formatDescription != nil, formatDescriptionCanvas == canvasSize {
            DiagLog.log("拼图 formatDescription：复用缓存（canvas=\(Int(canvasSize.width))x\(Int(canvasSize.height)) 未变）")
            return
        }
        var pb: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb) == kCVReturnSuccess,
              let pb else { return }
        var fd: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &fd) == noErr,
              let fd else { return }
        formatDescription = fd
        formatDescriptionCanvas = canvasSize
        DiagLog.log("拼图 formatDescription：新建并缓存（canvas=\(Int(canvasSize.width))x\(Int(canvasSize.height))）")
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
              displayLayer != nil, let renderer = renderer else { return }
        // 格子换片/切画质后 currentItem 变了：把 output 迁到新 item，旧帧作废
        for s in sources where s.player.currentItem !== s.attachedItem {
            if let old = s.attachedItem { old.remove(s.output) }
            s.attachedItem = s.player.currentItem
            s.lastBuffer = nil
            if let item = s.attachedItem { item.add(s.output) }
            DiagLog.log("拼图 videoOutput 迁移到新 item：槽位(\(Int(s.rect.minX)),\(Int(s.rect.minY))) item=\(s.attachedItem == nil ? "nil" : "有")")
        }
        // 渲染器状态只在变化时记（失败时带 error）
        let rendererStatus = renderer.status
        if rendererStatus != lastRendererStatus {
            lastRendererStatus = rendererStatus
            if rendererStatus == .failed {
                DiagLog.log("拼图 sampleBufferRenderer status → failed：\(renderer.error?.localizedDescription ?? "无错误信息")")
            } else {
                DiagLog.log("拼图 sampleBufferRenderer status → \(rendererStatus.rawValue)")
            }
        }
        if renderer.status == .failed { renderer.flush(); return }
        guard renderer.isReadyForMoreMediaData else { return }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == kCVReturnSuccess,
              let out else { return }
        compose(into: out)
        // 清单③：PTS 用帧计数（帧序号/30s），duration 1/30，DTS invalid，无 controlTimebase——
        // 与已出货的 Agora 等样本缓冲 PiP 同款时间戳方案；帧序号只增，单调天然成立
        frameCounter += 1
        let pts = CMTime(value: frameCounter, timescale: 30)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: out,
                                                       formatDescription: fd, sampleTiming: &timing,
                                                       sampleBufferOut: &sb) == noErr,
              let sb else { return }
        renderer.enqueue(sb)
        framesEnqueued += 1
        lastFramePTS = pts
        if !firstFrameLogged {
            firstFrameLogged = true
            DiagLog.log("拼图 首帧入队：canvas=\(Int(canvasSize.width))x\(Int(canvasSize.height)) sources=\(sources.count) pts=\(String(format: "%.3f", pts.seconds)) PTS来源=帧计数（timescale 30，无 controlTimebase）")
        }
        // 控制器延后创建：首帧已入队、层已在渲染后才建（清单外的既有口径，v1.2.6 起）
        if framesEnqueued == 1 { createPipControllerIfNeeded() }
        let now = CACurrentMediaTime()
        if lastFrameSummaryAt == 0 {
            lastFrameSummaryAt = now
        } else if now - lastFrameSummaryAt >= 5 {
            var line = "拼图 帧汇总：累计入队 \(framesEnqueued) 帧，lastPTS=\(String(format: "%.3f", lastFramePTS.seconds))，rendererStatus=\(renderer.status.rawValue)，ready=\(renderer.isReadyForMoreMediaData)"
            if pipController != nil { line += "，拼图PiP possible=\(pipPossible) active=\(pipActive)" }
            DiagLog.log(line)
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

    // MARK: 拼图画中画（v1.2.9 按调研清单回归）

    /// 控制器延后创建：首帧入队后由 tick 调用。清单②：requiresLinearPlayback=true，
    /// 创建后立即调 invalidatePlaybackState()；自动标记按路由期望值应用。
    private func createPipControllerIfNeeded() {
        guard pipController == nil, !pipCreateAttempted else { return }
        pipCreateAttempted = true
        guard let layer = displayLayer else { return }
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            DiagLog.log("拼图 PiP：系统不支持 PiP，跳过控制器创建")
            return
        }
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: layer, playbackDelegate: self)
        let ctrl = AVPictureInPictureController(contentSource: source)
        ctrl.delegate = self
        ctrl.requiresLinearPlayback = true
        pipController = ctrl
        DiagLog.log("拼图 PiP 控制器创建（首帧已入队）：已入队帧数=\(framesEnqueued) rendererReady=\(renderer?.isReadyForMoreMediaData ?? false) rendererStatus=\(renderer?.status.rawValue ?? -1) layerReady=\(layerReadyValue(layer)) hostInWindow=\(hostInWindow) requiresLinearPlayback=true 控制器=\(ObjectIdentifier(ctrl))")
        PipAutoStartLog.apply(controller: ctrl, enabled: pipAutoStartDesired, tag: "拼图")
        ctrl.invalidatePlaybackState()
        DiagLog.log("拼图 PiP：控制器创建后已调 invalidatePlaybackState()")
    }

    private func destroyPipController(reason: String) {
        guard let ctrl = pipController else { return }
        cancelStartRetries()
        pipController = nil
        DiagLog.log("拼图 PiP 控制器销毁（\(reason)）：控制器=\(ObjectIdentifier(ctrl))")
    }

    /// 设置本引擎是否为自动画中画目标（拼图路由时 true）：写入后读回核对（PipAutoStartLog）
    func setPipAutoStart(_ enabled: Bool) {
        let changed = enabled != pipAutoStartDesired
        pipAutoStartDesired = enabled
        if let ctrl = pipController {
            PipAutoStartLog.apply(controller: ctrl, enabled: enabled, tag: "拼图")
        } else if changed {
            DiagLog.log("拼图 自动标记期望值变更为 \(enabled)（控制器未建，待首帧后创建时应用）")
        }
    }

    /// 焦点（出声格）player 登记：换焦点时重挂 timeControlStatus 观察——
    /// 焦点格播放/暂停/缓冲状态每次变化后都调 invalidatePlaybackState()（清单②）
    func setFocusPlayer(_ player: AVPlayer?) {
        if focusPlayer !== player {
            focusStatusObserver?.invalidate(); focusStatusObserver = nil
            focusPlayer = player
            if let player {
                focusStatusObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.pipController != nil else { return }
                        DiagLog.log("拼图 焦点格播放状态变化（tcs=\(self.tcsText(p)) rate=\(p.rate)），调 invalidatePlaybackState()")
                        self.invalidatePipPlaybackState()
                    }
                }
            }
            DiagLog.log("拼图 焦点 player 已更新：\(player == nil ? "nil" : "有")")
        }
        invalidatePipPlaybackState()
    }

    /// 播放状态刷新通知（清单②）：控制器在时调 invalidatePlaybackState()，让系统重查委托
    func invalidatePipPlaybackState() {
        pipController?.invalidatePlaybackState()
    }

    /// 主动调起拼图 PiP（切出时 AppState 调用；手动按钮走 togglePip）：
    /// 发出首次 start 后挂 350/600/900/1200ms 重试阶梯（清单⑥）。返回是否发出了首次调用。
    @discardableResult
    func startPip() -> Bool {
        guard let ctrl = pipController else {
            DiagLog.log("拼图 startPip：控制器为 nil，未启动")
            return false
        }
        guard ctrl.isPictureInPicturePossible else {
            DiagLog.log("拼图 startPip：possible=false，未启动")
            return false
        }
        if ctrl.isPictureInPictureActive {
            DiagLog.log("拼图 startPip：已 active，无需调起")
            return true
        }
        cancelStartRetries()
        performStartAttempt(1)
        scheduleStartRetries()
        return true
    }

    func stopPip() {
        cancelStartRetries()
        if pipActive { DiagLog.log("拼图 stopPip") }
        pipController?.stopPictureInPicture()
    }

    /// 格子菜单画中画按钮：未开则开（带重试阶梯），已开则关
    func togglePip() {
        if pipActive { stopPip() } else { startPip() }
    }

    private func performStartAttempt(_ n: Int) {
        guard let ctrl = pipController else {
            DiagLog.log("拼图 start#\(n)：控制器为 nil，放弃")
            return
        }
        if ctrl.isPictureInPictureActive {
            DiagLog.log("拼图 start#\(n)：已 active，跳过")
            return
        }
        let r = renderer
        DiagLog.log("拼图 start#\(n) 全量状态：possible=\(ctrl.isPictureInPicturePossible) active=false rendererStatus=\(r?.status.rawValue ?? -1) rendererError=\(r?.error?.localizedDescription ?? "无") rendererReady=\(r?.isReadyForMoreMediaData ?? false) layerReady=\(layerReadyValue(displayLayer)) 累计入队=\(framesEnqueued) lastPTS=\(String(format: "%.3f", lastFramePTS.seconds)) controlTimebase=\(displayLayer?.controlTimebase == nil ? "nil" : "非nil") hostInWindow=\(hostInWindow) hostFrame=\(Int(hostFrame.width))x\(Int(hostFrame.height)) 焦点rate=\(focusPlayer?.rate ?? -1) 焦点tcs=\(tcsText(focusPlayer))")
        ctrl.startPictureInPicture()
        DiagLog.log("拼图 start#\(n)：已调用 startPictureInPicture")
    }

    /// 重试阶梯（清单⑥）：首次 start 后 +350/+600/+900/+1200ms 各重试一次；
    /// 已 active 立即停；possible 转 false 停；App 已回前台（active）停——只在切出过程中试。
    private func scheduleStartRetries() {
        let delays: [TimeInterval] = [0.35, 0.6, 0.9, 1.2]
        for (i, d) in delays.enumerated() {
            let attempt = i + 2
            let item = DispatchWorkItem { [weak self] in
                guard let self, let ctrl = self.pipController else { return }
                if ctrl.isPictureInPictureActive {
                    DiagLog.log("拼图 重试#\(attempt)：已 active，停重试")
                    self.cancelStartRetries()
                    return
                }
                guard ctrl.isPictureInPicturePossible else {
                    DiagLog.log("拼图 重试#\(attempt)：possible=false，停重试")
                    self.cancelStartRetries()
                    return
                }
                let appState = UIApplication.shared.applicationState
                guard appState != .active else {
                    DiagLog.log("拼图 重试#\(attempt)：App 已回前台（active），停重试")
                    self.cancelStartRetries()
                    return
                }
                DiagLog.log("拼图 重试#\(attempt)：appState=\(appState.rawValue)，再试 start")
                self.performStartAttempt(attempt)
            }
            startRetryItems.append(item)
            DispatchQueue.main.asyncAfter(deadline: .now() + d, execute: item)
        }
    }

    private func cancelStartRetries() {
        for item in startRetryItems { item.cancel() }
        startRetryItems = []
    }
}

// MARK: 拼图 PiP 系统回调（控制器 delegate：全量记录；failedToStart 记完整 NSError——清单①）

extension CompositePipEngine: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DiagLog.log("拼图 delegate willStart")
    }
    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DiagLog.log("拼图 delegate didStart")
        cancelStartRetries()
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        // 清单①：只记 domain/code 等于蒙眼——localizedFailureReason 与 userInfo 全量才是系统给的真正原因
        let e = error as NSError
        var parts = ["拼图 delegate failedToStart：\(e.localizedDescription)（domain=\(e.domain) code=\(e.code)）"]
        if let r = e.localizedFailureReason { parts.append("failureReason=\(r)") }
        if let s = e.localizedRecoverySuggestion { parts.append("recoverySuggestion=\(s)") }
        if let h = e.helpAnchor { parts.append("helpAnchor=\(h)") }
        for key in e.userInfo.keys.sorted() {
            parts.append("userInfo[\(key)]=\(String(describing: e.userInfo[key]))")
        }
        DiagLog.log(parts.joined(separator: " "))
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DiagLog.log("拼图 delegate didStop")
        cancelStartRetries()
        // PiP 一停立刻通知 AppState 跑对账恢复（与单格路同一口径，不等 scenePhase 回 active）
        onPipStopped?()
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        DiagLog.log("拼图 delegate restoreUserInterface 询问 → 回 true")
        completionHandler(true)
    }
}

// MARK: 拼图 PiP 播放委托（样本缓冲内容源：系统问答全走这里，逐项记日志）

extension CompositePipEngine: AVPictureInPictureSampleBufferPlaybackDelegate {
    /// 系统要求播放/暂停：播放照常转发；暂停只在 PiP 进行中转发（PiP 窗口按了暂停），
    /// 未 active 时的 setPlaying(false) 是启动失败/切后台的系统误伤，只记日志不执行（v1.2.5 教训）
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        DiagLog.log("拼图 delegate setPlaying → \(playing)（当时拼图active=\(pipActive) 焦点rate=\(focusPlayer?.rate ?? -1) 焦点tcs=\(tcsText(focusPlayer))）")
        if playing {
            if let cb = onPipSetPlaying { cb(true) } else { focusPlayer?.play() }
        } else if pipActive {
            if let cb = onPipSetPlaying { cb(false) } else { focusPlayer?.pause() }
        } else {
            DiagLog.log("拼图 delegate setPlaying(false)：PiP 未 active，忽略不执行（防误伤）")
        }
    }
    /// 清单②：live 口径恒回 (0, +inf)——有限范围必须包含图层时间线当前时刻，帧计数时间线下只有无限范围安全
    func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        DiagLog.log("拼图 delegate timeRange：恒回 start=0.000 duration=+inf（live 口径）")
        return CMTimeRange(start: .zero, duration: .positiveInfinity)
    }
    /// 暂停判定（v1.2.4 改判口径）：仅焦点格真暂停（rate=0 且 timeControlStatus=.paused）才回 true，缓冲 waiting 不算暂停
    func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        let paused = focusPlayer.map { $0.rate == 0 && $0.timeControlStatus == .paused } ?? true
        DiagLog.log("拼图 delegate isPlaybackPaused → \(paused)（焦点rate=\(focusPlayer?.rate ?? -1) 焦点tcs=\(tcsText(focusPlayer))）")
        return paused
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newSize: CMVideoDimensions) {
        DiagLog.log("拼图 delegate didTransitionToRenderSize：\(newSize.width)x\(newSize.height)")
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        DiagLog.log("拼图 delegate skipByInterval：\(String(format: "%.1f", skipInterval.seconds))s（requiresLinearPlayback 下不应触发，直接完成）")
        completionHandler()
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
        sampleBufferLayer.videoGravity = .resizeAspect // App 内显示用
        CompositePipEngine.shared.attachHostLayer(sampleBufferLayer)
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
