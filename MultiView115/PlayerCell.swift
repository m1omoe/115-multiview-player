import SwiftUI
import AVKit
import AVFoundation

/// 单格播放器：一个 AVPlayer 播 HLS（AVURLAsset 带 Cookie/Referer 头，VideoToolbox 硬解）。
/// 继承 NSObject 是为了给 PiP 控制器当 delegate（v1.2.2 起装 delegate 记系统回调）。
final class CellController: NSObject, ObservableObject, Identifiable {
    let index: Int
    var id: Int { index }
    let player = AVPlayer()
    @Published var item: VideoItem? = nil
    @Published var status: String = "待机"
    @Published var isLoading = false
    @Published var isLocked = false
    @Published var isPausedByUser = false
    @Published var variants: [API115.Variant] = []
    @Published var selectedVariant: API115.Variant? = nil
    @Published var isOriginal: Bool = false
    @Published var qualityLabel: String = ""
    @Published var videoSize: CGSize = .zero
    @Published var isPipPossible = false
    @Published var isPipActive = false
    var onEnded: ((CellController) -> Void)?
    var onFailed: ((CellController, String) -> Void)?
    private var endObserver: NSObjectProtocol?
    private var statusObserver: NSKeyValueObservation?
    private var sizeObserver: NSKeyValueObservation?
    private var generation = 0
    private var pipController: AVPictureInPictureController?
    private var pipPossibleObserver: NSKeyValueObservation?
    private var pipActiveObserver: NSKeyValueObservation?
    /// 本格是否为自动画中画目标（由 AppState 按出声格→主格规则维护，全局只给一格开）
    private var pipAutoStartDesired = false
    /// 本格最近一次拿到的 AVPlayerLayer（拼图模式销毁控制器后，切回单格模式按它重建）
    private weak var pipLayer: AVPlayerLayer?
    /// 拼图模式抑制标记：页面只留拼图一个控制器期间，setupPip 只存层、不建单格控制器
    private var pipSuppressed = false
    /// 全局同一时间只允许一个 PiP：记录当前持有 PiP 的格子（弱引用）
    private static weak var pipOwner: CellController?

    init(index: Int) {
        self.index = index
        super.init()
        player.actionAtItemEnd = .pause
    }
    deinit {
        if let o = endObserver { NotificationCenter.default.removeObserver(o) }
        statusObserver?.invalidate(); sizeObserver?.invalidate()
        pipPossibleObserver?.invalidate(); pipActiveObserver?.invalidate()
    }
    var isMain: Bool = false  // 由会话按布局设置

