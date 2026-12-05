import SwiftUI
import UIKit
import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import QuartzCore

/// 拼图画面合成引擎（v1.2.7 起只管渲染，不管画中画）：拼图模式下把各格帧级拼成一张画布，
/// 显示在网格区域的可见主表面（CompositeHostView 的 backing layer）上。
/// 管线：每格 AVPlayerItem 挂 AVPlayerItemVideoOutput 取帧 → CIContext 按布局槽位
/// 等比填充拼图 → CMSampleBuffer 喂 displayLayer。音频仍走原出声格 player，本层不带音频。
/// 画中画走各格常驻的单格控制器（焦点/出声格），与本引擎无关——拼图路 PiP 已在真机上
/// 证伪关闭（v1.2.0–v1.2.6 六版日志：全部前置条件验绿仍被系统 -1001 拒启），不再尝试。
final class CompositePipEngine: NSObject {
    static let shared = CompositePipEngine()

    /// 拼图内容层（v1.2.6 按苹果官方示例结构）：拼图宿主视图 CompositeHostView 的 backing layer 本人
    /// （layerClass 化），由宿主视图初始化时经 attachHostLayer 交进来；
    /// 宿主视图未挂载前为 nil，configure 会延后到挂载后补跑
    private(set) var displayLayer: AVSampleBufferDisplayLayer?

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
    private var formatDescription: CMVideoFormatDescription?
    // 诊断日志用：入队帧计数、首帧标记、样本层状态
    private var framesEnqueued = 0
    private var firstFrameLogged = false
    private var lastFrameSummaryAt: CFTimeInterval = 0
    private var lastLayerStatus: AVQueuedSampleBufferRenderingStatus = .unknown
    /// configure 时宿主层还没挂载：先存参数，attachHostLayer 时补跑
    private var deferredConfig: (slots: [(player: AVPlayer, rect: CGRect)], canvas: CGSize)?
    /// 最近一次 configure 的完整参数（宿主层中途换人时按它重建管线）
    private var lastConfig: (slots: [(player: AVPlayer, rect: CGRect)], canvas: CGSize)?
    /// 官方时间基——host-clock controlTimebase（configure 时设到显示层，起点=当前 host time，rate=1.0）
    private var controlTimebase: CMTimebase?
    /// 预留的合成侧 PTS（现行实现恒为 nil：PTS 统一在 tick 以 host clock 盖戳）
    private var lastComposedHostPTS: CMTime?
    /// 最近一帧 PTS 的来源（日志用，现行恒为 "host clock"）
    private var lastPTSSource = "无"
    /// 上一帧实际入队的 PTS（保证单调递增，防换算值回退被层拒收）
    private var lastEnqueuedPTS: CMTime?
    /// 宿主视图上报的 frame 与是否在窗口里（日志用；CALayer 无公开 window 属性，看宿主视图的）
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

    /// 官方时间基：host-clock controlTimebase 设到显示层（起点=当前 host time，rate=1.0）；已设则不重设
    private func setupControlTimebaseIfNeeded(_ layer: AVSampleBufferDisplayLayer) {
        if controlTimebase != nil, layer.controlTimebase != nil {
            DiagLog.log("拼图 configure：controlTimebase 已在（host-clock），不重设；入队 PTS 来源=host clock")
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
        DiagLog.log("拼图 configure：已设 host-clock controlTimebase（起点=当前 host time，rate=1.0）；入队 PTS 来源=host clock")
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
        // 官方时间基——host-clock controlTimebase（入队 PTS 同以 host clock 盖戳，天然自洽）
        setupControlTimebaseIfNeeded(layer)
        startLink()
        DiagLog.log("拼图 configure 完成：管线已启动 slots=\(slots.count) canvas=\(Int(canvas.width))x\(Int(canvas.height))")
    }

    /// 模式切走/总开关关/参与格不足时拆除管线
    func teardown() {
        teardownPipeline()
    }

    private func teardownPipeline() {
        if !sources.isEmpty {
            DiagLog.log("拼图管线拆除：sources=\(sources.count) 累计入队=\(framesEnqueued) 帧")
        }
        framesEnqueued = 0
        firstFrameLogged = false
        lastFrameSummaryAt = 0
        deferredConfig = nil
        lastComposedHostPTS = nil
        lastEnqueuedPTS = nil
        lastPTSSource = "无"
        displayLink?.invalidate(); displayLink = nil
        for s in sources { detach(s) }
        sources = []
        bufferPool = nil
        formatDescription = nil
        configKey = ""
        displayLayer?.flush()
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
        // PTS 直接盖 host clock 当前时间——显示层 controlTimebase 正以 host clock 为源时钟，天然自洽；
        // 无效时重取 host clock 时间，并强制单调递增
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
        if !firstFrameLogged {
            firstFrameLogged = true
            DiagLog.log("拼图 首帧入队：canvas=\(Int(canvasSize.width))x\(Int(canvasSize.height)) sources=\(sources.count) pts=\(String(format: "%.3f", pts.seconds)) PTS来源=\(lastPTSSource)")
        }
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
        // PTS 统一由 tick 以 host clock 盖戳：hostTime(forItemTime:) 在 AVPlayer 与 AVPlayerItemVideoOutput 上均不存在
        // （第 59/60 跑编译实证），itemTime→hostTime 换算路作废；显示层 controlTimebase 同以 host clock 为源，盖戳天然自洽
        lastComposedHostPTS = nil
        lastPTSSource = "host clock"
        ciContext.render(canvas, to: out)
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
