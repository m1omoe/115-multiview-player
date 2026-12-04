import SwiftUI
import AVKit
import AVFoundation

/// 单格播放器：一个 AVPlayer 播 HLS（AVURLAsset 带 Cookie/Referer 头，VideoToolbox 硬解）。
final class CellController: NSObject, ObservableObject, Identifiable, AVPictureInPictureControllerDelegate {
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
        pipPossibleObserver?.invalidate()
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
        if pipController?.isPictureInPictureActive == true { pipController?.stopPictureInPicture() }
        generation += 1
        player.pause()
        player.replaceCurrentItem(with: nil)
        item = nil; variants = []; selectedVariant = nil; isOriginal = false; qualityLabel = ""
        status = "待机"; isLoading = false
    }
    func setMuted(_ muted: Bool) { player.isMuted = muted }

    // MARK: 画中画（AVPictureInPictureController 绑定本格的 AVPlayerLayer）
    /// PlayerLayerView 拿到本格的 AVPlayerLayer 后调用；只建一次控制器
    func setupPip(layer: AVPlayerLayer) {
        guard pipController == nil else { return }
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let ctrl = AVPictureInPictureController(playerLayer: layer)
        ctrl.delegate = self
        pipController = ctrl
        pipPossibleObserver = ctrl.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] c, _ in
            DispatchQueue.main.async { self?.isPipPossible = c.isPictureInPicturePossible }
        }
    }
    func togglePip() {
        guard let ctrl = pipController else { return }
        if ctrl.isPictureInPictureActive { ctrl.stopPictureInPicture() } else { startPip() }
    }
    func startPip() {
        guard let ctrl = pipController, ctrl.isPictureInPicturePossible else { return }
        // 同一时间只允许一个 PiP：先停掉其他格子的
        if let owner = CellController.pipOwner, owner !== self {
            owner.pipController?.stopPictureInPicture()
        }
        CellController.pipOwner = self
        ctrl.startPictureInPicture()
    }
    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        isPipActive = true
        CellController.pipOwner = self
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        isPipActive = false
        if CellController.pipOwner === self { CellController.pipOwner = nil }
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        // 启动失败只复位状态，不影响格内正常播放
        isPipActive = false
        if CellController.pipOwner === self { CellController.pipOwner = nil }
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