    func load(item: VideoItem, variants: [API115.Variant], variant: API115.Variant, autoplay: Bool) {
        generation += 1
        let gen = generation
        self.item = item
        self.variants = variants
        applyVariant(variant, autoplay: autoplay, gen: gen)
        status = "播放中"
    }
    func applyVariant(_ variant: API115.Variant, autoplay: Bool, gen: Int? = nil) {
        isOriginal = false
        selectedVariant = variant
        qualityLabel = variant.label
        let headers: [String: String] = [
            "Referer": "https://115.com/",
            "User-Agent": CookieVault.userAgent,
            "Cookie": CookieVault.shared.headerValue
        ]
        applyAsset(url: variant.url, headers: headers, autoplay: autoplay, gen: gen)
    }
    /// 原画直链播放：原文件下载直链 + 直链请求时的头（Cookie/UA 与取链时一致）
    func playOriginal(url: URL, headers: [String: String]) {
        generation += 1
        isOriginal = true
        selectedVariant = nil
        qualityLabel = "原画"
        applyAsset(url: url, headers: headers, autoplay: !isPausedByUser, gen: generation)
        status = "播放中"
    }
    private func applyAsset(url: URL, headers: [String: String], autoplay: Bool, gen: Int? = nil) {
        let g = gen ?? generation
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let pi = AVPlayerItem(asset: asset)
        pi.preferredForwardBufferDuration = 8
        if let o = endObserver { NotificationCenter.default.removeObserver(o) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: pi, queue: .main) { [weak self] _ in
            guard let self = self, self.generation == g else { return }
            self.onEnded?(self)
        }
        statusObserver?.invalidate()
        statusObserver = pi.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard let self = self, self.generation == g else { return }
            if item.status == .failed {
                let msg = item.error?.localizedDescription ?? "播放失败"
                DispatchQueue.main.async { self.onFailed?(self, msg) }
            } else if item.status == .readyToPlay {
                DispatchQueue.main.async { self.refreshPipState() }
            }
        }
        sizeObserver?.invalidate()
        sizeObserver = pi.observe(\.presentationSize, options: [.new]) { [weak self] item, _ in
            guard let self = self else { return }
            DispatchQueue.main.async { self.videoSize = item.presentationSize }
        }
        player.replaceCurrentItem(with: pi)
        isPausedByUser = !autoplay
        if autoplay { player.play() } else { player.pause() }
    }
    func switchQuality(_ variant: API115.Variant) {
        let wasPlaying = player.timeControlStatus == .playing
        let t = player.currentTime()
        applyVariant(variant, autoplay: wasPlaying)
        player.seek(to: t)
    }
    func togglePlay() {
        if player.timeControlStatus == .playing { player.pause(); isPausedByUser = true }
        else { player.play(); isPausedByUser = false }
    }
    func restart() { player.seek(to: .zero); player.play(); isPausedByUser = false }
    func stop() {
        stopPip()
        generation += 1
        player.pause()
        player.replaceCurrentItem(with: nil)
        item = nil; variants = []; selectedVariant = nil; isOriginal = false; qualityLabel = ""
        status = "待机"; isLoading = false
    }
    func setMuted(_ muted: Bool) { player.isMuted = muted }

    // MARK: 画中画（AVPictureInPictureController 绑定本格的 AVPlayerLayer；v1.2.2 起装 delegate 只记系统回调日志，状态仍靠 refreshPipState 读实际值维护）
    /// PlayerLayerView 拿到本格的 AVPlayerLayer 后调用；只建一次控制器
    func setupPip(layer: AVPlayerLayer) {
        pipLayer = layer
        guard pipController == nil else { return }
        guard !pipSuppressed else { return } // 拼图模式单控制器期间：只存层，不建
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            DiagLog.log("单格#\(index) setupPip：系统不支持 PiP，跳过")
            return
        }
        guard let ctrl = AVPictureInPictureController(playerLayer: layer) else {
            DiagLog.log("单格#\(index) setupPip：控制器创建失败（init 返回 nil）")
            return
        }
        pipController = ctrl
        ctrl.delegate = self
        DiagLog.log("单格#\(index) PiP 控制器已创建 控制器=\(ObjectIdentifier(ctrl))，应用自动标记 canStart=\(pipAutoStartDesired)")
        PipAutoStartLog.apply(controller: ctrl, enabled: pipAutoStartDesired, tag: "单格#\(index)")
        refreshPipState()
    }
    /// 拼图模式（v1.2.6 按官方示例单控制器结构）：销毁本格单格控制器并抑制重建，页面只留拼图那一个控制器
    func suppressPip() {
        pipSuppressed = true
        guard let ctrl = pipController else { return }
        DiagLog.log("单格#\(index) 控制器销毁（拼图模式单控制器）：控制器=\(ObjectIdentifier(ctrl)) active=\(ctrl.isPictureInPictureActive)")
        if ctrl.isPictureInPictureActive { ctrl.stopPictureInPicture() }
        pipPossibleObserver?.invalidate(); pipPossibleObserver = nil
        pipActiveObserver?.invalidate(); pipActiveObserver = nil
        pipController = nil
        isPipPossible = false
        isPipActive = false
        if CellController.pipOwner === self { CellController.pipOwner = nil }
    }
    /// 切回单格模式：解除抑制并按现有路径重建控制器（层还活着立刻建；层已随视图销毁则等 PlayerLayerView 回调 setupPip）
    func enablePip() {
        pipSuppressed = false
        if pipController == nil, let layer = pipLayer { setupPip(layer: layer) }
    }
    /// 设置本格是否为自动画中画目标：上滑回主屏/切到其他 App 时目标格自动弹画中画（系统「自动开启画中画」开时生效）
    func setPipAutoStart(_ enabled: Bool) {
        let changed = enabled != pipAutoStartDesired
        pipAutoStartDesired = enabled
        if let ctrl = pipController {
            PipAutoStartLog.apply(controller: ctrl, enabled: enabled, tag: "单格#\(index)")
        } else if changed {
            DiagLog.log("单格#\(index) 自动标记期望值变更为 \(enabled)（控制器未建，待 setupPip 应用）")
        }
    }
    /// 当前是否真在播放（自动 PiP 目标兜底挑选时用）
    var isPlayingNow: Bool { player.timeControlStatus == .playing }
    /// 刷新 PiP 可用/活跃状态（读控制器实际值；setupPip、每条新流就绪、格子重新出现时调用）
    func refreshPipState() {
        let p = pipController?.isPictureInPicturePossible ?? false
        let a = pipController?.isPictureInPictureActive ?? false
        if p != isPipPossible || a != isPipActive {
            DiagLog.log("单格#\(index) refreshPipState：possible \(isPipPossible)→\(p)，active \(isPipActive)→\(a)")
        }
        isPipPossible = p
        isPipActive = a
        if !isPipActive, CellController.pipOwner === self { CellController.pipOwner = nil }
    }
    /// 切换本格画中画：未开则开（先停掉其他格的 PiP，保证全局只有一个），已开则关
    func togglePip() {
        guard let ctrl = pipController else { return }
        if ctrl.isPictureInPictureActive {
            stopPip()
        } else {
            startPip()
        }
    }
    /// 直接启动本格 PiP（手动按钮与拼图兜底共用）：返回是否真的发出了启动调用
    @discardableResult
    func startPip() -> Bool {
        guard let ctrl = pipController else {
            DiagLog.log("单格#\(index) startPip：控制器为 nil，未启动")
            return false
        }
        guard ctrl.isPictureInPicturePossible else {
            DiagLog.log("单格#\(index) startPip：possible=false，未启动")
            return false
        }
        CompositePipEngine.shared.stopIfActive() // 全局只许一个 PiP：先停拼图那路
        if let owner = CellController.pipOwner, owner !== self { owner.stopPip() }
        CellController.pipOwner = self
        ctrl.startPictureInPicture()
        DiagLog.log("单格#\(index) startPip：已调用 startPictureInPicture")
        isPipActive = true // 先乐观标记，下一次 refreshPipState 以实际状态校正
        return true
    }
    /// 停掉任意一格的单格 PiP（拼图 PiP 启动前调用，保证全局只有一个 PiP）
    static func stopAnySinglePip() { pipOwner?.stopPip() }
    func stopPip() {
        if isPipActive { DiagLog.log("单格#\(index) stopPip") }
        pipController?.stopPictureInPicture()
        isPipActive = false
        if CellController.pipOwner === self { CellController.pipOwner = nil }
    }
}

// MARK: PiP 系统回调（v1.2.2 诊断：只记日志，尤其 failedToStart 的完整 error；restore 询问照常回 true）

extension CellController: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DiagLog.log("单格#\(index) delegate willStart")
    }
    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DiagLog.log("单格#\(index) delegate didStart")
        refreshPipState()
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        let e = error as NSError
        DiagLog.log("单格#\(index) delegate failedToStart：\(error.localizedDescription)（domain=\(e.domain) code=\(e.code)）")
        refreshPipState()
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DiagLog.log("单格#\(index) delegate didStop")
        refreshPipState()
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        DiagLog.log("单格#\(index) delegate restoreUserInterface 询问 → 回 true")
        completionHandler(true)
    }
}

/// AVPlayerLayer 视图：智能宽高比（脚本 smartAspectMode：比例接近时填充，否则完整显示）
struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    let videoSize: CGSize
    let smartAspect: Bool
    /// 把本格的 AVPlayerLayer 交出去（供 PiP 控制器绑定）；层实例稳定，重复回调无副作用
    var onLayer: ((AVPlayerLayer) -> Void)? = nil
    func makeUIView(context: Context) -> PlayerUIView {
        let v = PlayerUIView(player: player)
        onLayer?(v.playerLayer)
        return v
    }
    func updateUIView(_ view: PlayerUIView, context: Context) {
        view.player = player
        view.smartAspect = smartAspect
        view.videoSize = videoSize
        view.updateGravity()
        onLayer?(view.playerLayer)
    }
}
final class PlayerUIView: UIView {
    var player: AVPlayer? { didSet { playerLayer.player = player } }
    var smartAspect = true
    var videoSize: CGSize = .zero
    override static var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    init(player: AVPlayer) {
        super.init(frame: .zero)
        self.player = player
        playerLayer.player = player
        backgroundColor = .black
        updateGravity()
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() { super.layoutSubviews(); updateGravity() }
    func updateGravity() {
        guard smartAspect, videoSize.width > 0, videoSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            playerLayer.videoGravity = .resizeAspect
            return
        }
        let videoAspect = videoSize.width / videoSize.height
        let cellAspect = bounds.width / bounds.height
        // 与脚本一致的近似策略：宽高比接近（对数差 < 0.35）时填充铺满，否则完整显示
        playerLayer.videoGravity = abs(log(videoAspect / cellAspect)) < 0.35 ? .resizeAspectFill : .resizeAspect
    }
}
