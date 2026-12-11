import SwiftUI
import WebKit
import UIKit

struct BrowserWebView: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
}

/// Guaranteed top-edge (y = 0) aspect-fill image — completely immune to SwiftUI `.scaledToFill()` vertical centering.
struct TopAlignedFillImage: View {
    let image: UIImage

    var body: some View {
        GeometryReader { geo in
            let iw = max(1, image.size.width)
            let ih = max(1, image.size.height)
            let scale = max(geo.size.width / iw, geo.size.height / ih)
            let drawW = iw * scale
            let drawH = ih * scale
            Image(uiImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: drawW, height: drawH)
                .position(x: geo.size.width * 0.5, y: drawH * 0.5)
        }
        .clipped()
    }
}

struct HeroMorphCommand: Equatable {
    enum Kind: Equatable {
        case idle
        case shrinkToCard(rect: CGRect, corner: CGFloat, borderColor: UIColor, safeTop: CGFloat)
        case expandFromCard(rect: CGRect, corner: CGFloat, borderColor: UIColor, safeTop: CGFloat)
    }
    let id: UUID
    let kind: Kind

    init(id: UUID = UUID(), kind: Kind) {
        self.id = id
        self.kind = kind
    }
}

/// Locked-120fps native Core Animation Render-Server Safari Hero Zoom host for WKWebView.
/// CRITICAL DESIGN: WKWebView NEVER moves, NEVER detaches on tab switch, and NEVER toggles contentInsetAdjustmentBehavior!
/// During Hero Zoom flights, a hardware-cloned 3x Retina portal (`webView.snapshotView(afterScreenUpdates: false)`) or
/// pixel-aligned 2x Retina fallback animates inside `clipView`, guaranteeing ZERO scroll drift, ZERO 59pt jump, and ZERO blink!
final class HeroBrowserHostView: UIView {
    private let webViewContainer = UIView()
    private let clipView = UIView()
    private let scaleView = UIView()
    private let fallbackTopFillView = UIView()
    private let fallbackImageView = UIImageView()
    private var activePortalView: UIView?
    private weak var currentWebView: WKWebView?
    private var lastAppliedCommandID: UUID?
    private var pendingCommand: HeroMorphCommand?
    private var isInMorphPose = false
    private var lastBoundsSize: CGSize = .zero
    private var lastSafeTop: CGFloat = 0
    private var fallbackImageSize: CGSize = .zero
    private var currentAnimToken = UUID()
    private var currentIsCommitted = false
    private var currentFallbackSnapshot: UIImage?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = false

        webViewContainer.backgroundColor = .clear
        webViewContainer.clipsToBounds = true
        addSubview(webViewContainer)

        clipView.backgroundColor = .clear
        clipView.clipsToBounds = true
        clipView.layer.cornerCurve = .continuous
        clipView.isHidden = true
        clipView.isUserInteractionEnabled = false
        addSubview(clipView)

        scaleView.backgroundColor = .clear
        scaleView.clipsToBounds = false
        clipView.addSubview(scaleView)

        fallbackTopFillView.isUserInteractionEnabled = false
        scaleView.addSubview(fallbackTopFillView)

        fallbackImageView.isUserInteractionEnabled = false
        fallbackImageView.contentMode = .scaleToFill
        fallbackImageView.clipsToBounds = true
        scaleView.addSubview(fallbackImageView)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 1, bounds.height > 1 else { return }
        let sizeChanged = abs(bounds.width - lastBoundsSize.width) > 0.5 || abs(bounds.height - lastBoundsSize.height) > 0.5
        lastBoundsSize = bounds.size

        webViewContainer.frame = bounds
        for sub in webViewContainer.subviews {
            if sub.frame != webViewContainer.bounds {
                sub.frame = webViewContainer.bounds
            }
        }

        if let pending = pendingCommand {
            pendingCommand = nil
            layoutBaseFullScreen()
            execute(command: pending, allowLivePortal: false)
            return
        }

        if !isInMorphPose || sizeChanged {
            layoutBaseFullScreen()
        }
    }

    private func layoutBaseFullScreen() {
        UIView.performWithoutAnimation {
            clipView.layer.removeAllAnimations()
            scaleView.layer.removeAllAnimations()
            activePortalView?.removeFromSuperview()
            activePortalView = nil
            clipView.isHidden = true
            clipView.alpha = 1.0
            clipView.frame = bounds
            clipView.layer.cornerRadius = 0
            clipView.layer.borderWidth = 0
            scaleView.transform = .identity
            scaleView.bounds = CGRect(origin: .zero, size: bounds.size)
            scaleView.center = CGPoint(x: bounds.width * 0.5, y: bounds.height * 0.5)
            webViewContainer.alpha = 1.0
            layoutFallbackViews()
        }
    }

    private func layoutFallbackViews() {
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }
        let safeTop = max(lastSafeTop, currentWebView?.scrollView.adjustedContentInset.top ?? lastSafeTop)
        fallbackTopFillView.frame = CGRect(x: 0, y: 0, width: w, height: safeTop)
        let availH = max(1, h - safeTop)
        if fallbackImageSize.width > 1 && fallbackImageSize.height > 1 {
            let aspect = fallbackImageSize.height / fallbackImageSize.width
            let drawH = max(availH, w * aspect)
            fallbackImageView.frame = CGRect(x: 0, y: safeTop, width: w, height: drawH)
        } else {
            fallbackImageView.frame = CGRect(x: 0, y: safeTop, width: w, height: availH)
        }
    }

    func updateContent(
        webView: WKWebView,
        fallbackSnapshot: UIImage?,
        topColor: UIColor,
        isWebViewCommitted: Bool,
        safeTop: CGFloat,
        command: HeroMorphCommand
    ) {
        lastSafeTop = safeTop
        currentIsCommitted = isWebViewCommitted
        currentFallbackSnapshot = fallbackSnapshot

        let wasSameVisibleWebView = (currentWebView === webView && !webView.isHidden && webView.superview === webViewContainer && webViewContainer.alpha > 0.9)

        // Keep visited WKWebViews attached & hidden in-place (NEVER removeFromSuperview on tab switch!)
        // so safeAreaInsets, scroll offset, and GPU tiles remain 100% preserved across tab switches!
        if webView.superview !== webViewContainer {
            webView.autoresizingMask = []
            webView.frame = webViewContainer.bounds.width > 1 ? webViewContainer.bounds : bounds
            webViewContainer.addSubview(webView)
        }
        if currentWebView !== webView {
            currentWebView?.isHidden = true
            currentWebView = webView
        }
        webView.isHidden = false
        webViewContainer.bringSubviewToFront(webView)

        fallbackTopFillView.backgroundColor = topColor
        if fallbackImageView.image !== fallbackSnapshot {
            fallbackImageView.image = fallbackSnapshot
            fallbackImageSize = fallbackSnapshot?.size ?? .zero
            layoutFallbackViews()
        }

        if lastAppliedCommandID != command.id {
            lastAppliedCommandID = command.id
            if bounds.width <= 1 || bounds.height <= 1 {
                pendingCommand = command
            } else {
                let allowLivePortal: Bool
                switch command.kind {
                case .shrinkToCard:
                    allowLivePortal = wasSameVisibleWebView
                case .expandFromCard:
                    allowLivePortal = wasSameVisibleWebView && isWebViewCommitted
                case .idle:
                    allowLivePortal = false
                }
                execute(command: command, allowLivePortal: allowLivePortal)
            }
        }
    }

    private func convertGlobalRect(_ raw: CGRect) -> CGRect {
        let w = bounds.width
        let h = bounds.height
        guard raw.width > 20 && raw.height > 20 else {
            return CGRect(x: w * 0.5 - 88, y: h * 0.5 - 115, width: 176, height: 230)
        }
        if let win = self.window {
            return self.convert(raw, from: win)
        }
        return raw
    }

    private func animateBorderWidth(from: CGFloat, to: CGFloat, duration: TimeInterval) {
        let anim = CASpringAnimation(keyPath: "borderWidth")
        anim.fromValue = from
        anim.toValue = to
        anim.mass = 1.0
        anim.stiffness = 280
        anim.damping = 29
        anim.duration = max(duration, anim.settlingDuration)
        clipView.layer.borderWidth = to
        clipView.layer.add(anim, forKey: "heroBorderWidth")
    }

    private func installPortalOrFallback(allowLivePortal: Bool) {
        activePortalView?.removeFromSuperview()
        activePortalView = nil
        layoutFallbackViews()

        if allowLivePortal, let wv = currentWebView, wv.window != nil,
           let portal = wv.snapshotView(afterScreenUpdates: false) {
            portal.frame = CGRect(origin: .zero, size: bounds.size)
            portal.isUserInteractionEnabled = false
            scaleView.addSubview(portal)
            activePortalView = portal
            fallbackTopFillView.isHidden = true
            fallbackImageView.isHidden = true
        } else {
            fallbackTopFillView.isHidden = false
            fallbackImageView.isHidden = (currentFallbackSnapshot == nil)
        }
    }

    private func execute(command: HeroMorphCommand, allowLivePortal: Bool) {
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }
        let animToken = UUID()
        currentAnimToken = animToken

        switch command.kind {
        case .idle:
            isInMorphPose = false
            isUserInteractionEnabled = true
            layoutBaseFullScreen()

        case .shrinkToCard(let rect, let corner, let borderColor, let safeTop):
            isInMorphPose = true
            isUserInteractionEnabled = false
            let target = convertGlobalRect(rect)
            let effectiveSafeTop = max(safeTop, currentWebView?.scrollView.adjustedContentInset.top ?? safeTop)
            let scale = max(0.05, target.width / w)

            UIView.performWithoutAnimation {
                clipView.layer.removeAllAnimations()
                scaleView.layer.removeAllAnimations()
                installPortalOrFallback(allowLivePortal: allowLivePortal)
                clipView.isHidden = false
                clipView.alpha = 1.0
                clipView.frame = bounds
                clipView.layer.cornerRadius = 46
                clipView.layer.borderColor = borderColor.cgColor
                clipView.layer.borderWidth = 0
                scaleView.transform = .identity
                scaleView.bounds = CGRect(origin: .zero, size: bounds.size)
                scaleView.center = CGPoint(x: w * 0.5, y: h * 0.5)
                webViewContainer.alpha = 0.0
            }

            UIView.animate(
                withDuration: 0.34,
                delay: 0,
                usingSpringWithDamping: 0.88,
                initialSpringVelocity: 0.15,
                options: [.beginFromCurrentState, .allowUserInteraction]
            ) {
                self.clipView.frame = target
                self.clipView.layer.cornerRadius = corner
                self.scaleView.transform = CGAffineTransform(scaleX: scale, y: scale)
                self.scaleView.center = CGPoint(
                    x: target.width * 0.5,
                    y: (h * 0.5 - effectiveSafeTop) * scale
                )
            }
            animateBorderWidth(from: 0, to: 2.6, duration: 0.34)

        case .expandFromCard(let rect, let corner, let borderColor, let safeTop):
            isInMorphPose = true
            isUserInteractionEnabled = false
            let start = convertGlobalRect(rect)
            let effectiveSafeTop = max(safeTop, currentWebView?.scrollView.adjustedContentInset.top ?? safeTop)
            let scale = max(0.05, start.width / w)

            UIView.performWithoutAnimation {
                clipView.layer.removeAllAnimations()
                scaleView.layer.removeAllAnimations()
                installPortalOrFallback(allowLivePortal: allowLivePortal)
                webViewContainer.alpha = 0.0
                clipView.isHidden = false
                clipView.alpha = 1.0
                clipView.frame = start
                clipView.layer.cornerRadius = corner
                clipView.layer.borderColor = borderColor.cgColor
                clipView.layer.borderWidth = 2.6
                scaleView.bounds = CGRect(origin: .zero, size: bounds.size)
                scaleView.transform = CGAffineTransform(scaleX: scale, y: scale)
                scaleView.center = CGPoint(
                    x: start.width * 0.5,
                    y: (h * 0.5 - effectiveSafeTop) * scale
                )
            }

            UIView.animate(
                withDuration: 0.34,
                delay: 0,
                usingSpringWithDamping: 0.88,
                initialSpringVelocity: 0.15,
                options: [.beginFromCurrentState, .allowUserInteraction],
                animations: {
                    self.clipView.frame = self.bounds
                    self.clipView.layer.cornerRadius = 46
                    self.scaleView.transform = .identity
                    self.scaleView.center = CGPoint(x: w * 0.5, y: h * 0.5)
                },
                completion: { _ in
                    guard self.currentAnimToken == animToken else { return }
                    self.webViewContainer.alpha = 1.0
                    self.clipView.isHidden = true
                    self.activePortalView?.removeFromSuperview()
                    self.activePortalView = nil
                    self.isInMorphPose = false
                    self.isUserInteractionEnabled = true
                }
            )
            animateBorderWidth(from: 2.6, to: 0, duration: 0.28)
        }
    }
}

private final class HeroBrowserHostViewController: UIViewController {
    let hostView = HeroBrowserHostView()

    override func loadView() {
        view = hostView
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        syncSafeArea()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        syncSafeArea()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        syncSafeArea()
    }

    func syncSafeArea() {
        guard let win = view.window else { return }
        let winSafe = win.safeAreaInsets
        let frameInWin = view.convert(view.bounds, to: win)
        let expectedTop = max(0, winSafe.top - frameInWin.minY)
        let expectedBottom = max(0, frameInWin.maxY - (win.bounds.height - winSafe.bottom))
        let rawTop = max(0, view.safeAreaInsets.top - additionalSafeAreaInsets.top)
        let rawBottom = max(0, view.safeAreaInsets.bottom - additionalSafeAreaInsets.bottom)
        let neededTop = max(0, expectedTop - rawTop)
        let neededBottom = max(0, expectedBottom - rawBottom)
        if abs(additionalSafeAreaInsets.top - neededTop) > 0.5 ||
           abs(additionalSafeAreaInsets.bottom - neededBottom) > 0.5 {
            additionalSafeAreaInsets = UIEdgeInsets(top: neededTop, left: 0, bottom: neededBottom, right: 0)
        }
    }
}

private struct HeroBrowserHostRepresentable: UIViewControllerRepresentable {
    let webView: WKWebView
    let fallbackSnapshot: UIImage?
    let topColor: UIColor
    let isWebViewCommitted: Bool
    let safeTop: CGFloat
    let command: HeroMorphCommand

    func makeUIViewController(context: Context) -> HeroBrowserHostViewController {
        HeroBrowserHostViewController()
    }

    func updateUIViewController(_ controller: HeroBrowserHostViewController, context: Context) {
        controller.syncSafeArea()
        controller.hostView.updateContent(
            webView: webView,
            fallbackSnapshot: fallbackSnapshot,
            topColor: topColor,
            isWebViewCommitted: isWebViewCommitted,
            safeTop: safeTop,
            command: command
        )
    }
}

struct NewTabBloomCommand: Equatable {
    let id: UUID
    let originRect: CGRect
    let borderColor: UIColor
    let fillColor: UIColor
}

/// Locked-120fps Core Animation Render-Server bloom overlay for New Tab ("+") buttons.
/// Runs 100% on iOS GPU Render Server with ZERO SwiftUI per-frame layout passes or main-thread stalls!
final class NewTabBloomHostView: UIView {
    private let bloomCard = UIView()
    private let glowLayer = CAGradientLayer()
    private var lastCommandID: UUID?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        clipsToBounds = false

        bloomCard.clipsToBounds = true
        bloomCard.layer.cornerCurve = .continuous
        bloomCard.isHidden = true
        bloomCard.isUserInteractionEnabled = false
        addSubview(bloomCard)

        glowLayer.type = .radial
        glowLayer.startPoint = CGPoint(x: 0.5, y: 0.08)
        glowLayer.endPoint = CGPoint(x: 1.2, y: 0.95)
        bloomCard.layer.addSublayer(glowLayer)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glowLayer.frame = CGRect(origin: .zero, size: bounds.size)
        CATransaction.commit()
    }

    func apply(command: NewTabBloomCommand?) {
        guard let command else {
            if !bloomCard.isHidden {
                bloomCard.layer.removeAllAnimations()
                bloomCard.isHidden = true
            }
            return
        }
        guard lastCommandID != command.id else { return }
        lastCommandID = command.id
        guard bounds.width > 1, bounds.height > 1 else { return }

        let localOrigin: CGRect
        if let win = self.window, command.originRect.width > 10, command.originRect.height > 10 {
            localOrigin = self.convert(command.originRect, from: win)
        } else if command.originRect.width > 10, command.originRect.height > 10 {
            localOrigin = command.originRect
        } else {
            localOrigin = CGRect(x: bounds.midX - 24, y: bounds.maxY - 80, width: 48, height: 48)
        }

        let startCorner = min(localOrigin.width, localOrigin.height) * 0.5
        let endCorner: CGFloat = (self.window?.safeAreaInsets.bottom ?? 0) > 0 ? 44 : 0
        let commandID = command.id

        UIView.performWithoutAnimation {
            bloomCard.layer.removeAllAnimations()
            bloomCard.isHidden = false
            bloomCard.alpha = 0.72
            bloomCard.backgroundColor = command.fillColor
            bloomCard.frame = localOrigin
            bloomCard.layer.cornerRadius = startCorner
            bloomCard.layer.borderColor = command.borderColor.withAlphaComponent(0.85).cgColor
            bloomCard.layer.borderWidth = 2.0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            glowLayer.colors = [
                command.borderColor.withAlphaComponent(0.24).cgColor,
                UIColor.clear.cgColor
            ]
            glowLayer.frame = CGRect(origin: .zero, size: bounds.size)
            CATransaction.commit()
        }

        let borderAnim = CASpringAnimation(keyPath: "borderWidth")
        borderAnim.fromValue = 2.0
        borderAnim.toValue = 0.0
        borderAnim.mass = 1.0
        borderAnim.stiffness = 280
        borderAnim.damping = 28
        borderAnim.duration = borderAnim.settlingDuration
        bloomCard.layer.borderWidth = 0.0
        bloomCard.layer.add(borderAnim, forKey: "bloomBorder")

        UIView.animate(
            withDuration: 0.30,
            delay: 0,
            usingSpringWithDamping: 0.88,
            initialSpringVelocity: 0.25,
            options: [.beginFromCurrentState, .allowUserInteraction]
        ) {
            self.bloomCard.frame = self.bounds
            self.bloomCard.layer.cornerRadius = endCorner
            self.bloomCard.alpha = 1.0
        } completion: { _ in
            guard self.lastCommandID == commandID else { return }
            UIView.animate(
                withDuration: 0.14,
                delay: 0,
                options: [.curveEaseOut, .allowUserInteraction]
            ) {
                self.bloomCard.alpha = 0.0
            } completion: { _ in
                guard self.lastCommandID == commandID else { return }
                self.bloomCard.isHidden = true
            }
        }
    }
}

private struct NewTabBloomRepresentable: UIViewRepresentable {
    let command: NewTabBloomCommand?
    func makeUIView(context: Context) -> NewTabBloomHostView { NewTabBloomHostView() }
    func updateUIView(_ uiView: NewTabBloomHostView, context: Context) {
        uiView.apply(command: command)
    }
}

private struct SafariStartPageHeroModifier: ViewModifier, Animatable {
    var progress: CGFloat
    let isMorphing: Bool
    let isNewTabBloom: Bool
    let screenSize: CGSize
    let safeTop: CGFloat
    let cardRect: CGRect
    let cardCornerRadius: CGFloat
    let borderColor: Color

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let t = max(0, min(1, progress))
        let w = max(1, screenSize.width)
        let h = max(1, screenSize.height)
        let target = (cardRect.width > 20 && cardRect.height > 20)
            ? cardRect
            : CGRect(x: w * 0.5 - 88, y: h * 0.5 - 115, width: 176, height: 230)
        let bloomFactor: CGFloat = 1.0
        let rawW = w + (target.width - w) * t
        let rawH = h + (target.height - h) * t
        let curW = rawW * bloomFactor
        let curH = rawH * bloomFactor
        let curX = target.minX * t + (rawW - curW) * 0.5
        let curY = target.minY * t + (rawH - curH) * 0.5
        let scale = max(0.05, max(curW / w, curH / h))
        let corner: CGFloat = isMorphing ? (46 * (1 - t) + cardCornerRadius * t) : 0
        let borderAlpha = isNewTabBloom
            ? Double(min(0.80, max(0.0, t * 0.92)))
            : Double(min(1.0, max(0.0, (t - 0.10) / 0.72)))
        let contentAlpha = (isNewTabBloom && isMorphing)
            ? Double(min(1.0, max(0.38, 1.0 - 0.62 * t)))
            : 1.0

        content
            .frame(width: w, height: h)
            .scaleEffect(isMorphing ? scale : 1.0, anchor: .topLeading)
            .offset(x: 0, y: isMorphing ? (-safeTop * scale * t) : 0)
            .frame(
                width: isMorphing ? curW : w,
                height: isMorphing ? curH : h,
                alignment: .topLeading
            )
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            .overlay {
                if isMorphing && borderAlpha > 0.01 {
                    RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .strokeBorder(borderColor.opacity(borderAlpha), lineWidth: 2.6)
                }
            }
            .opacity(contentAlpha)
            .position(
                x: isMorphing ? (curX + curW * 0.5) : (w * 0.5),
                y: isMorphing ? (curY + curH * 0.5) : (h * 0.5)
            )
    }
}

private struct AnimatableGridHeightModifier: ViewModifier, Animatable {
    let width: CGFloat
    var height: CGFloat

    var animatableData: CGFloat {
        get { height }
        set { height = newValue }
    }

    func body(content: Content) -> some View {
        content.frame(width: width, height: max(1, height), alignment: .topLeading)
    }
}

private struct ClosingTabGhost: Identifiable {
    let id: UUID
    let tab: BrowserTab
    let groupID: UUID
    let slotX: CGFloat
    let slotY: CGFloat
    let width: CGFloat
    let cardHeight: CGFloat
    let cellHeight: CGFloat
    let isHeroSingle: Bool
    let wasLastTab: Bool
    let collapsedRow: Bool
}

private struct ClosingTabGhostCardView<Content: View>: View {
    let targetScale: CGFloat
    let duration: Double
    let content: Content
    @State private var dismissed = false

    init(targetScale: CGFloat, duration: Double, @ViewBuilder content: () -> Content) {
        self.targetScale = targetScale
        self.duration = duration
        self.content = content()
    }

    var body: some View {
        content
            .scaleEffect(dismissed ? targetScale : 1.0, anchor: .center)
            .opacity(dismissed ? 0.0 : 1.0)
            .onAppear {
                withAnimation(.easeOut(duration: duration)) {
                    dismissed = true
                }
            }
    }
}

/// Non-intrusive UIScrollView bridge for TabOverview:
/// - Preserves scroll position via KVO (never touches SwiftUI's UIScrollView.delegate)
/// - Applies exact pre-flight scroll offset before Hero Zoom shrink so the active tab NEVER overlaps top/bottom buttons!
private struct TabGridScrollBridge: UIViewRepresentable {
    let targetInitialScrollY: CGFloat
    let maxScrollY: CGFloat
    let shouldApplyInitialScroll: Bool
    let isLayoutReady: Bool
    let onInitialScrollApplied: (CGFloat) -> Void
    let onScrollOffsetChanged: (CGFloat) -> Void

    final class ProbeView: UIView {
        var onWindowAttached: (() -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                onWindowAttached?()
            }
        }
    }

    final class Coordinator {
        weak var probeView: ProbeView?
        weak var scrollView: UIScrollView?
        var observation: NSKeyValueObservation?
        var hasAppliedInitialScroll = false
        var lastReportedY: CGFloat = -999
        var targetY: CGFloat = 0
        var maxY: CGFloat = 0
        var shouldApply: Bool = false
        var isLayoutReady: Bool = false
        var onInitialScrollApplied: (CGFloat) -> Void
        var onScrollOffsetChanged: (CGFloat) -> Void

        init(
            onInitialScrollApplied: @escaping (CGFloat) -> Void,
            onScrollOffsetChanged: @escaping (CGFloat) -> Void
        ) {
            self.onInitialScrollApplied = onInitialScrollApplied
            self.onScrollOffsetChanged = onScrollOffsetChanged
        }

        deinit {
            observation?.invalidate()
        }

        private func findScrollViewIfNeeded() {
            guard scrollView == nil, let start = probeView else { return }
            var cur = start.superview
            while let v = cur {
                if let sv = v as? UIScrollView, !sv.isPagingEnabled {
                    scrollView = sv
                    observation = sv.observe(\.contentOffset, options: [.new]) { [weak self] sv, _ in
                        guard let self, self.hasAppliedInitialScroll else { return }
                        let minY = -sv.adjustedContentInset.top
                        let y = max(0, sv.contentOffset.y - minY)
                        if abs(y - self.lastReportedY) > 1.0 {
                            self.lastReportedY = y
                            self.onScrollOffsetChanged(y)
                        }
                    }
                    break
                }
                cur = v.superview
            }
        }

        func applyIfReady(retryCount: Int = 0) {
            findScrollViewIfNeeded()
            guard !hasAppliedInitialScroll, isLayoutReady else { return }
            guard shouldApply else {
                hasAppliedInitialScroll = true
                let minY = -(scrollView?.adjustedContentInset.top ?? 0)
                let curY = max(0, (scrollView?.contentOffset.y ?? minY) - minY)
                lastReportedY = curY
                onScrollOffsetChanged(curY)
                DispatchQueue.main.async { [weak self] in
                    self?.onInitialScrollApplied(curY)
                }
                return
            }
            guard let sv = scrollView else {
                if retryCount < 6 {
                    DispatchQueue.main.async { [weak self] in
                        self?.applyIfReady(retryCount: retryCount + 1)
                    }
                }
                return
            }
            sv.layoutIfNeeded()
            let minY = -sv.adjustedContentInset.top
            let availableScroll = max(0, sv.contentSize.height + sv.adjustedContentInset.bottom + sv.adjustedContentInset.top - sv.bounds.height)
            if sv.bounds.height < 10 || (targetY > 1 && availableScroll < 1 && retryCount < 6) {
                DispatchQueue.main.async { [weak self] in
                    self?.applyIfReady(retryCount: retryCount + 1)
                }
                return
            }
            hasAppliedInitialScroll = true
            let effectiveMax = availableScroll > 1 ? availableScroll : maxY
            let clampedY = min(max(0, effectiveMax), max(0, targetY))
            let actualOffsetY = minY + clampedY
            if abs(sv.contentOffset.y - actualOffsetY) > 0.5 {
                sv.setContentOffset(CGPoint(x: sv.contentOffset.x, y: actualOffsetY), animated: false)
                sv.layoutIfNeeded()
            }
            lastReportedY = clampedY
            onScrollOffsetChanged(clampedY)
            DispatchQueue.main.async { [weak self] in
                self?.onInitialScrollApplied(clampedY)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onInitialScrollApplied: onInitialScrollApplied,
            onScrollOffsetChanged: onScrollOffsetChanged
        )
    }

    func makeUIView(context: Context) -> ProbeView {
        let v = ProbeView(frame: .zero)
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        let coord = context.coordinator
        coord.probeView = v
        v.onWindowAttached = { [weak coord] in
            coord?.applyIfReady(retryCount: 0)
        }
        return v
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        let coord = context.coordinator
        coord.probeView = uiView
        coord.onInitialScrollApplied = onInitialScrollApplied
        coord.onScrollOffsetChanged = onScrollOffsetChanged
        if !coord.hasAppliedInitialScroll {
            coord.targetY = targetInitialScrollY
            coord.maxY = maxScrollY
            coord.shouldApply = shouldApplyInitialScroll
            coord.isLayoutReady = isLayoutReady
            coord.applyIfReady(retryCount: 0)
        }
    }
}

/// Official UIKit multi-band progressive Gaussian blur for the top status-bar edge (zero milky tint bar, zero private APIs).
private final class GaussianBlurBandView: UIView {
    private let effectView = UIVisualEffectView(effect: nil)
    private let maskLayer = CAGradientLayer()
    private var animator: UIViewPropertyAnimator?
    private let intensity: CGFloat
    private var isLightStyle: Bool
    private var foregroundObserver: NSObjectProtocol?

    init(intensity: CGFloat, isLight: Bool, midStop: NSNumber, midAlpha: CGFloat) {
        self.intensity = intensity
        self.isLightStyle = isLight
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        clipsToBounds = true

        effectView.isUserInteractionEnabled = false
        effectView.overrideUserInterfaceStyle = isLight ? .light : .dark
        addSubview(effectView)

        maskLayer.colors = [
            UIColor.black.cgColor,
            UIColor.black.withAlphaComponent(midAlpha).cgColor,
            UIColor.clear.cgColor
        ]
        maskLayer.locations = [0.0, midStop, 1.0]
        maskLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        maskLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        layer.mask = maskLayer

        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.rebuildAnimator()
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let obs = foregroundObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        animator?.stopAnimation(true)
        animator = nil
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            rebuildAnimator()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        effectView.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        maskLayer.frame = bounds
        CATransaction.commit()
    }

    func updateStyle(isLight: Bool) {
        guard isLightStyle != isLight else { return }
        isLightStyle = isLight
        effectView.overrideUserInterfaceStyle = isLight ? .light : .dark
        rebuildAnimator()
    }

    private func rebuildAnimator() {
        animator?.stopAnimation(true)
        animator = nil
        effectView.effect = nil
        let targetStyle: UIBlurEffect.Style = isLightStyle ? .systemUltraThinMaterialLight : .systemUltraThinMaterialDark
        let anim = UIViewPropertyAnimator(duration: 1.0, curve: .linear) { [weak self] in
            self?.effectView.effect = UIBlurEffect(style: targetStyle)
        }
        anim.pausesOnCompletion = true
        anim.fractionComplete = intensity
        animator = anim
    }
}

private final class ProgressiveGaussianBlurContainerView: UIView {
    private let bands: [(view: GaussianBlurBandView, heightRatio: CGFloat)]

    init(isLight: Bool) {
        self.bands = [
            (GaussianBlurBandView(intensity: 0.14, isLight: isLight, midStop: 0.50, midAlpha: 0.52), 1.00),
            (GaussianBlurBandView(intensity: 0.25, isLight: isLight, midStop: 0.55, midAlpha: 0.45), 0.82),
            (GaussianBlurBandView(intensity: 0.38, isLight: isLight, midStop: 0.60, midAlpha: 0.40), 0.64),
            (GaussianBlurBandView(intensity: 0.52, isLight: isLight, midStop: 0.65, midAlpha: 0.35), 0.46)
        ]
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        for band in bands {
            addSubview(band.view)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        let h = bounds.height
        for band in bands {
            band.view.frame = CGRect(x: 0, y: 0, width: w, height: h * band.heightRatio)
        }
    }

    func updateStyle(isLight: Bool) {
        for band in bands {
            band.view.updateStyle(isLight: isLight)
        }
    }
}

private struct ProgressiveGaussianBlurView: UIViewRepresentable {
    let isLight: Bool

    func makeUIView(context: Context) -> ProgressiveGaussianBlurContainerView {
        ProgressiveGaussianBlurContainerView(isLight: isLight)
    }

    func updateUIView(_ uiView: ProgressiveGaussianBlurContainerView, context: Context) {
        uiView.updateStyle(isLight: isLight)
    }
}

// MARK: - Main Browser Screen

struct BrowserScreen: View {
    @EnvironmentObject private var model: BrowserModel
    @State private var address: String = ""
    @State private var showTabs = false
    @State private var showBookmarks = false
    @State private var showBookmarkEdit = false
    @State private var showHistory = false
    @State private var showDownloads = false
    @State private var showBookshelf = false
    @State private var showCaptureMenu = false
    @State private var showLiveCapture = false
    @State private var showWatermarkRemover = false
    @State private var pendingWatermarkImage: UIImage? = nil
    @State private var pendingWatermarkFolder: String = ""
    @State private var pendingWatermarkAction: WatermarkResultAction = .bookshelf
    @State private var showDriveSync = false
    @State private var showExtensions = false
    @State private var showNetworkPrivacy = false
    @State private var showSettings = false
    @State private var showProfiles = false
    @State private var showPageTools = false
    @State private var showBrowserMenu = false
    @State private var showCloseAllConfirm = false
    @State private var sharePayload: [Any]? = nil
    @State private var showFindBar = false
    @State private var findInput = ""
    @State private var showAddFavorite = false
    @State private var newFavTitle = ""
    @State private var newFavURL = ""
    @State private var updateMessage: String? = nil
    @State private var isHeroMorphing = false
    @State private var isExpandingToWeb = false
    @State private var isNewTabHeroBloom = false
    @State private var heroMorphCommand = HeroMorphCommand(kind: .idle)
    @State private var heroMorphProgress: CGFloat = 0.0
    @State private var heroTargetRect: CGRect = .zero
    @State private var heroTargetCornerRadius: CGFloat = 18
    @State private var heroTargetBorderColor: UIColor = .systemBlue
    @State private var heroMorphHiddenTabID: UUID? = nil
    @State private var heroMorphToken = UUID()
    @State private var pendingOpenHeroTabID: UUID? = nil
    @State private var openHeroSnapshotReady = true
    @State private var openHeroFlightEnded = false
    @State private var overviewMorphProgress: CGFloat = 1.0
    @State private var toolbarVisible = true
    @State private var addressFocused = false
    @State private var toolbarNewTabButtonRect: CGRect = .zero
    @State private var newTabBloomCommand: NewTabBloomCommand? = nil

    private var anyDarkOverlayPresented: Bool {
        (showTabs && !isExpandingToWeb) || showBookmarks || showBookmarkEdit || showHistory || showDownloads
            || showBookshelf || showCaptureMenu || showLiveCapture || showWatermarkRemover
            || showDriveSync || showExtensions || showNetworkPrivacy || showSettings
            || showProfiles || showCloseAllConfirm || sharePayload != nil
    }

    var body: some View {
        let isBottomBar = model.preferences.addressBarPosition == .bottom
        let safeTop = screenSafeAreaInsets.top
        let pageBackdropColor: Color = {
            if showTabs || isHeroMorphing {
                return Color(red: 0.09, green: 0.10, blue: 0.12)
            }
            if model.isStartPage {
                return Color(red: 0.08, green: 0.08, blue: 0.09)
            }
            let pageUI = model.isAtTopOfPage
                ? (model.activePageTopUIColor ?? model.activePageBottomUIColor)
                : (model.activePageBottomUIColor ?? model.activePageTopUIColor)
            if let pageUI {
                return Color(uiColor: pageUI)
            }
            return Color(red: 0.08, green: 0.08, blue: 0.09)
        }()
        ZStack {
            pageBackdropColor.ignoresSafeArea().zIndex(0)

            NewTabBloomRepresentable(command: newTabBloomCommand)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .zIndex(26)

            // Live Browser Surface ALWAYS FIRST with CONSTANT zIndex(10) — NEVER re-parents or resets WKWebView safeAreaInsets!
            ZStack {
                if let tab = model.activeTab {
                    if model.isStartPage {
                        GeometryReader { rootGeo in
                            let w = max(1, rootGeo.size.width)
                            let h = max(1, rootGeo.size.height)
                            let rootOrigin = rootGeo.frame(in: .global).origin
                            let localCard = (heroTargetRect.width > 20 && heroTargetRect.height > 20)
                                ? heroTargetRect.offsetBy(dx: -rootOrigin.x, dy: -rootOrigin.y)
                                : CGRect(x: w * 0.5 - 88, y: h * 0.5 - 115, width: 176, height: 230)
                            ZStack {
                                Color(red: 0.08, green: 0.08, blue: 0.09)
                                startPageView
                                    .padding(.top, safeTop)
                                    .padding(.bottom, screenSafeAreaInsets.bottom)
                            }
                            .simultaneousGesture(
                                TapGesture().onEnded {
                                    if addressFocused {
                                        addressFocused = false
                                    }
                                }
                            )
                            .frame(width: w, height: h)
                            .modifier(
                                SafariStartPageHeroModifier(
                                    progress: heroMorphProgress,
                                    isMorphing: isHeroMorphing,
                                    isNewTabBloom: isNewTabHeroBloom,
                                    screenSize: CGSize(width: w, height: h),
                                    safeTop: safeTop,
                                    cardRect: localCard,
                                    cardCornerRadius: heroTargetCornerRadius,
                                    borderColor: Color(uiColor: heroTargetBorderColor)
                                )
                            )
                        }
                        .ignoresSafeArea()
                    } else {
                        ZStack {
                            // Permanent safe-area anchor keeps this ZStack's safeAreaInsets 100% constant
                            // even while showTabs/isHeroMorphing are true (prevents 59pt WKWebView jump & 11-12s blink!)
                            Color.clear
                                .allowsHitTesting(false)

                            HeroBrowserHostRepresentable(
                                webView: model.webView(for: tab.id, loadIfNeeded: true),
                                fallbackSnapshot: model.tabSnapshots[tab.id],
                                topColor: model.tabTopColors[tab.id] ?? UIColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1.0),
                                isWebViewCommitted: model.committedTabIDs.contains(tab.id),
                                safeTop: safeTop,
                                command: heroMorphCommand
                            )
                            .ignoresSafeArea()

                            FastScrollBarOverlay(model: model)
                                .padding(.top, isBottomBar ? 8 : (model.isChromeCollapsed ? 58 : 124))
                                .padding(.bottom, isBottomBar ? (model.isChromeCollapsed ? 48 : 126) : 8)
                                .opacity((showTabs || isHeroMorphing) ? 0.0 : 1.0)
                                .allowsHitTesting(!showTabs && !isHeroMorphing)

                            if model.canGoBackToOpener && !showTabs && !isHeroMorphing && !addressFocused {
                                OpenerEdgeSwipeBackOverlay {
                                    model.back()
                                }
                            }

                            if let failedURL = model.failedLoadURL {
                                pageErrorOverlay(failedURL: failedURL)
                                    .opacity((showTabs || isHeroMorphing) ? 0.0 : 1.0)
                                    .allowsHitTesting(!showTabs && !isHeroMorphing)
                            }
                        }
                    }
                }
            }
            .allowsHitTesting(!showTabs && !isHeroMorphing && !showPageTools && !showBrowserMenu)
            .zIndex(10)

            // TabOverview placed AFTER Live Browser in ZStack: behind (zIndex 5) during morph, in front (zIndex 15) while browsing tabs!
            if showTabs {
                TabOverview(
                    initialGroupID: model.activeGroupID,
                    initialSavedScrollOffsets: model.savedTabOverviewScrollY,
                    morphProgress: overviewMorphProgress,
                    isExpandingToWeb: isExpandingToWeb,
                    hiddenHeroTabID: heroMorphHiddenTabID,
                    onCardRectsUpdated: {
                        tryLaunchPendingOpenHeroFlight()
                    },
                    onSelectTabWithHero: { tabID, sourceRect, isHero in
                        closeTabOverviewWithHero(selectedTabID: tabID, sourceRect: sourceRect, isHero: isHero)
                    },
                    onNewTabWithHero: { slotRect, isHero in
                        openNewTabWithHero(fromSlotRect: slotRect, isHero: isHero)
                    },
                    onDismiss: {
                        let activeID = model.activeID
                        closeTabOverviewWithHero(
                            selectedTabID: activeID,
                            sourceRect: model.tabCardThumbRects[activeID],
                            isHero: model.tabCardIsHeroMap[activeID] ?? false
                        )
                    }
                )
                .environmentObject(model)
                .environment(\.colorScheme, .dark)
                .allowsHitTesting(!isHeroMorphing)
                .zIndex(isHeroMorphing ? 5 : 15)
            }

            // Safari-style seamless top color fill (y == 0) + progressive top Gaussian blur + Morphing Liquid Glass URL Island
            ZStack {
                VStack(spacing: 0) {
                    topEdgeBlurOverlay
                    Spacer(minLength: 0)
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .opacity((showTabs || isHeroMorphing) ? 0.0 : 1.0)
                .animation(.easeOut(duration: 0.14), value: showTabs || isHeroMorphing)

                if showFindBar && !model.isStartPage && !showTabs && !isHeroMorphing {
                    VStack {
                        if !isBottomBar {
                            Spacer().frame(height: model.isChromeCollapsed ? 56 : 122)
                        }
                        findInPageBar
                        Spacer()
                    }
                }

                // Note: keyboard dismissal on webpage tap is handled by a non-blocking simultaneous
                // UITapGestureRecognizer attached to WKWebView (so dragging/scrolling stays unlocked while editing URL).

                // Floating Status Toast + Single Continuous Morphing Liquid Glass URL Island
                VStack(spacing: 6) {
                    if isBottomBar {
                        Spacer(minLength: 0)
                    }

                    if isBottomBar && !model.status.isEmpty {
                        statusToastPill
                    }

                    floatingAndroidToolbarRegion

                    if !isBottomBar && !model.status.isEmpty {
                        statusToastPill
                    }

                    if !isBottomBar {
                        Spacer(minLength: 0)
                    }
                }
                .environment(\.colorScheme, .dark)
                .ignoresSafeArea(.container, edges: isBottomBar ? .bottom : [])
                .opacity(toolbarVisible ? 1.0 : 0.0)
                .offset(y: toolbarVisible ? 0 : (isBottomBar ? 20 : -20))
                .allowsHitTesting(toolbarVisible && !showTabs && !isHeroMorphing && !showPageTools && !showBrowserMenu)
                .animation(.spring(response: 0.36, dampingFraction: 0.84), value: addressFocused)
                .animation(.easeInOut(duration: 0.2), value: model.status)
            }
            .zIndex(22)

            // Exact Video 00:06->00:08 Morphing Liquid Glass Page Tools Popover
            LiquidGlassMorphContainer(
                isPresented: showPageTools,
                alignment: isBottomBar ? .bottomLeading : .topLeading,
                anchor: isBottomBar ? .bottomLeading : .topLeading,
                edgeInsets: isBottomBar
                    ? EdgeInsets(top: 0, leading: 14, bottom: model.isChromeCollapsed ? 48 : 130, trailing: 14)
                    : EdgeInsets(top: model.isChromeCollapsed ? 62 : 126, leading: 14, bottom: 0, trailing: 14),
                onDismiss: { showPageTools = false }
            ) {
                LiquidGlassPageToolsPopover(
                    model: model,
                    onDismiss: {
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) { showPageTools = false }
                    },
                    onBookmarkEdit: { showBookmarkEdit = true },
                    onFindInPage: { showFindBar = true },
                    onOpenCapture: { showLiveCapture = true },
                    onOpenWatermark: { showWatermarkRemover = true },
                    onOpenExtensions: { showExtensions = true },
                    onToolbarAction: { action in triggerToolbarShortcut(action) },
                    onOpenDownloads: { showDownloads = true },
                    onOpenDriveSync: { showDriveSync = true }
                )
            }
            .environment(\.colorScheme, .dark)
            .zIndex(30)

            // Morphing Liquid Glass Browser Menu Popover (Bottom-Right / Top-Right)
            LiquidGlassMorphContainer(
                isPresented: showBrowserMenu,
                alignment: isBottomBar ? .bottomTrailing : .topTrailing,
                anchor: isBottomBar ? .bottomTrailing : .topTrailing,
                edgeInsets: isBottomBar
                    ? EdgeInsets(top: 0, leading: 14, bottom: model.isChromeCollapsed ? 48 : 130, trailing: 14)
                    : EdgeInsets(top: model.isChromeCollapsed ? 62 : 126, leading: 14, bottom: 0, trailing: 14),
                onDismiss: { showBrowserMenu = false }
            ) {
                LiquidGlassBrowserMenuPopover(
                    model: model,
                    onDismiss: {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) { showBrowserMenu = false }
                    },
                    onAction: { action in triggerToolbarShortcut(action) },
                    onOpenCaptureMenu: { showLiveCapture = true },
                    onOpenDownloads: { showDownloads = true },
                    onOpenDriveSync: { showDriveSync = true },
                    onCheckUpdates: { Task { await checkUpdates() } }
                )
            }
            .environment(\.colorScheme, .dark)
            .zIndex(30)
        }
        .environment(\.isLiquidGlassEnabled, model.preferences.liquidGlassUi)
        .sheet(isPresented: $showBookmarks) {
            BookmarksSheet()
                .environmentObject(model)
                .preferredColorScheme(model.preferences.pageColorScheme.resolvedSheetColorScheme)
        }
        .sheet(isPresented: $showBookmarkEdit) {
            BookmarkEditSheet(
                model: model,
                existing: model.findBookmark(for: model.currentURL),
                defaultTitle: model.activeTab?.title ?? model.currentHost,
                defaultURL: model.currentURL
            )
            .preferredColorScheme(model.preferences.pageColorScheme.resolvedSheetColorScheme)
        }
        .sheet(isPresented: $showHistory) {
            HistorySheet()
                .environmentObject(model)
                .preferredColorScheme(model.preferences.pageColorScheme.resolvedSheetColorScheme)
        }
        .sheet(isPresented: $showDownloads) {
            DownloadsSheet()
                .environmentObject(model)
                .preferredColorScheme(model.preferences.pageColorScheme.resolvedSheetColorScheme)
        }
        .sheet(isPresented: $showBookshelf) {
            BookshelfView()
                .preferredColorScheme(model.preferences.pageColorScheme.resolvedSheetColorScheme)
        }
        .sheet(isPresented: $showCaptureMenu) {
            CaptureActionMenuSheet(
                onOpenLiveCapture: { showLiveCapture = true },
                onOpenWatermark: { showWatermarkRemover = true },
                onOpenBookshelf: { showBookshelf = true }
            )
            .preferredColorScheme(model.preferences.pageColorScheme.resolvedSheetColorScheme)
        }
        .sheet(isPresented: $showLiveCapture) {
            LiveCaptureView(
                webView: model.activeWebView(),
                sourceURL: model.currentURL,
                sideMargins: model.preferences.captureSideMargins,
                onSendToWatermark: { cropped, folder, preferredAction in
                    pendingWatermarkImage = cropped
                    pendingWatermarkFolder = folder
                    pendingWatermarkAction = preferredAction
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        showWatermarkRemover = true
                    }
                }
            )
            .preferredColorScheme(model.preferences.pageColorScheme.resolvedSheetColorScheme)
        }
        .sheet(isPresented: $showWatermarkRemover, onDismiss: {
            pendingWatermarkImage = nil
            pendingWatermarkFolder = ""
            pendingWatermarkAction = .bookshelf
        }) {
            WatermarkRemoverView(
                webView: model.activeWebView(),
                sourceURL: model.currentURL,
                initialCapturedImage: pendingWatermarkImage,
                initialTargetFolder: pendingWatermarkFolder,
                preferredResultAction: pendingWatermarkAction,
                configuredWebToolURL: model.preferences.watermarkRemoverUrl
            )
            .preferredColorScheme(model.preferences.pageColorScheme.resolvedSheetColorScheme)
        }
        .sheet(item: $model.pendingDownload) { prompt in
            DownloadConfirmationSheet(prompt: prompt, model: model)
                .preferredColorScheme(model.preferences.pageColorScheme.resolvedSheetColorScheme)
        }
        .sheet(item: $model.activeContextElement) { element in
            WebContextElementSheet(model: model, element: element) { urlStr in
                if let url = URL(string: urlStr) {
                    sharePayload = [url]
                } else {
                    sharePayload = [urlStr]
                }
            }
            .preferredColorScheme(model.preferences.pageColorScheme.resolvedSheetColorScheme)
        }
        .sheet(isPresented: Binding(get: { sharePayload != nil }, set: { if !$0 { sharePayload = nil } })) {
            if let items = sharePayload {
                ActivityShareSheet(items: items)
            }
        }
        .sheet(isPresented: $showCloseAllConfirm) {
            CloseAllTabsCountdownSheet(tabCount: model.visibleTabs.count) {
                model.closeAllVisibleTabs()
            }
            .preferredColorScheme(model.preferences.pageColorScheme.resolvedSheetColorScheme)
        }
        .sheet(isPresented: $showDriveSync) {
            DriveSyncSheet(browser: model, shelf: .shared)
                .preferredColorScheme(model.preferences.pageColorScheme.resolvedSheetColorScheme)
        }
        .sheet(isPresented: $showExtensions) {
            ExtensionSettingsSheet(model: model)
                .preferredColorScheme(model.preferences.pageColorScheme.resolvedSheetColorScheme)
        }
        .sheet(isPresented: $showNetworkPrivacy) {
            NetworkPrivacySheet(model: model)
                .preferredColorScheme(model.preferences.pageColorScheme.resolvedSheetColorScheme)
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheet(
                model: model,
                onCheckUpdates: { await fetchUpdateStatusMessage() }
            )
            .preferredColorScheme(model.preferences.pageColorScheme.resolvedSheetColorScheme)
        }
        .sheet(isPresented: $showProfiles) {
            ProfileManagerSheet()
                .environmentObject(model)
                .preferredColorScheme(model.preferences.pageColorScheme.resolvedSheetColorScheme)
        }
        .alert("즐겨찾기 추가", isPresented: $showAddFavorite) {
            TextField("이름 (예: 네이버)", text: $newFavTitle)
            TextField("주소 (예: https://naver.com)", text: $newFavURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            Button("추가") {
                let t = newFavTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                var u = newFavURL.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !u.isEmpty else { return }
                if !u.contains("://") { u = "https://" + u }
                model.bookmarks.append(BrowserBookmark(title: t.isEmpty ? u : t, url: u))
                model.persist()
                newFavTitle = ""
                newFavURL = ""
            }
            Button("취소", role: .cancel) {
                newFavTitle = ""
                newFavURL = ""
            }
        }
        .alert("업데이트 확인", isPresented: Binding(get: { updateMessage != nil }, set: { if !$0 { updateMessage = nil } })) {
            Button("확인", role: .cancel) { updateMessage = nil }
        } message: {
            Text(updateMessage ?? "")
        }
        .onChange(of: model.activeID) { _ in
            syncAddressField()
            if !model.preferences.keepKeyboardAcrossTabSwitch {
                if model.isStartPage && model.preferences.showKeyboardOnNewTab {
                    addressFocused = true
                } else {
                    addressFocused = false
                }
            }
        }
        .onChange(of: model.currentURL) { _ in
            if !addressFocused { syncAddressField() }
        }
        .onChange(of: model.preferences.showFullURL) { _ in
            if !addressFocused { syncAddressField() }
        }
        .onChange(of: addressFocused) { focused in
            model.isAddressFocused = focused
            if focused {
                if model.isChromeCollapsed || model.chromeCollapseProgress > 0.001 {
                    model.setChromeCollapsed(false, animated: true)
                }
                address = model.currentURL == "about:blank" ? "" : model.currentURL
            } else {
                syncAddressField()
            }
        }
        .onChange(of: anyDarkOverlayPresented) { active in
            model.isDarkChromeOverlayActive = active
        }
        .onAppear {
            syncAddressField()
            model.isDarkChromeOverlayActive = anyDarkOverlayPresented
        }
    }

    private var screenSafeAreaInsets: UIEdgeInsets {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first(where: { $0.activationState == .foregroundActive })?.keyWindow?.safeAreaInsets
            ?? scenes.first?.keyWindow?.safeAreaInsets
            ?? UIEdgeInsets(top: 54, left: 0, bottom: 34, right: 0)
    }

    private var topEdgeBlurOverlay: some View {
        let safeTop = max(44, screenSafeAreaInsets.top)
        let h = safeTop + 24
        let topFillColor = (model.activePageFixedHeaderUIColor ?? model.activePageTopUIColor).map { Color(uiColor: $0) }
        let showSolidTopFill = !model.isStartPage && (model.isAtTopOfPage || model.activePageHasFixedTopHeader)
        return ZStack(alignment: .top) {
            // Solid top fill at y == 0 OR whenever the site has an opaque fixed/sticky top header (matches Safari — zero content bleeding behind status bar!)
            if let topFillColor {
                topFillColor
                    .frame(height: safeTop + 1)
                    .opacity(showSolidTopFill ? 1.0 : 0.0)
                    .animation(.easeOut(duration: 0.16), value: showSolidTopFill)
            }

            // Silky multi-band progressive Gaussian blur when scrolling pages without a fixed top header
            ProgressiveGaussianBlurView(isLight: model.activePageTopIsLight)
                .frame(height: h)
                .opacity(showSolidTopFill ? 0.0 : 1.0)
                .animation(.easeOut(duration: 0.18), value: showSolidTopFill)
        }
    }

    private func syncAddressField() {
        let raw = model.currentURL
        if raw == "about:blank" || raw.isEmpty {
            address = ""
        } else if model.preferences.showFullURL || addressFocused {
            address = raw
        } else {
            address = BrowserModel.shortDisplayDomain(for: raw)
        }
    }

    private var statusToastPill: some View {
        Text(model.status)
            .font(.caption.weight(.medium))
            .foregroundStyle(.white)
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.black.opacity(0.78), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8))
            .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
            .padding(.horizontal, 20)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    private func pageErrorOverlay(failedURL: String) -> some View {
        let host = URL(string: failedURL)?.host ?? failedURL
        return VStack(spacing: 14) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 44))
                .foregroundStyle(Color(red: 0.545, green: 0.671, blue: 1.0))
            Text("페이지를 불러올 수 없습니다")
                .font(.title3.weight(.bold))
                .foregroundStyle(.primary)
            Text(host)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(model.failedLoadMessage ?? "네트워크 연결 또는 사이트 주소를 확인한 뒤 다시 시도해 주세요.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18)
            Button {
                model.retryFailedLoad()
            } label: {
                Label("다시 시도", systemImage: "arrow.clockwise")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 22)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 6)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.09, green: 0.075, blue: 0.067))
    }

    // MARK: - Safari-Style Start Page

    private var startPageView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack {
                    Button {
                        showProfiles = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: model.activeProfile.icon)
                                .foregroundStyle(Color(hex: model.activeProfile.colorHex))
                            Text(model.activeGroupID == BrowserModel.privateGroupID ? "비공개 브라우징" : model.activeProfile.name)
                                .font(.subheadline.weight(.semibold))
                            Image(systemName: "chevron.down")
                                .font(.caption2)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(chromeSurfaceColor, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button { showNetworkPrivacy = true } label: {
                        Image(systemName: "network.badge.shield.half.filled")
                            .padding(8)
                            .background(chromeSurfaceColor, in: Circle())
                    }
                    .buttonStyle(.plain)

                    Button { showDriveSync = true } label: {
                        Image(systemName: "arrow.triangle.2.circlepath.icloud")
                            .padding(8)
                            .background(chromeSurfaceColor, in: Circle())
                    }
                    .buttonStyle(.plain)

                    Button { showSettings = true } label: {
                        Image(systemName: "gearshape")
                            .padding(8)
                            .background(chromeSurfaceColor, in: Circle())
                    }
                    .buttonStyle(.plain)
                }

                // 1. Favorites Section
                VStack(alignment: .leading, spacing: 12) {
                    Text("즐겨찾기").font(.headline.weight(.bold))
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4), spacing: 14) {
                        ForEach(model.bookmarks.prefix(11)) { bm in
                            Button {
                                model.open(bm.url)
                            } label: {
                                VStack(spacing: 6) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                                            .fill(chromeCardColor)
                                            .frame(width: 58, height: 58)
                                        Circle()
                                            .fill(tileColor(for: bm.title))
                                            .frame(width: 32, height: 32)
                                            .overlay {
                                                Text(String(bm.title.prefix(1)).uppercased())
                                                    .font(.subheadline.weight(.bold))
                                                    .foregroundStyle(.white)
                                            }
                                    }
                                    Text(bm.title)
                                        .font(.caption)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                }
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(role: .destructive) {
                                    model.bookmarks.removeAll { $0.id == bm.id }
                                    model.persist()
                                } label: {
                                    Label("즐겨찾기 삭제", systemImage: "trash")
                                }
                            }
                        }

                        Button {
                            newFavTitle = ""
                            newFavURL = ""
                            showAddFavorite = true
                        } label: {
                            VStack(spacing: 6) {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .fill(chromeCardColor)
                                    .frame(width: 58, height: 58)
                                    .overlay {
                                        Image(systemName: "plus")
                                            .font(.title3.weight(.semibold))
                                            .foregroundStyle(.blue)
                                    }
                                Text("추가").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }

                // 2. Privacy Report Card
                VStack(alignment: .leading, spacing: 10) {
                    Text("개인정보 보호 리포트").font(.headline.weight(.bold))
                    HStack(spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 12)
                                .fill(Color.blue.opacity(0.16))
                                .frame(width: 42, height: 42)
                            Image(systemName: "shield.lefthalf.filled")
                                .font(.title3)
                                .foregroundStyle(.blue)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text("추적 방지(\(model.preferences.trackingProtection.rawValue)) · GPC 활성화됨")
                                .font(.system(size: 12.5, weight: .semibold))
                            Text("차단 \(model.blockedTrackerCount)건 · \(model.tabs.count)개 탭 · \(model.profiles.count)개 프로필 로컬 보호 중")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    HStack(spacing: 8) {
                        Button {
                            model.restoreClosedTab()
                        } label: {
                            Label("닫은 탭 복원", systemImage: "arrow.uturn.backward")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(chromeSurfaceColor, in: Capsule())
                        }
                        .buttonStyle(.plain)

                        Button {
                            showBookshelf = true
                        } label: {
                            Label("책장 열기", systemImage: "books.vertical.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Color.blue, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(16)
                .background(chromeCardColor, in: RoundedRectangle(cornerRadius: 18))

                // 3. Quick Tools & Library
                VStack(alignment: .leading, spacing: 10) {
                    Text("빠른 도구 및 라이브러리").font(.headline.weight(.bold))
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        quickToolCard(icon: "books.vertical.fill", title: "책장 라이브러리", subtitle: "폴더 트리·뷰어·PDF 내보내기") { showBookshelf = true }
                        quickToolCard(icon: "viewfinder", title: "실시간 영역 캡처", subtitle: "아래로 확장 스티칭·책장 저장") { showLiveCapture = true }
                        quickToolCard(icon: "wand.and.stars", title: "워터마크 제거", subtitle: "내장 복원 · 웹 도구 ⚡ 사진 주입") { showWatermarkRemover = true }
                        quickToolCard(icon: "arrow.triangle.2.circlepath.icloud.fill", title: "Google Drive 동기화", subtitle: "Android · PC · iOS 암호화 연동") { showDriveSync = true }
                        quickToolCard(icon: "puzzlepiece.extension.fill", title: "확장 기능 · 유저스크립트", subtitle: "이미지 선로딩 · .user.js 관리") { showExtensions = true }
                        quickToolCard(icon: "network.badge.shield.half.filled", title: "VPN · 보안 DNS", subtitle: "WireGuard .conf · 1.1.1.1 DoH") { showNetworkPrivacy = true }
                    }
                }
            }
            .padding(18)
            .padding(.top, model.preferences.addressBarPosition == .top ? 124 : 0)
            .padding(.bottom, model.preferences.addressBarPosition == .bottom ? 132 : 20)
        }
    }

    private var chromeSurfaceColor: Color {
        model.preferences.liquidGlassUi ? Color.white.opacity(0.14) : Color(red: 0.17, green: 0.17, blue: 0.20)
    }

    private var chromeCardColor: Color {
        model.preferences.liquidGlassUi ? Color.white.opacity(0.09) : Color(red: 0.13, green: 0.13, blue: 0.15)
    }

    private func quickToolCard(icon: String, title: String, subtitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.title3).foregroundStyle(.blue).frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.caption.weight(.bold)).foregroundStyle(.primary).lineLimit(1)
                    Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(chromeCardColor, in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
    }

    private func tileColor(for title: String) -> Color {
        let palette: [Color] = [.blue, .green, .indigo, .orange, .pink, .purple, .teal]
        return palette[abs(title.hashValue) % palette.count]
    }

    // MARK: - Find in Page Bar

    private var findInPageBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("페이지 내 검색...", text: $findInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { Task { await model.findInPage(findInput, forward: true) } }
                .onChange(of: findInput) { val in Task { await model.findInPage(val, forward: true) } }
            if model.findMatchCount > 0 {
                Text("\(model.findCurrentIndex)/\(model.findMatchCount)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Button { Task { await model.findInPage(findInput, forward: false) } } label: { Image(systemName: "chevron.up") }
            Button { Task { await model.findInPage(findInput, forward: true) } } label: { Image(systemName: "chevron.down") }
            Button("완료") {
                showFindBar = false
                findInput = ""
                Task { await model.findInPage("", forward: true) }
            }
            .font(.subheadline.weight(.semibold))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 12)
        .padding(.top, 6)
    }

    // MARK: - Android-Exact Floating Bottom/Top URL Island + Compact Collapsed Pill + Live Suggestions

    private var androidAccentColor: Color { Color(red: 0.545, green: 0.671, blue: 1.0) }
    private var androidFieldColor: Color { Color(red: 0.149, green: 0.129, blue: 0.122) }
    private var androidOutlineColor: Color { Color(red: 0.286, green: 0.251, blue: 0.235) }
    private var androidOnSurfaceColor: Color { Color(red: 0.945, green: 0.910, blue: 0.894) }
    private var androidMutedColor: Color { Color(red: 0.725, green: 0.682, blue: 0.667) }

    private var screenContainerWidth: CGFloat {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first(where: { $0.activationState == .foregroundActive })?.keyWindow?.bounds.width
            ?? scenes.first?.keyWindow?.bounds.width
            ?? UIScreen.main.bounds.width
    }

    private func collapsedPillWidth(for text: String) -> CGFloat {
        let font = UIFont.systemFont(ofSize: 12.5, weight: .semibold)
        let textW = (text as NSString).size(withAttributes: [.font: font]).width
        return min(156, max(82, ceil(textW) + 30))
    }

    private func expandCollapsedToolbar() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        model.setChromeCollapsed(false, animated: true)
    }

    private var floatingAndroidToolbarRegion: some View {
        let isBottom = model.preferences.addressBarPosition == .bottom
        let collapsed = model.isChromeCollapsed && !model.isStartPage && !addressFocused
        let progress: CGFloat = model.isStartPage ? 0.0 : max(0.0, min(1.0, model.chromeCollapseProgress))
        let expBot: CGFloat = screenSafeAreaInsets.bottom > 0 ? 13 : 10
        let colBot: CGFloat = screenSafeAreaInsets.bottom > 0 ? 15 : 12
        let bottomPad: CGFloat = isBottom ? (addressFocused ? 8 : (expBot + (colBot - expBot) * progress)) : 0
        let suggestions = (addressFocused && !address.isEmpty) ? model.urlSuggestions(for: address) : []
        return VStack(spacing: 4) {
            if isBottom && !suggestions.isEmpty {
                floatingSuggestionsCard(suggestions)
                    .padding(.horizontal, 12)
            }
            if isBottom && model.isLoading {
                androidProgressStrip
                    .padding(.horizontal, 12)
            }

            ZStack(alignment: isBottom ? .bottom : .top) {
                // Always-mounted empty-space tap catcher (no structural view tree insert/remove during morph!)
                Color.clear
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .contentShape(Rectangle())
                    .allowsHitTesting(collapsed)
                    .onTapGesture {
                        if collapsed {
                            expandCollapsedToolbar()
                        }
                    }

                morphingUrlIsland(progress: progress, isBottom: isBottom)
                    .padding(.top, isBottom ? 0 : 6)
                    .padding(.bottom, bottomPad)
            }
            .frame(maxWidth: .infinity)

            if !isBottom && model.isLoading {
                androidProgressStrip
                    .padding(.horizontal, 12)
            }
            if !isBottom && !suggestions.isEmpty {
                floatingSuggestionsCard(suggestions)
                    .padding(.horizontal, 12)
            }
        }
    }

    private var androidProgressStrip: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.08))
                Capsule()
                    .fill(androidAccentColor)
                    .frame(width: max(18, geo.size.width * CGFloat(max(0.08, model.estimatedProgress))))
            }
        }
        .frame(height: 2.5)
        .padding(.horizontal, 14)
    }

    private func floatingSuggestionsCard(_ suggestions: [BrowserBookmark]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(suggestions.enumerated()), id: \.element.id) { idx, item in
                Button {
                    address = item.url
                    model.open(item.url)
                    addressFocused = false
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "globe")
                            .font(.caption)
                            .foregroundStyle(androidAccentColor)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.title)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(androidOnSurfaceColor)
                                .lineLimit(1)
                            Text(item.url)
                                .font(.caption2)
                                .foregroundStyle(androidMutedColor)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "arrow.up.left")
                            .font(.caption2)
                            .foregroundStyle(androidMutedColor)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if idx < suggestions.count - 1 {
                    Divider().background(androidOutlineColor.opacity(0.6))
                }
            }
        }
        .background(
            LiquidGlassShapeBackground(
                shape: RoundedRectangle(cornerRadius: 22, style: .continuous),
                tintOpacity: 0.56,
                rimOpacity: 0.36,
                specularOpacity: 0.20,
                shadowRadius: 16
            )
        )
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.horizontal, 4)
    }

    // Exact iOS 26 Safari Continuous Liquid Glass Morphing URL Island (38.5pt top / 45.5pt bottom concentric radii + live scroll-coupled morph!)
    private func morphingUrlIsland(progress: CGFloat, isBottom: Bool) -> some View {
        let p = max(0.0, min(1.0, progress))
        let chromeReveal = max(0.0, min(1.0, (0.66 - p) / 0.66))
        let pillPhase = max(0.0, min(1.0, (p - 0.66) / 0.34))
        let isCollapsedDisplay = p >= 0.50

        let row1H: CGFloat = p <= 0.66
            ? (48.0 - 4.0 * (1.0 - chromeReveal))
            : (44.0 - 13.0 * pillPhase)
        let row2H: CGFloat = 44.0 * chromeReveal
        let vSpacing: CGFloat = 8.0 * chromeReveal
        let topPad: CGFloat = 13.0 * chromeReveal
        let botPad: CGFloat = 12.0 * chromeReveal
        let totalH: CGFloat = topPad + row1H + vSpacing + row2H + botPad

        let collapsedTitle = model.collapsedPillTitle
        let expandedW = max(240.0, screenContainerWidth - 24.0)
        let collapsedW = collapsedPillWidth(for: collapsedTitle)
        let currentW = expandedW + (collapsedW - expandedW) * p

        let collapsedR = totalH * 0.5
        let expTopR: CGFloat = isBottom ? 38.5 : 45.5
        let expBotR: CGFloat = isBottom ? 45.5 : 38.5
        let topR = expTopR * chromeReveal + collapsedR * (1.0 - chromeReveal)
        let botR = expBotR * chromeReveal + collapsedR * (1.0 - chromeReveal)
        let islandShape = SafariIslandShape(topRadius: topR, bottomRadius: botR)

        let activeShortcuts = model.preferences.toolbarShortcuts.isEmpty
            ? ToolbarShortcutAction.defaultOrder
            : model.preferences.toolbarShortcuts
        let displayURL = isCollapsedDisplay
            ? collapsedTitle
            : (address.isEmpty ? "검색 또는 주소 입력" : address)
        let textScale: CGFloat = 1.0 - 0.17 * p
        let textLeadPad: CGFloat = 14.0 * (1.0 - chromeReveal) + (model.preferences.showFullURL ? 50.0 : 78.0) * chromeReveal
        let textTrailPad: CGFloat = 14.0 * (1.0 - chromeReveal) + 78.0 * chromeReveal

        return VStack(spacing: vSpacing) {
            // Row 1: Smoothly morphs 1:1 with scroll drag between 48pt expanded address capsule and 31pt tight Safari pill
            ZStack {
                // Inner dark capsule dissolves seamlessly as chromeReveal -> 0
                Capsule()
                    .fill(
                        model.preferences.liquidGlassUi
                            ? Color.white.opacity(0.08 * chromeReveal)
                            : androidFieldColor.opacity(chromeReveal)
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                addressFocused
                                    ? androidAccentColor
                                    : (model.preferences.liquidGlassUi
                                        ? Color.white.opacity(0.18 * chromeReveal)
                                        : androidOutlineColor.opacity(chromeReveal)),
                                lineWidth: addressFocused ? 1.2 : 0.8
                            )
                    )

                // Always-mounted native UIKit UITextField (auto-selects full URL on keyboard open & supports native iOS Cut/Copy/Paste edit menu!)
                SafariAddressTextField(
                    text: $address,
                    isFocused: $addressFocused,
                    placeholder: "검색 또는 주소 입력",
                    textColor: UIColor(androidOnSurfaceColor),
                    placeholderColor: UIColor(androidMutedColor),
                    tintColor: UIColor(androidAccentColor),
                    fullURLOnFocus: {
                        model.currentURL == "about:blank" ? "" : model.currentURL
                    },
                    onSubmit: { submitted in
                        model.open(submitted)
                        addressFocused = false
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.leading, 48)
                .padding(.trailing, 42)
                .opacity((addressFocused && !isCollapsedDisplay) ? 1.0 : 0.0)
                .allowsHitTesting(addressFocused && !isCollapsedDisplay)

                // Single continuous dead-center domain/URL label (glides & scales 1:1 during scroll morph!)
                Text(displayURL)
                    .font(.system(size: 15, weight: isCollapsedDisplay ? .semibold : .medium))
                    .foregroundStyle(
                        address.isEmpty && !isCollapsedDisplay
                            ? androidMutedColor
                            : (isCollapsedDisplay ? .white : androidOnSurfaceColor)
                    )
                    .shadow(color: .black.opacity(0.65 * p), radius: 2 * p)
                    .lineLimit(1)
                    .scaleEffect(textScale)
                    .padding(.leading, textLeadPad)
                    .padding(.trailing, textTrailPad)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .opacity(addressFocused ? 0.0 : 1.0)
                    .allowsHitTesting(!addressFocused)
                    .onTapGesture {
                        if model.isChromeCollapsed || isCollapsedDisplay {
                            expandCollapsedToolbar()
                        } else {
                            address = model.currentURL == "about:blank" ? "" : model.currentURL
                            addressFocused = true
                        }
                    }

                // Left Page Tools Button + Right Bookmark/Reload/Clear Buttons (fade & scale smoothly with chromeReveal)
                HStack(spacing: 0) {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.80)) {
                            showBrowserMenu = false
                            showPageTools.toggle()
                        }
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(model.isContentBlockingDisabledForCurrentHost ? .orange : androidOnSurfaceColor)
                            .frame(width: 42, height: 42)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(LiquidGlassPressStyle())

                    Spacer(minLength: 0)

                    if addressFocused && !address.isEmpty {
                        Button { address = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 16))
                                .foregroundStyle(androidMutedColor)
                                .frame(width: 36, height: 42)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(LiquidGlassPressStyle())
                    } else {
                        HStack(spacing: 0) {
                            Button {
                                if !model.isStartPage {
                                    showBookmarkEdit = true
                                } else {
                                    showBookmarks = true
                                }
                            } label: {
                                Image(systemName: model.isCurrentBookmarked ? "bookmark.fill" : "bookmark")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(model.isCurrentBookmarked ? androidAccentColor : androidOnSurfaceColor.opacity(0.9))
                                    .frame(width: 36, height: 42)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(LiquidGlassPressStyle())

                            Button {
                                if model.isLoading {
                                    model.stopLoading()
                                } else {
                                    model.reload()
                                }
                            } label: {
                                Image(systemName: model.isLoading ? "xmark" : "arrow.clockwise")
                                    .font(.system(size: 15.5, weight: .semibold))
                                    .foregroundStyle(androidOnSurfaceColor)
                                    .frame(width: 38, height: 42)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(LiquidGlassPressStyle())
                        }
                    }
                }
                .padding(.horizontal, 6)
                .opacity(chromeReveal)
                .scaleEffect(0.72 + 0.28 * chromeReveal)
                .allowsHitTesting(chromeReveal > 0.5)
            }
            .frame(height: row1H)

            // Row 2: Action icons smoothly fold vertically & scale down inside the clipping island!
            GeometryReader { navGeo in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(Array(activeShortcuts.enumerated()), id: \.offset) { _, shortcut in
                            androidToolbarButton(for: shortcut)
                                .frame(maxWidth: activeShortcuts.count <= 6 ? .infinity : nil)
                        }
                    }
                    .frame(minWidth: navGeo.size.width, minHeight: 44)
                }
            }
            .frame(height: row2H)
            .scaleEffect(0.76 + 0.24 * chromeReveal, anchor: .top)
            .opacity(pow(chromeReveal, 1.35))
            .clipped()
            .allowsHitTesting(chromeReveal > 0.5)
        }
        .padding(.horizontal, 12.0 * chromeReveal)
        .padding(.top, topPad)
        .padding(.bottom, botPad)
        .frame(width: currentW)
        .clipShape(islandShape)
        .background {
            if model.preferences.liquidGlassUi {
                LiquidGlassShapeBackground(
                    shape: islandShape,
                    tintOpacity: 0.44 - 0.14 * p,
                    rimOpacity: 0.34 - 0.02 * p,
                    specularOpacity: 0.24 - 0.04 * p,
                    shadowRadius: 16 - 6 * p
                )
            } else {
                islandShape
                    .fill(Color(red: 0.129, green: 0.114, blue: 0.106, opacity: 0.92 - 0.08 * p))
                    .overlay(
                        islandShape.strokeBorder(androidOutlineColor, lineWidth: 1.0)
                    )
                    .shadow(color: .black.opacity(0.30), radius: 10 - 4 * p, y: 4)
            }
        }
        .contentShape(islandShape)
    }

    @ViewBuilder
    private func androidToolbarButton(for shortcut: ToolbarShortcutAction) -> some View {
        let isDisabled = (shortcut == .back && !model.canGoBack) || (shortcut == .forward && !model.canGoForward)
        let navHistoryItems: [BrowserModel.TabNavHistoryItem] = {
            if shortcut == .back && !isDisabled { return model.backHistoryItems() }
            if shortcut == .forward && !isDisabled { return model.forwardHistoryItems() }
            return []
        }()
        if (shortcut == .back || shortcut == .forward) && !navHistoryItems.isEmpty {
            Menu {
                Section(shortcut == .back ? "뒤로 가기 기록" : "앞으로 가기 기록") {
                    ForEach(navHistoryItems) { item in
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            model.navigateToHistoryItem(item)
                        } label: {
                            Text(item.title)
                            if !item.host.isEmpty && item.host.caseInsensitiveCompare(item.title) != .orderedSame {
                                Text(item.host)
                            }
                        }
                    }
                }
            } label: {
                androidToolbarButtonLabel(for: shortcut, isDisabled: isDisabled)
            } primaryAction: {
                triggerToolbarShortcut(shortcut)
            }
        } else {
            Button {
                triggerToolbarShortcut(shortcut)
            } label: {
                androidToolbarButtonLabel(for: shortcut, isDisabled: isDisabled)
            }
            .buttonStyle(LiquidGlassPressStyle())
            .disabled(isDisabled)
        }
    }

    private func androidToolbarButtonLabel(for shortcut: ToolbarShortcutAction, isDisabled: Bool) -> some View {
        Group {
            if shortcut == .tabs {
                // Exact Android tab_count_background.xml: 22x22 rounded-5 square with 2pt border + count
                ZStack {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(androidOnSurfaceColor, lineWidth: 1.9)
                        .frame(width: 22, height: 22)
                    Text(model.visibleTabs.count > 99 ? ":D" : "\(model.visibleTabs.count)")
                        .font(.system(size: 11, weight: .bold).monospacedDigit())
                        .foregroundStyle(androidOnSurfaceColor)
                }
            } else if shortcut == .menu {
                Image(systemName: "ellipsis")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(androidOnSurfaceColor)
            } else {
                Image(systemName: shortcut.systemImage)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(androidOnSurfaceColor)
            }
        }
        .frame(width: 48, height: 44)
        .contentShape(Rectangle())
        .opacity(isDisabled ? 0.35 : 1.0)
        .background {
            if shortcut == .newTab {
                GeometryReader { g in
                    Color.clear
                        .onAppear { toolbarNewTabButtonRect = g.frame(in: .global) }
                        .onChange(of: g.frame(in: .global)) { rect in
                            if rect.width > 10 && rect.height > 10 {
                                toolbarNewTabButtonRect = rect
                            }
                        }
                }
            }
        }
    }

    private func triggerToolbarShortcut(_ action: ToolbarShortcutAction) {
        switch action {
        case .back: model.back()
        case .forward: model.forward()
        case .home: model.home()
        case .newTab:
            openNewTabFromToolbarWithBloom()
        case .tabs:
            openTabOverviewWithHero()
        case .menu:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation(.spring(response: 0.34, dampingFraction: 0.80)) {
                showPageTools = false
                showBrowserMenu.toggle()
            }
        case .findInPage:
            showFindBar = true
        case .contentBlocking:
            model.toggleContentBlockingForCurrentHost()
        case .desktopSite:
            model.toggleDesktopMode()
        case .extensions:
            showExtensions = true
        case .capture:
            showLiveCapture = true
        case .watermark:
            showWatermarkRemover = true
        case .bookshelf:
            showBookshelf = true
        case .vpn:
            showNetworkPrivacy = true
        case .history:
            showHistory = true
        case .bookmarks:
            showBookmarks = true
        case .share:
            if let url = URL(string: model.currentURL), !model.isStartPage {
                sharePayload = [url]
            } else {
                model.status = "공유할 웹페이지가 없습니다."
            }
        case .copyAddress:
            UIPasteboard.general.string = model.currentURL
            model.status = "현재 주소를 클립보드에 복사했습니다."
        case .reopenClosedTab:
            model.restoreClosedTab()
        case .closeAllTabs:
            showCloseAllConfirm = true
        case .settings:
            showSettings = true
        }
    }

    private func profileBorderColor(for tabID: UUID) -> Color {
        if let tab = model.tabs.first(where: { $0.id == tabID }) {
            let groupProfileID = model.groups.first(where: { $0.id == tab.groupID })?.profileID ?? tab.profileID
            if let hex = model.profiles.first(where: { $0.id == groupProfileID })?.colorHex {
                return Color(hex: hex)
            }
        }
        return Color(hex: model.activeProfile.colorHex)
    }

    private func openTabOverviewWithHero() {
        let activeID = model.activeID
        addressFocused = false
        showPageTools = false
        showBrowserMenu = false
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        let screen = UIScreen.main.bounds
        let token = UUID()
        heroMorphToken = token
        pendingOpenHeroTabID = activeID
        openHeroFlightEnded = false
        openHeroSnapshotReady = model.isStartPage
        if !model.isStartPage {
            model.captureSnapshot(for: activeID) {
                guard heroMorphToken == token else { return }
                openHeroSnapshotReady = true
                // Wait one main-thread turn so SwiftUI renders the fresh snapshot into the resting card before revealing
                DispatchQueue.main.async {
                    finishOpenHeroIfReady(token: token, force: false)
                }
            }
        }
        let initialRect = model.tabCardThumbRects[activeID] ?? CGRect(
            x: screen.midX - 88,
            y: screen.midY - 115,
            width: 176,
            height: 230
        )
        let initialIsHero = model.tabCardIsHeroMap[activeID] ?? (model.visibleTabs.count == 1)

        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            isExpandingToWeb = false
            isNewTabHeroBloom = false
            heroTargetRect = initialRect
            heroTargetCornerRadius = initialIsHero ? 22 : 18
            heroTargetBorderColor = UIColor(profileBorderColor(for: activeID))
            heroMorphHiddenTabID = activeID
            heroMorphProgress = 0.0
            overviewMorphProgress = 0.0
            isHeroMorphing = true
            showTabs = true
        }
        withAnimation(.easeOut(duration: 0.06)) {
            toolbarVisible = false
        }

        // Fallback trigger if TabOverview preference/scroll callback takes >120ms (e.g. list mode)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            guard heroMorphToken == token, pendingOpenHeroTabID == activeID else { return }
            let fallbackRect = model.tabCardThumbRects[activeID] ?? initialRect
            let isHero = model.tabCardIsHeroMap[activeID] ?? initialIsHero
            launchOpenHeroFlight(tabID: activeID, targetRect: fallbackRect, isHero: isHero, token: token)
        }
    }

    private func tryLaunchPendingOpenHeroFlight() {
        guard let tabID = pendingOpenHeroTabID,
              let rect = model.tabCardThumbRects[tabID],
              rect.width > 20, rect.height > 20 else { return }
        let isHero = model.tabCardIsHeroMap[tabID] ?? false
        launchOpenHeroFlight(tabID: tabID, targetRect: rect, isHero: isHero, token: heroMorphToken)
    }

    private func finishOpenHeroIfReady(token: UUID, force: Bool) {
        guard heroMorphToken == token, isHeroMorphing, !isExpandingToWeb else { return }
        guard force || (openHeroFlightEnded && openHeroSnapshotReady) else { return }
        // Step 1: Promote TabOverview to front (zIndex 15) and reveal resting card FIRST
        var promoteTx = Transaction()
        promoteTx.disablesAnimations = true
        withTransaction(promoteTx) {
            isHeroMorphing = false
            heroMorphHiddenTabID = nil
        }
        // Step 2: One frame later (now guaranteed safely behind opaque TabOverview!), reset HeroBrowserHostView to idle
        DispatchQueue.main.async {
            guard heroMorphToken == token else { return }
            var resetTx = Transaction()
            resetTx.disablesAnimations = true
            withTransaction(resetTx) {
                heroMorphProgress = 0.0
                heroMorphCommand = HeroMorphCommand(kind: .idle)
            }
        }
    }

    private func launchOpenHeroFlight(tabID: UUID, targetRect: CGRect, isHero: Bool, token: UUID) {
        guard heroMorphToken == token, pendingOpenHeroTabID == tabID else { return }
        pendingOpenHeroTabID = nil
        let corner: CGFloat = isHero ? 22 : 18
        let borderUI = UIColor(profileBorderColor(for: tabID))
        let safeTop = screenSafeAreaInsets.top

        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            heroTargetRect = targetRect
            heroTargetCornerRadius = corner
            heroTargetBorderColor = borderUI
            if !model.isStartPage {
                heroMorphCommand = HeroMorphCommand(
                    kind: .shrinkToCard(rect: targetRect, corner: corner, borderColor: borderUI, safeTop: safeTop)
                )
            }
        }
        withAnimation(.easeOut(duration: 0.24)) {
            overviewMorphProgress = 1.0
        }
        if model.isStartPage {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
                heroMorphProgress = 1.0
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.36) {
            guard heroMorphToken == token else { return }
            openHeroFlightEnded = true
            finishOpenHeroIfReady(token: token, force: false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.50) {
            guard heroMorphToken == token else { return }
            finishOpenHeroIfReady(token: token, force: true)
        }
    }

    private func openNewTabFromToolbarWithBloom() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let originRect = toolbarNewTabButtonRect
        guard originRect.width > 10, originRect.height > 10 else {
            _ = model.newTab()
            if model.preferences.showKeyboardOnNewTab { addressFocused = true }
            return
        }

        let token = UUID()
        heroMorphToken = token
        pendingOpenHeroTabID = nil
        let borderUI = UIColor(Color(hex: model.activeProfile.colorHex))
        let fillUI = UIColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 1.0)

        // Launch pure Core Animation 120fps bloom immediately BEFORE mutating model/persisting
        newTabBloomCommand = NewTabBloomCommand(
            id: token,
            originRect: originRect,
            borderColor: borderUI,
            fillColor: fillUI
        )

        // Switch to the brand-new tab cleanly behind the opaque bloom card (~0.20s) so frame 0 never stalls!
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) {
            guard heroMorphToken == token else { return }
            _ = model.newTab()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.40) {
            guard heroMorphToken == token else { return }
            if model.preferences.showKeyboardOnNewTab { addressFocused = true }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.48) {
            guard heroMorphToken == token else { return }
            newTabBloomCommand = nil
        }
    }

    private func openNewTabWithHero(fromSlotRect: CGRect?, isHero: Bool) {
        let token = UUID()
        heroMorphToken = token
        pendingOpenHeroTabID = nil

        let screen = UIScreen.main.bounds
        let originRect: CGRect
        if let fromSlotRect, fromSlotRect.width > 10, fromSlotRect.height > 10 {
            originRect = fromSlotRect
        } else {
            originRect = CGRect(x: 24, y: screen.height - 96, width: 48, height: 48)
        }
        let borderUI = UIColor(Color(hex: model.activeProfile.colorHex))
        let fillUI = UIColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 1.0)

        // Pure 120fps UIKit Core Animation bloom right out of the "+" button (ZERO SwiftUI per-frame re-layout!)
        newTabBloomCommand = NewTabBloomCommand(
            id: token,
            originRect: originRect,
            borderColor: borderUI,
            fillColor: fillUI
        )
        withAnimation(.easeOut(duration: 0.20)) {
            overviewMorphProgress = 0.0
        }

        // Create and switch to the new tab cleanly while the bloom card covers the screen
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.19) {
            guard heroMorphToken == token else { return }
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                _ = model.newTab()
                showTabs = false
                isHeroMorphing = false
                isExpandingToWeb = false
                isNewTabHeroBloom = false
                heroMorphHiddenTabID = nil
                toolbarVisible = true
                heroMorphCommand = HeroMorphCommand(kind: .idle)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.40) {
            guard heroMorphToken == token else { return }
            if model.preferences.showKeyboardOnNewTab { addressFocused = true }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.48) {
            guard heroMorphToken == token else { return }
            newTabBloomCommand = nil
        }
    }

    private func closeTabOverviewWithHero(selectedTabID: UUID, sourceRect: CGRect?, isHero: Bool, isNewTabBloom: Bool = false) {
        let token = UUID()
        heroMorphToken = token
        pendingOpenHeroTabID = nil
        let safeTop = screenSafeAreaInsets.top

        if selectedTabID != model.activeID {
            model.select(selectedTabID)
        }

        let screen = UIScreen.main.bounds
        let startRect: CGRect
        if let sourceRect, sourceRect.width > 20, sourceRect.height > 20 {
            startRect = sourceRect
        } else if let cached = model.tabCardThumbRects[selectedTabID], cached.width > 20, cached.height > 20 {
            startRect = cached
        } else {
            startRect = CGRect(x: screen.midX - 88, y: screen.midY - 115, width: 176, height: 230)
        }
        let corner: CGFloat = isNewTabBloom ? min(startRect.width, startRect.height) * 0.5 : (isHero ? 22 : 18)
        let borderUI = UIColor(profileBorderColor(for: selectedTabID))

        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            isExpandingToWeb = true
            isNewTabHeroBloom = isNewTabBloom
            heroTargetRect = startRect
            heroTargetCornerRadius = corner
            heroTargetBorderColor = borderUI
            heroMorphHiddenTabID = selectedTabID
            heroMorphProgress = 1.0
            overviewMorphProgress = 1.0
            toolbarVisible = false
            isHeroMorphing = true
            if !model.isStartPage {
                heroMorphCommand = HeroMorphCommand(
                    kind: .expandFromCard(rect: startRect, corner: corner, borderColor: borderUI, safeTop: safeTop)
                )
            }
        }

        if model.isStartPage {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) {
                guard heroMorphToken == token else { return }
                withAnimation(.spring(response: isNewTabBloom ? 0.36 : 0.34, dampingFraction: 0.88)) {
                    heroMorphProgress = 0.0
                }
                withAnimation(.easeOut(duration: 0.24)) {
                    overviewMorphProgress = 0.0
                }
            }
        } else {
            withAnimation(.easeOut(duration: 0.24)) {
                overviewMorphProgress = 0.0
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            guard heroMorphToken == token else { return }
            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                toolbarVisible = true
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (isNewTabBloom ? 0.40 : 0.38)) {
            guard heroMorphToken == token else { return }
            var endTx = Transaction()
            endTx.disablesAnimations = true
            withTransaction(endTx) {
                showTabs = false
                isHeroMorphing = false
                isExpandingToWeb = false
                isNewTabHeroBloom = false
                heroMorphHiddenTabID = nil
                toolbarVisible = true
                heroMorphCommand = HeroMorphCommand(kind: .idle)
            }
        }
    }

    private func fetchUpdateStatusMessage() async -> String {
        guard let url = URL(string: "https://api.github.com/repos/omyeol/Omyaru-Browser/releases/tags/ios-latest") else {
            return "업데이트 주소를 확인할 수 없습니다."
        }
        do {
            var request = URLRequest(url: url)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let (data, _) = try await URLSession.shared.data(for: request)
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let release = json?["name"] as? String ?? ""
            let installed = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? BrowserModel.appVersionName
            return release.contains(installed)
                ? "최신 버전(v\(installed))입니다."
                : "새 버전: \(release). AltStore 소스에서 업데이트할 수 있습니다."
        } catch {
            return "업데이트를 확인하지 못했습니다: \(error.localizedDescription)"
        }
    }

    private func checkUpdates() async {
        updateMessage = await fetchUpdateStatusMessage()
    }
}

// MARK: - Page Tools Sheet (Exact Android PageToolsDialog.kt Layout: [- 5%] [100% Picker] [+ 5%] + 4-Button Grid!)

struct PageToolsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: BrowserModel
    var onStartFind: () -> Void
    var onOpenCapture: () -> Void
    var onOpenWatermark: () -> Void
    var onOpenExtensions: () -> Void
    @State private var showZoomPicker = false

    private var currentPercent: Int {
        Int(((model.activeTab?.pageZoom ?? model.preferences.fontScale) * 100).rounded())
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                // 1. Top Section: [-] [현재 비율%] [+]
                HStack(spacing: 14) {
                    Button {
                        model.setPageZoom((model.activeTab?.pageZoom ?? model.preferences.fontScale) - 0.05)
                    } label: {
                        Image(systemName: "minus")
                            .frame(width: 44, height: 44)
                            .background(Color(red: 0.17, green: 0.17, blue: 0.20), in: Circle())
                    }

                    Button {
                        showZoomPicker = true
                    } label: {
                        Text("\(currentPercent)%")
                            .font(.headline.monospacedDigit())
                            .foregroundStyle(.blue)
                            .padding(.horizontal, 24)
                            .frame(height: 44)
                            .background(Color(red: 0.17, green: 0.17, blue: 0.20), in: Capsule())
                    }

                    Button {
                        model.setPageZoom((model.activeTab?.pageZoom ?? model.preferences.fontScale) + 0.05)
                    } label: {
                        Image(systemName: "plus")
                            .frame(width: 44, height: 44)
                            .background(Color(red: 0.17, green: 0.17, blue: 0.20), in: Circle())
                    }
                }
                .buttonStyle(.plain)
                .padding(.top, 8)

                Divider()

                // 2. 4-Column Quick Actions Grid (Exact Android PageToolsDialog Parity!)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 12) {
                    pageActionTile(icon: "puzzlepiece.extension", label: "확장프로그램", active: false) {
                        onOpenExtensions()
                    }
                    pageActionTile(icon: "magnifyingglass", label: "페이지 찾기", active: false) {
                        onStartFind()
                    }
                    pageActionTile(
                        icon: "shield.lefthalf.filled",
                        label: model.isContentBlockingDisabledForCurrentHost ? "차단 켜기" : "차단 끄기",
                        active: !model.isContentBlockingDisabledForCurrentHost
                    ) {
                        model.toggleContentBlockingForCurrentHost()
                        dismiss()
                    }
                    pageActionTile(
                        icon: "desktopcomputer",
                        label: model.activeTab?.isDesktopMode == true ? "모바일" : "데스크톱",
                        active: model.activeTab?.isDesktopMode == true
                    ) {
                        model.toggleDesktopMode()
                        dismiss()
                    }
                }

                // 3. Extra Tools Row
                HStack(spacing: 10) {
                    Button {
                        onOpenCapture()
                    } label: {
                        Label("영역 캡처", systemImage: "viewfinder")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        onOpenWatermark()
                    } label: {
                        Label("워터마크 제거", systemImage: "wand.and.stars")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                    }
                    .buttonStyle(.bordered)
                }

                // 4. Media PiP & Seek Controls (Android BrowserMediaController Parity!)
                HStack(spacing: 8) {
                    let secs = model.preferences.pipSeekSeconds
                    Button {
                        model.seekActiveMedia(by: -secs)
                    } label: {
                        Label("-\(secs)초", systemImage: "gobackward")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(Color(red: 0.16, green: 0.16, blue: 0.19), in: RoundedRectangle(cornerRadius: 12))
                    }
                    Button {
                        model.enterActiveVideoPiP()
                        dismiss()
                    } label: {
                        Label("PiP 전환", systemImage: "pip.enter")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(Color(red: 0.16, green: 0.16, blue: 0.19), in: RoundedRectangle(cornerRadius: 12))
                    }
                    Button {
                        model.seekActiveMedia(by: secs)
                    } label: {
                        Label("+\(secs)초", systemImage: "goforward")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(Color(red: 0.16, green: 0.16, blue: 0.19), in: RoundedRectangle(cornerRadius: 12))
                    }
                }
                .buttonStyle(.plain)

                Spacer()
            }
            .padding(16)
            .navigationTitle("페이지 도구")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("닫기") { dismiss() }
                }
            }
            .confirmationDialog("배율 선택 (50% ~ 200%)", isPresented: $showZoomPicker) {
                ForEach([50, 75, 90, 100, 110, 125, 150, 175, 200], id: \.self) { pct in
                    Button("\(pct)%") { model.setPageZoom(Double(pct) / 100.0) }
                }
                Button("취소", role: .cancel) {}
            }
        }
        .presentationDetents([.medium])
    }

    private func pageActionTile(icon: String, label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundStyle(active ? .blue : .primary)
                Text(label)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(Color(red: 0.16, green: 0.16, blue: 0.19), in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - iOS 26 Safari Liquid Glass Fullscreen Tab Overview (Exact Reference Video 00:01, 00:11-00:26!)

private struct TabCardFramePreferenceKey: PreferenceKey {
    static var defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private final class TabCardTouchView: UIView {
    var excludeTopRightSize: CGFloat = 0

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if excludeTopRightSize > 0,
           point.x >= bounds.width - excludeTopRightSize,
           point.y <= excludeTopRightSize {
            return false
        }
        return super.point(inside: point, with: event)
    }
}

/// Native UIKit Tap + Continuous LongPress surface for TabOverview cards:
/// - Eliminates SwiftUI SequenceGesture's ~0.7-1.0s inter-gesture timeout when lifting straight up without dragging!
/// - Fires `.began` at 0.18s (snappy hold), tracks 60/120Hz `.changed` drag in window coordinates, and fires `.ended` with 0ms latency on finger-up!
/// - Lets ScrollView vertical scrolling and TabView horizontal paging win natively whenever the finger moves before 0.18s.
private struct TabCardGestureOverlay: UIViewRepresentable {
    var isLongPressEnabled: Bool
    var excludeTopRightCloseSize: CGFloat
    var onTap: () -> Void
    var onLongPressBegan: (CGPoint) -> Void
    var onLongPressChanged: (CGPoint) -> Void
    var onLongPressEnded: () -> Void
    var onLongPressCancelled: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onTap: onTap,
            onLongPressBegan: onLongPressBegan,
            onLongPressChanged: onLongPressChanged,
            onLongPressEnded: onLongPressEnded,
            onLongPressCancelled: onLongPressCancelled
        )
    }

    func makeUIView(context: Context) -> TabCardTouchView {
        let view = TabCardTouchView(frame: .zero)
        view.backgroundColor = .clear
        view.isOpaque = false
        view.isUserInteractionEnabled = true
        view.excludeTopRightSize = excludeTopRightCloseSize

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator

        let lp = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleLongPress(_:)))
        lp.minimumPressDuration = 0.18
        lp.allowableMovement = 14
        lp.cancelsTouchesInView = true
        lp.isEnabled = isLongPressEnabled
        lp.delegate = context.coordinator

        tap.require(toFail: lp)

        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(lp)
        context.coordinator.tapRecognizer = tap
        context.coordinator.longPressRecognizer = lp
        return view
    }

    func updateUIView(_ uiView: TabCardTouchView, context: Context) {
        uiView.excludeTopRightSize = excludeTopRightCloseSize
        context.coordinator.onTap = onTap
        context.coordinator.onLongPressBegan = onLongPressBegan
        context.coordinator.onLongPressChanged = onLongPressChanged
        context.coordinator.onLongPressEnded = onLongPressEnded
        context.coordinator.onLongPressCancelled = onLongPressCancelled
        if let lp = context.coordinator.longPressRecognizer,
           lp.state != .began && lp.state != .changed {
            lp.isEnabled = isLongPressEnabled
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onTap: () -> Void
        var onLongPressBegan: (CGPoint) -> Void
        var onLongPressChanged: (CGPoint) -> Void
        var onLongPressEnded: () -> Void
        var onLongPressCancelled: () -> Void
        weak var tapRecognizer: UITapGestureRecognizer?
        weak var longPressRecognizer: UILongPressGestureRecognizer?

        init(
            onTap: @escaping () -> Void,
            onLongPressBegan: @escaping (CGPoint) -> Void,
            onLongPressChanged: @escaping (CGPoint) -> Void,
            onLongPressEnded: @escaping () -> Void,
            onLongPressCancelled: @escaping () -> Void
        ) {
            self.onTap = onTap
            self.onLongPressBegan = onLongPressBegan
            self.onLongPressChanged = onLongPressChanged
            self.onLongPressEnded = onLongPressEnded
            self.onLongPressCancelled = onLongPressCancelled
        }

        @objc func handleTap(_ gr: UITapGestureRecognizer) {
            guard gr.state == .ended else { return }
            onTap()
        }

        @objc func handleLongPress(_ gr: UILongPressGestureRecognizer) {
            let screenPt = gr.location(in: gr.view?.window)
            switch gr.state {
            case .began:
                onLongPressBegan(screenPt)
            case .changed:
                onLongPressChanged(screenPt)
            case .ended:
                onLongPressEnded()
            case .cancelled, .failed:
                onLongPressCancelled()
            default:
                break
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            return false
        }
    }
}

struct TabOverview: View {
    @EnvironmentObject private var model: BrowserModel
    let initialSavedScrollOffsets: [UUID: CGFloat]
    var morphProgress: CGFloat = 1.0
    var isExpandingToWeb: Bool = false
    var hiddenHeroTabID: UUID? = nil
    var onCardRectsUpdated: () -> Void = {}
    var onSelectTabWithHero: (UUID, CGRect?, Bool) -> Void = { _, _, _ in }
    var onNewTabWithHero: (CGRect?, Bool) -> Void = { _, _ in }
    var onDismiss: () -> Void

    @Namespace private var pillNamespace
    @State private var pagedGroupID: UUID
    @State private var searchMode = false
    @State private var searchQuery = ""
    @State private var selectionMode = false
    @State private var selectedTabIDs: Set<UUID> = []
    @State private var useGridLayout = true
    @State private var showTopMenu = false
    @State private var contextMenuTab: BrowserTab? = nil
    @State private var contextMenuSourceRect: CGRect = .zero
    @State private var contextMenuIsHero = false
    @State private var contextMenuStartScale: CGFloat = 1.0
    @State private var contextMenuExpanded = false
    @State private var contextMenuSessionID = UUID()
    @State private var pillDragStartIndex: Int? = nil
    @State private var pillDragLastSteppedIndex: Int? = nil
    @State private var pillDragVisualOffset: CGFloat = 0
    @State private var pillDidDrag = false
    @State private var newGroupName = ""
    @State private var showingNewGroup = false
    @State private var showingGroupManager = false
    @State private var showingBatchMove = false
    @State private var batchMoveIDs: Set<UUID> = []
    @State private var showingCloseAllConfirm = false
    @State private var draggingTabID: UUID? = nil
    @State private var dragSessionID = UUID()
    @State private var dragCardThumbHeight: CGFloat = 180
    @State private var dragCardWidth: CGFloat = 160
    @State private var dragCardIsHero = false
    @State private var dragOriginCenter: CGPoint = .zero
    @State private var dragCardGlobalCenter: CGPoint = .zero
    @State private var dragCardScale: CGFloat = 1.0
    @State private var dragFirstLocation: CGPoint? = nil
    @State private var dragMovedBeyondThreshold = false
    @State private var dragOriginIndex: Int? = nil
    @State private var dragTargetIndex: Int? = nil
    @State private var dragSlotFrames: [CGRect] = []
    @State private var isSettlingDrop = false
    @State private var tabFrames: [UUID: CGRect] = [:]
    @State private var initialScrollReadyGroupIDs: Set<UUID> = []
    @State private var initialScrollAppearedGroupIDs: Set<UUID> = []
    @State private var preScrollActiveMinY: [UUID: CGFloat] = [:]
    @State private var closingGhosts: [ClosingTabGhost] = []
    @State private var groupViewportRects: [UUID: CGRect] = [:]
    @State private var overviewPlusButtonRect: CGRect = .zero
    @FocusState private var searchFieldFocused: Bool

    init(
        initialGroupID: UUID = BrowserModel.defaultGroupID,
        initialSavedScrollOffsets: [UUID: CGFloat] = [:],
        morphProgress: CGFloat = 1.0,
        isExpandingToWeb: Bool = false,
        hiddenHeroTabID: UUID? = nil,
        onCardRectsUpdated: @escaping () -> Void = {},
        onSelectTabWithHero: @escaping (UUID, CGRect?, Bool) -> Void = { _, _, _ in },
        onNewTabWithHero: @escaping (CGRect?, Bool) -> Void = { _, _ in },
        onDismiss: @escaping () -> Void
    ) {
        self.initialSavedScrollOffsets = initialSavedScrollOffsets
        self.morphProgress = morphProgress
        self.isExpandingToWeb = isExpandingToWeb
        self.hiddenHeroTabID = hiddenHeroTabID
        self.onCardRectsUpdated = onCardRectsUpdated
        self.onSelectTabWithHero = onSelectTabWithHero
        self.onNewTabWithHero = onNewTabWithHero
        self.onDismiss = onDismiss
        _pagedGroupID = State(initialValue: initialGroupID)
    }

    private func displayedTabs(for groupID: UUID) -> [BrowserTab] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let raw = model.tabs(forGroup: groupID)
        return q.isEmpty ? raw : raw.filter {
            $0.title.lowercased().contains(q) || $0.url.lowercased().contains(q)
        }
    }

    var body: some View {
        ZStack {
            // Solid dark charcoal base stays opaque during Hero Zoom morph so white pages NEVER bleed outside the shrinking border!
            ZStack {
                Color(red: 0.09, green: 0.10, blue: 0.12).ignoresSafeArea()
                if model.preferences.liquidGlassUi {
                    Rectangle().fill(.ultraThinMaterial).opacity(0.45).ignoresSafeArea()
                    RadialGradient(
                        colors: [
                            Color(hex: model.activeProfile.colorHex).opacity(0.16),
                            Color(red: 0.16, green: 0.11, blue: 0.14).opacity(0.22),
                            Color.black.opacity(0.35)
                        ],
                        center: .topLeading,
                        startRadius: 40,
                        endRadius: 540
                    )
                    .ignoresSafeArea()
                }
            }

            VStack(spacing: 0) {
                liquidGlassTopBar
                    .zIndex(10)

                // Exact Frames 00:15 -> 00:21: Native Interactive Horizontal Swipe Pager across ALL Groups!
                TabView(selection: $pagedGroupID) {
                    ForEach(model.workspaceGroupIDs, id: \.self) { groupID in
                        groupPageView(for: groupID)
                            .tag(groupID)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .scrollDisabled(draggingTabID != nil || contextMenuTab != nil)
                .animation(.spring(response: 0.34, dampingFraction: 0.86), value: pagedGroupID)
                .zIndex(1)

                liquidGlassBottomCarouselBar
                    .zIndex(10)
            }
            .scaleEffect(isExpandingToWeb ? (0.95 + 0.05 * morphProgress) : 1.0)
            .opacity(Double(morphProgress))

            // Full-screen floating lifted tab card in exact .global screen coordinates (zero TabView offset mismatch!)
            if let dragID = draggingTabID,
               let draggedTab = model.tabs.first(where: { $0.id == dragID }) {
                GeometryReader { overlayGeo in
                    let origin = overlayGeo.frame(in: .global).origin
                    safariTabCardVisual(
                        tab: draggedTab,
                        cardHeight: dragCardThumbHeight,
                        isHeroSingle: dragCardIsHero,
                        isLiftedOverlay: true
                    )
                    .frame(width: dragCardWidth)
                    .scaleEffect(dragCardScale)
                    .position(
                        x: dragCardGlobalCenter.x - origin.x,
                        y: dragCardGlobalCenter.y - origin.y
                    )
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .zIndex(80)
            }

            // Exact Video Frames 00:22 -> 00:25: Morphing Top-Right Menu Popover with Inline Expandable Profile List!
            LiquidGlassMorphContainer(
                isPresented: showTopMenu,
                alignment: .topTrailing,
                anchor: .topTrailing,
                edgeInsets: EdgeInsets(top: 70, leading: 16, bottom: 0, trailing: 14),
                onDismiss: { showTopMenu = false }
            ) {
                LiquidGlassTabOverviewMenuPopover(
                    model: model,
                    selectionMode: selectionMode,
                    selectedCount: selectedTabIDs.count,
                    useGridLayout: useGridLayout,
                    onDismiss: {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) { showTopMenu = false }
                    },
                    onManageGroups: { showingGroupManager = true },
                    onEnterSelectionMode: {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                            selectionMode = true
                            selectedTabIDs.removeAll()
                        }
                    },
                    onSelectAll: {
                        selectedTabIDs = Set(model.visibleTabs.map(\.id))
                    },
                    onMoveSelected: {
                        guard !selectedTabIDs.isEmpty else { return }
                        batchMoveIDs = selectedTabIDs
                        showingBatchMove = true
                    },
                    onCloseSelected: {
                        let toClose = selectedTabIDs
                        selectedTabIDs.removeAll()
                        selectionMode = false
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                            model.closeTabs(toClose)
                        }
                    },
                    onToggleGridList: {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                            useGridLayout.toggle()
                        }
                    },
                    onCloseOtherTabs: {
                        let groupTabs = displayedTabs(for: pagedGroupID)
                        let keepID = groupTabs.first(where: { $0.id == model.activeID })?.id ?? groupTabs.first?.id
                        if let keepID {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                                model.closeOtherTabs(keeping: keepID)
                            }
                        }
                    },
                    onCloseAllTabs: { showingCloseAllConfirm = true }
                )
            }

            // Exact Safari Video Match: In-Place Lifted Tab Thumbnail Preview + Anchored Liquid Glass Context Menu!
            if let targetTab = contextMenuTab {
                safariTabContextOverlay(for: targetTab)
                    .zIndex(95)
            }
        }
        .onAppear {
            pagedGroupID = model.activeGroupID
        }
        .onChange(of: pagedGroupID) { nextGroup in
            if nextGroup != model.activeGroupID {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                model.selectGroup(nextGroup)
            }
        }
        .onChange(of: model.activeGroupID) { nextGroup in
            if pagedGroupID != nextGroup {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                    pagedGroupID = nextGroup
                }
            }
        }
        .alert("새 탭 그룹", isPresented: $showingNewGroup) {
            TextField("그룹 이름", text: $newGroupName)
            Button("만들기") { model.addGroup(newGroupName); newGroupName = "" }
            Button("취소", role: .cancel) { newGroupName = "" }
        }
        .sheet(isPresented: $showingGroupManager) {
            TabGroupManagerSheet(model: model)
        }
        .sheet(isPresented: $showingBatchMove) {
            TabBatchMoveSheet(model: model, tabIDs: batchMoveIDs) {
                selectedTabIDs.removeAll()
                selectionMode = false
            }
        }
        .sheet(isPresented: $showingCloseAllConfirm) {
            CloseAllTabsCountdownSheet(tabCount: model.visibleTabs.count) {
                model.closeAllVisibleTabs()
                onDismiss()
            }
        }
    }

    // Exact Video Top Bar: Floating Liquid Glass Circles [🔍] [≡] ... [⋯]
    private var liquidGlassTopBar: some View {
        ZStack {
            HStack(spacing: 10) {
                LiquidGlassCircleButton(systemImage: selectionMode ? "checkmark" : "magnifyingglass", size: 42, iconSize: 16) {
                    if selectionMode {
                        if selectedTabIDs.count == model.visibleTabs.count {
                            selectedTabIDs.removeAll()
                        } else {
                            selectedTabIDs = Set(model.visibleTabs.map(\.id))
                        }
                    } else {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                            searchMode = true
                        }
                        searchFieldFocused = true
                    }
                }

                if !selectionMode {
                    LiquidGlassCircleButton(
                        systemImage: useGridLayout ? "line.3.horizontal.decrease" : "square.grid.2x2",
                        size: 42,
                        iconSize: 15
                    ) {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                            useGridLayout.toggle()
                        }
                    }
                }

                Spacer()

                if selectionMode {
                    Text("\(selectedTabIDs.count)개 선택됨")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .frame(height: 38)
                        .background(LiquidGlassShapeBackground(shape: Capsule(), tintOpacity: 0.42, rimOpacity: 0.34, shadowRadius: 8))
                    Spacer()
                }

                LiquidGlassCircleButton(systemImage: "ellipsis", size: 42, iconSize: 17) {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.80)) {
                        showTopMenu.toggle()
                    }
                }
            }
            .opacity(searchMode && !selectionMode ? 0 : 1)

            if searchMode && !selectionMode {
                HStack(spacing: 8) {
                    LiquidGlassCircleButton(systemImage: "chevron.left", size: 42, iconSize: 16) {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                            searchMode = false
                            searchQuery = ""
                            searchFieldFocused = false
                        }
                    }

                    TextField("탭 제목 또는 주소 검색", text: $searchQuery)
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .focused($searchFieldFocused)
                        .padding(.horizontal, 16)
                        .frame(height: 42)
                        .background(LiquidGlassShapeBackground(shape: Capsule(), tintOpacity: 0.46, rimOpacity: 0.34, shadowRadius: 10))

                    LiquidGlassCircleButton(systemImage: "xmark", size: 42, iconSize: 15) {
                        if !searchQuery.isEmpty {
                            searchQuery = ""
                        } else {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                                searchMode = false
                                searchFieldFocused = false
                            }
                        }
                    }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 16)
        .padding(.bottom, 6)
    }

    // Group Page Content (Bold Group Header + Centered Single Hero Card OR Responsive Liquid Glass Grid)
    private func groupPageView(for groupID: UUID) -> some View {
        let groupTabs = displayedTabs(for: groupID)
        let headerTitle = model.groupHeaderTitle(for: groupID)
        let colCount = min(10, max(1, model.preferences.tabGridColumns))
        let ratio = model.preferences.tabThumbnailAspectRatio.heightRatio

        return GeometryReader { outerGeo in
            let isSingleHero = (groupTabs.count == 1 && headerTitle == nil && !selectionMode)
            let contentW = max(120, outerGeo.size.width - 28)
            let heroW = min(outerGeo.size.width * 0.68, 285)
            let heroH = min(outerGeo.size.height * 0.60, heroW * 1.38)
            let cellWidth = max(46, (contentW - CGFloat(colCount - 1) * 12) / CGFloat(colCount))
            let gridThumbHeight = min(290, max(78, cellWidth * ratio))
            let gridCellH = gridThumbHeight + 25
            let rowCount = max(1, (groupTabs.count + colCount - 1) / colCount)
            let headerOffset: CGFloat = (headerTitle == nil ? 0 : 50)
            let gridTopPad: CGFloat = isSingleHero ? 0 : 8
            let naturalGridH: CGFloat = isSingleHero
                ? (16 + heroH + 25 + 16)
                : (gridTopPad + CGFloat(rowCount) * gridCellH + CGFloat(max(0, rowCount - 1)) * 14 + 16)
            let totalContentH = headerOffset + naturalGridH + 12
            let viewportH = max(1, outerGeo.size.height)
            let maxScrollY = max(0, totalContentH - viewportH)
            let activeIndex = groupTabs.firstIndex(where: { $0.id == model.activeID })
            let desiredScrollY = computeDesiredInitialScrollY(
                groupID: groupID,
                activeIndex: activeIndex,
                colCount: colCount,
                headerOffset: headerOffset,
                gridTopPad: gridTopPad,
                gridCellH: gridCellH,
                viewportH: viewportH,
                maxScrollY: maxScrollY,
                isSingleHero: isSingleHero
            )
            let activeCardTopInContent: CGFloat = activeIndex.map {
                headerOffset + gridTopPad + CGFloat($0 / colCount) * (gridCellH + 14)
            } ?? 0
            let needsInitialScroll = (!isSingleHero && useGridLayout && desiredScrollY > 1.0)

            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 12) {
                        // Exact Video Frames 00:16 -> 00:20: Large Bold Group Title ("무제", "만화", "만화 어허")
                        if let headerTitle {
                            HStack(spacing: 8) {
                                if groupID == BrowserModel.privateGroupID {
                                    Image(systemName: "lock.fill")
                                        .font(.system(size: 22, weight: .semibold))
                                        .foregroundStyle(Color(hex: "#C4B2FF"))
                                } else if model.isLocalDefaultGroup(groupID) {
                                    Image(systemName: BrowserModel.localDeviceSymbol)
                                        .font(.system(size: 22, weight: .semibold))
                                        .foregroundStyle(Color(hex: "#7AD7F0"))
                                }
                                Text(headerTitle)
                                    .font(.system(size: 28, weight: .bold))
                                    .foregroundStyle(.white)
                            }
                            .frame(height: 38, alignment: .leading)
                            .padding(.horizontal, 16)
                        }

                        if groupTabs.isEmpty {
                            VStack(spacing: 10) {
                                Image(systemName: groupID == BrowserModel.privateGroupID ? "lock.fill" : (model.isLocalDefaultGroup(groupID) ? BrowserModel.localDeviceSymbol : "square.on.square"))
                                    .font(.system(size: 36))
                                    .foregroundStyle(.white.opacity(0.4))
                                Text(searchQuery.isEmpty ? "열려 있는 탭이 없습니다." : "일치하는 탭이 없습니다.")
                                    .font(.subheadline)
                                    .foregroundStyle(.white.opacity(0.65))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 110)
                        } else if !useGridLayout {
                            VStack(spacing: 8) {
                                ForEach(groupTabs) { tab in
                                    liquidGlassListRow(tab: tab)
                                }
                            }
                            .padding(.horizontal, 14)
                        } else {
                            unifiedTabGrid(
                                groupTabs: groupTabs,
                                groupID: groupID,
                                colCount: colCount,
                                contentW: contentW,
                                cellWidth: cellWidth,
                                gridThumbHeight: gridThumbHeight,
                                heroW: heroW,
                                heroH: heroH,
                                isSingleHero: isSingleHero,
                                headerTitle: headerTitle,
                                outerGeo: outerGeo,
                                scrollProxy: proxy
                            )
                        }
                    }
                    .padding(.bottom, 12)
                    .background(
                        TabGridScrollBridge(
                            targetInitialScrollY: desiredScrollY,
                            maxScrollY: maxScrollY,
                            shouldApplyInitialScroll: needsInitialScroll,
                            isLayoutReady: outerGeo.size.height > 100,
                            onInitialScrollApplied: { _ in
                                initialScrollAppearedGroupIDs.insert(groupID)
                                guard groupID == model.activeGroupID else { return }
                                if !needsInitialScroll {
                                    commitFramesAndSignalReady(
                                        groupID: groupID,
                                        groupTabs: groupTabs,
                                        cardH: isSingleHero ? heroH : gridThumbHeight,
                                        isSingleHero: isSingleHero
                                    )
                                }
                            },
                            onScrollOffsetChanged: { offsetY in
                                model.savedTabOverviewScrollY[groupID] = offsetY
                            }
                        )
                        .frame(width: 1, height: 1)
                        .allowsHitTesting(false)
                    )
                }
                .scrollDisabled(draggingTabID != nil || contextMenuTab != nil)
                .onAppear {
                    groupViewportRects[groupID] = outerGeo.frame(in: .global)
                    guard groupID == model.activeGroupID else { return }
                    if needsInitialScroll {
                        // Safety fallback if UIScrollView scroll finishes without moving >2pt (beats BrowserScreen's 120ms timer)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.07) {
                            guard !initialScrollReadyGroupIDs.contains(groupID) else { return }
                            commitFramesAndSignalReady(
                                groupID: groupID,
                                groupTabs: groupTabs,
                                cardH: isSingleHero ? heroH : gridThumbHeight,
                                isSingleHero: isSingleHero
                            )
                        }
                    } else {
                        commitFramesAndSignalReady(
                            groupID: groupID,
                            groupTabs: groupTabs,
                            cardH: isSingleHero ? heroH : gridThumbHeight,
                            isSingleHero: isSingleHero
                        )
                    }
                }
                .onChange(of: outerGeo.size) { _ in
                    groupViewportRects[groupID] = outerGeo.frame(in: .global)
                }
                .onPreferenceChange(TabCardFramePreferenceKey.self) { frames in
                    let vpRect = outerGeo.frame(in: .global)
                    groupViewportRects[groupID] = vpRect
                    let currentCardH = isSingleHero ? heroH : gridThumbHeight
                    for (id, rect) in frames {
                        tabFrames[id] = rect
                    }
                    guard !frames.isEmpty else { return }

                    if groupID == model.activeGroupID && needsInitialScroll && !initialScrollReadyGroupIDs.contains(groupID) {
                        if let activeRect = frames[model.activeID] {
                            let expectedActiveMinY = vpRect.minY + activeCardTopInContent - desiredScrollY
                            let matchesExpected = abs(activeRect.minY - expectedActiveMinY) < 24
                            if preScrollActiveMinY[groupID] == nil {
                                preScrollActiveMinY[groupID] = activeRect.minY
                                guard matchesExpected && initialScrollAppearedGroupIDs.contains(groupID) else { return }
                            } else if let preY = preScrollActiveMinY[groupID], abs(activeRect.minY - preY) <= 2.0 && !matchesExpected {
                                return
                            }
                            initialScrollReadyGroupIDs.insert(groupID)
                        } else {
                            return
                        }
                    }

                    for (id, rect) in frames {
                        let thumbRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: currentCardH)
                        model.tabCardThumbRects[id] = thumbRect
                        model.tabCardIsHeroMap[id] = isSingleHero
                    }
                    if groupID == model.activeGroupID && (!needsInitialScroll || initialScrollReadyGroupIDs.contains(groupID)) {
                        onCardRectsUpdated()
                    }
                }
            }
        }
    }

    private func computeDesiredInitialScrollY(
        groupID: UUID,
        activeIndex: Int?,
        colCount: Int,
        headerOffset: CGFloat,
        gridTopPad: CGFloat,
        gridCellH: CGFloat,
        viewportH: CGFloat,
        maxScrollY: CGFloat,
        isSingleHero: Bool
    ) -> CGFloat {
        guard !isSingleHero, useGridLayout, maxScrollY > 1.0 else { return 0 }
        let savedRaw = initialSavedScrollOffsets[groupID]
        let defaultScrollY: CGFloat = model.preferences.tabsStartFromBottom ? maxScrollY : 0
        let baseScrollY = min(maxScrollY, max(0, savedRaw ?? defaultScrollY))

        guard let activeIndex else { return baseScrollY }
        let row = activeIndex / colCount
        let cardTop = headerOffset + gridTopPad + CGFloat(row) * (gridCellH + 14)
        let cardBottom = cardTop + gridCellH

        // Exact Safari top/bottom bar clearance margins inside outerGeo (outerGeo lies strictly between top & bottom bars)
        let topClearance: CGFloat = 8
        let bottomClearance: CGFloat = 12

        let visibleTop = cardTop - baseScrollY
        let visibleBottom = cardBottom - baseScrollY

        if visibleTop < topClearance {
            // Card was tucked under / above the top buttons -> scroll UP just enough so card clears top bar cleanly
            return min(maxScrollY, max(0, cardTop - topClearance))
        }
        if visibleBottom > viewportH - bottomClearance {
            // Card (or its title) was tucked under / below the bottom buttons -> scroll DOWN just enough so card clears bottom bar cleanly
            return min(maxScrollY, max(0, cardBottom - (viewportH - bottomClearance)))
        }
        return baseScrollY
    }

    private func commitFramesAndSignalReady(
        groupID: UUID,
        groupTabs: [BrowserTab],
        cardH: CGFloat,
        isSingleHero: Bool
    ) {
        for tab in groupTabs {
            if let rect = tabFrames[tab.id] {
                model.tabCardThumbRects[tab.id] = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: cardH)
                model.tabCardIsHeroMap[tab.id] = isSingleHero
            }
        }
        initialScrollReadyGroupIDs.insert(groupID)
        onCardRectsUpdated()
    }

    private func unifiedTabGrid(
        groupTabs: [BrowserTab],
        groupID: UUID,
        colCount: Int,
        contentW: CGFloat,
        cellWidth: CGFloat,
        gridThumbHeight: CGFloat,
        heroW: CGFloat,
        heroH: CGFloat,
        isSingleHero: Bool,
        headerTitle: String?,
        outerGeo: GeometryProxy,
        scrollProxy: ScrollViewProxy
    ) -> some View {
        let colSpacing: CGFloat = 12
        let rowSpacing: CGFloat = 14
        let gridTopPad: CGFloat = isSingleHero ? 0 : 8
        let gridCellH = gridThumbHeight + 25
        let heroCellH = heroH + 25
        let rowCount = max(1, (groupTabs.count + colCount - 1) / colCount)
        let naturalGridH: CGFloat = isSingleHero
            ? (16 + heroCellH + 16)
            : (gridTopPad + CGFloat(rowCount) * gridCellH + CGFloat(max(0, rowCount - 1)) * rowSpacing + 16)
        let minContainerH = max(0, outerGeo.size.height - (headerTitle == nil ? 12 : 54))
        let groupGhosts = closingGhosts.filter { $0.groupID == groupID }

        return VStack(spacing: 0) {
            if model.preferences.tabsStartFromBottom && !isSingleHero {
                Spacer(minLength: 0)
            }
            ZStack(alignment: .topLeading) {
                // Departing closing-tab ghosts stay behind sliding siblings (zIndex 0) and shrink/fade per situation
                ForEach(groupGhosts) { ghost in
                    ClosingTabGhostCardView(
                        targetScale: ghost.wasLastTab ? (ghost.collapsedRow ? 0.80 : 0.84) : 0.78,
                        duration: ghost.wasLastTab ? (ghost.collapsedRow ? 0.24 : 0.28) : 0.21
                    ) {
                        safariTabCardVisual(
                            tab: ghost.tab,
                            cardHeight: ghost.cardHeight,
                            isHeroSingle: ghost.isHeroSingle,
                            isLiftedOverlay: false
                        )
                        .frame(width: ghost.width, height: ghost.cellHeight, alignment: .top)
                    }
                    .padding(.leading, ghost.slotX)
                    .padding(.top, ghost.slotY)
                    .allowsHitTesting(false)
                    .zIndex(0)
                }

                // Flat ForEach keyed by tab.id preserves identity so middle-tab closes glide 2D smoothly (Left & Up-Right!)
                ForEach(Array(groupTabs.enumerated()), id: \.element.id) { idx, tab in
                    unifiedTabGridCell(
                        tab: tab,
                        idx: idx,
                        groupTabs: groupTabs,
                        groupID: groupID,
                        colCount: colCount,
                        contentW: contentW,
                        cellWidth: cellWidth,
                        gridThumbHeight: gridThumbHeight,
                        gridCellH: gridCellH,
                        heroW: heroW,
                        heroH: heroH,
                        heroCellH: heroCellH,
                        isSingleHero: isSingleHero,
                        colSpacing: colSpacing,
                        rowSpacing: rowSpacing,
                        outerGeo: outerGeo,
                        scrollProxy: scrollProxy
                    )
                }
            }
            .modifier(AnimatableGridHeightModifier(width: contentW, height: naturalGridH))
            .padding(.horizontal, 14)
        }
        .frame(minHeight: minContainerH, alignment: (model.preferences.tabsStartFromBottom && !isSingleHero) ? .bottom : .top)
    }

    private func unifiedTabGridCell(
        tab: BrowserTab,
        idx: Int,
        groupTabs: [BrowserTab],
        groupID: UUID,
        colCount: Int,
        contentW: CGFloat,
        cellWidth: CGFloat,
        gridThumbHeight: CGFloat,
        gridCellH: CGFloat,
        heroW: CGFloat,
        heroH: CGFloat,
        heroCellH: CGFloat,
        isSingleHero: Bool,
        colSpacing: CGFloat,
        rowSpacing: CGFloat,
        outerGeo: GeometryProxy,
        scrollProxy: ScrollViewProxy
    ) -> some View {
        let row = idx / colCount
        let col = idx % colCount
        let cardW = isSingleHero ? heroW : cellWidth
        let cardH = isSingleHero ? heroH : gridThumbHeight
        let cellH = isSingleHero ? heroCellH : gridCellH
        let slotX = isSingleHero ? max(0, (contentW - heroW) * 0.5) : CGFloat(col) * (cellWidth + colSpacing)
        let slotY = isSingleHero ? 16 : (8 + CGFloat(row) * (gridCellH + rowSpacing))

        return safariTabCard(
            tab: tab,
            index: idx,
            cardHeight: cardH,
            isHeroSingle: isSingleHero,
            outerGeo: outerGeo,
            scrollProxy: scrollProxy,
            groupTabs: groupTabs,
            onCloseAnimated: {
                closeTabWithSafariAnimation(
                    tab: tab,
                    index: idx,
                    groupTabs: groupTabs,
                    groupID: groupID,
                    colCount: colCount,
                    slotX: slotX,
                    slotY: slotY,
                    width: cardW,
                    cardHeight: cardH,
                    cellHeight: cellH,
                    isHeroSingle: isSingleHero
                )
            }
        )
        .frame(width: cardW, height: cellH, alignment: .top)
        .id(tab.id)
        .padding(.leading, slotX)
        .padding(.top, slotY)
        .offset(visualShiftOffset(for: idx, groupID: groupID))
        .animation(.spring(response: 0.28, dampingFraction: 0.80), value: dragTargetIndex)
        .zIndex(2)
    }

    private func closeTabWithSafariAnimation(
        tab: BrowserTab,
        index: Int,
        groupTabs: [BrowserTab],
        groupID: UUID,
        colCount: Int,
        slotX: CGFloat,
        slotY: CGFloat,
        width: CGFloat,
        cardHeight: CGFloat,
        cellHeight: CGFloat,
        isHeroSingle: Bool
    ) {
        let totalBefore = groupTabs.count
        let totalAfter = max(1, totalBefore - 1)
        let rowsBefore = max(1, (totalBefore + colCount - 1) / colCount)
        let rowsAfter = max(1, (totalAfter + colCount - 1) / colCount)
        let wasLastTab = (index == totalBefore - 1)
        let collapsedRow = (rowsAfter < rowsBefore) && (totalBefore > 1)

        let ghostID = UUID()
        let ghost = ClosingTabGhost(
            id: ghostID,
            tab: tab,
            groupID: groupID,
            slotX: slotX,
            slotY: slotY,
            width: width,
            cardHeight: cardHeight,
            cellHeight: cellHeight,
            isHeroSingle: isHeroSingle,
            wasLastTab: wasLastTab,
            collapsedRow: collapsedRow
        )

        var mountTx = Transaction()
        mountTx.disablesAnimations = true
        withTransaction(mountTx) {
            closingGhosts.append(ghost)
        }

        let reflowSpring: Animation = collapsedRow
            ? .spring(response: 0.36, dampingFraction: 0.86)
            : .spring(response: 0.32, dampingFraction: 0.84)
        withAnimation(reflowSpring) {
            model.close(tab.id)
        }

        let ghostDuration: Double = wasLastTab ? (collapsedRow ? 0.24 : 0.28) : 0.21
        DispatchQueue.main.asyncAfter(deadline: .now() + ghostDuration + 0.08) {
            closingGhosts.removeAll { $0.id == ghostID }
        }
    }

    private func closeTabByIDWithSafariAnimation(_ tabID: UUID, in groupID: UUID) {
        let groupTabs = displayedTabs(for: groupID)
        guard useGridLayout, let idx = groupTabs.firstIndex(where: { $0.id == tabID }) else {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                model.close(tabID)
            }
            return
        }
        let tab = groupTabs[idx]
        let headerTitle = model.groupHeaderTitle(for: groupID)
        let colCount = min(10, max(1, model.preferences.tabGridColumns))
        let ratio = model.preferences.tabThumbnailAspectRatio.heightRatio
        let screen = UIScreen.main.bounds
        let vp = groupViewportRects[groupID] ?? CGRect(x: 0, y: 120, width: screen.width, height: max(300, screen.height - 230))
        let contentW = max(120, vp.width - 28)
        let cellW = max(46, (contentW - CGFloat(colCount - 1) * 12) / CGFloat(colCount))
        let thumbH = min(290, max(78, cellW * ratio))
        let gridCellH = thumbH + 25
        let heroW = min(vp.width * 0.68, 285)
        let heroH = min(vp.height * 0.60, heroW * 1.38)
        let isSingleHero = (groupTabs.count == 1 && headerTitle == nil && !selectionMode)
        let row = idx / colCount
        let col = idx % colCount
        let cardW = isSingleHero ? heroW : cellW
        let cardH = isSingleHero ? heroH : thumbH
        let cellH = cardH + 25
        let slotX = isSingleHero ? max(0, (contentW - heroW) * 0.5) : CGFloat(col) * (cellW + 12)
        let slotY = isSingleHero ? 16 : (8 + CGFloat(row) * (gridCellH + 14))

        closeTabWithSafariAnimation(
            tab: tab,
            index: idx,
            groupTabs: groupTabs,
            groupID: groupID,
            colCount: colCount,
            slotX: slotX,
            slotY: slotY,
            width: cardW,
            cardHeight: cardH,
            cellHeight: cellH,
            isHeroSingle: isSingleHero
        )
    }

    private func computeNewTabSlotRect(for groupID: UUID) -> (rect: CGRect, isHero: Bool) {
        let currentTabs = displayedTabs(for: groupID)
        let headerTitle = model.groupHeaderTitle(for: groupID)
        let colCount = min(10, max(1, model.preferences.tabGridColumns))
        let ratio = model.preferences.tabThumbnailAspectRatio.heightRatio
        let screen = UIScreen.main.bounds
        let vp = groupViewportRects[groupID] ?? CGRect(x: 0, y: 120, width: screen.width, height: max(300, screen.height - 230))
        let contentW = max(120, vp.width - 28)
        let cellW = max(46, (contentW - CGFloat(colCount - 1) * 12) / CGFloat(colCount))
        let thumbH = min(290, max(78, cellW * ratio))
        let heroW = min(vp.width * 0.68, 285)
        let heroH = min(vp.height * 0.60, heroW * 1.38)

        let count = currentTabs.count
        if count == 0 && headerTitle == nil {
            return (CGRect(x: vp.midX - heroW * 0.5, y: vp.minY + 16, width: heroW, height: heroH), true)
        }

        let newCol = count % colCount
        let newRow = count / colCount
        if useGridLayout && count > 0 {
            if newCol > 0, let prev = tabFrames[currentTabs[count - 1].id], prev.width > 20 {
                // Same row, immediately right of the last card (e.g. 3->4, 5->6)
                let clampedY = min(max(vp.minY + 8, prev.minY), vp.maxY - thumbH * 0.55)
                return (CGRect(x: prev.maxX + 12, y: clampedY, width: prev.width, height: thumbH), false)
            }
            if newCol == 0, let above = tabFrames[currentTabs[max(0, count - colCount)].id], above.width > 20 {
                // First column of a brand-new row below (e.g. 4->5, 6->7)
                let rawY = above.maxY + 14
                let clampedY = min(max(vp.minY + 8, rawY), vp.maxY - thumbH * 0.58)
                return (CGRect(x: above.minX, y: clampedY, width: above.width, height: thumbH), false)
            }
        }

        let x = vp.minX + 14 + CGFloat(newCol) * (cellW + 12)
        let rawY = vp.minY + (headerTitle == nil ? 0 : 46) + CGFloat(newRow) * (thumbH + 25 + 14)
        let clampedY = min(max(vp.minY + 8, rawY), vp.maxY - thumbH * 0.58)
        return (CGRect(x: x, y: clampedY, width: cellW, height: thumbH), false)
    }

    private func visualShiftOffset(for index: Int, groupID: UUID) -> CGSize {
        guard groupID == pagedGroupID,
              draggingTabID != nil,
              let originIdx = dragOriginIndex,
              let targetIdx = dragTargetIndex,
              originIdx != targetIdx,
              index != originIdx,
              index < dragSlotFrames.count else { return .zero }

        let visualIdx: Int
        if originIdx < targetIdx && index > originIdx && index <= targetIdx {
            visualIdx = index - 1
        } else if originIdx > targetIdx && index >= targetIdx && index < originIdx {
            visualIdx = index + 1
        } else {
            return .zero
        }
        guard visualIdx >= 0 && visualIdx < dragSlotFrames.count else { return .zero }
        let from = dragSlotFrames[index]
        let to = dragSlotFrames[visualIdx]
        return CGSize(width: to.midX - from.midX, height: to.midY - from.midY)
    }

    private var windowSafeAreaInsets: UIEdgeInsets {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first(where: { $0.activationState == .foregroundActive })?.keyWindow?.safeAreaInsets
            ?? scenes.first?.keyWindow?.safeAreaInsets
            ?? UIEdgeInsets(top: 54, left: 0, bottom: 34, right: 0)
    }

    private func openContextMenu(
        for tab: BrowserTab,
        thumbRect: CGRect,
        isHero: Bool,
        startScale: CGFloat
    ) {
        contextMenuSessionID = UUID()
        contextMenuSourceRect = thumbRect
        contextMenuIsHero = isHero
        contextMenuStartScale = startScale
        contextMenuExpanded = false
        contextMenuTab = tab
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        DispatchQueue.main.async {
            withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                contextMenuExpanded = true
            }
        }
    }

    private func dismissContextMenu(afterDismiss: (() -> Void)? = nil) {
        guard contextMenuTab != nil else { return }
        let token = contextMenuSessionID
        contextMenuStartScale = 1.0
        withAnimation(.spring(response: 0.23, dampingFraction: 0.86)) {
            contextMenuExpanded = false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.21) {
            guard contextMenuSessionID == token else { return }
            contextMenuTab = nil
            afterDismiss?()
        }
    }

    private func safariTabContextOverlay(for targetTab: BrowserTab) -> some View {
        let trimmedURL = targetTab.url.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasWebURL = !trimmedURL.isEmpty && trimmedURL != "about:blank"
        let estimatedRows: CGFloat = 4 + (hasWebURL ? 1 : 0) + ((hasWebURL || targetTab.isPinned) ? 1 : 0)
        let estimatedMenuH: CGFloat = estimatedRows * 44 + 24
        let menuWidth: CGFloat = 244
        let menuGap: CGFloat = 12
        let safe = windowSafeAreaInsets

        return GeometryReader { overlayGeo in
            let origin = overlayGeo.frame(in: .global).origin
            let screenW = overlayGeo.size.width
            let screenH = overlayGeo.size.height
            let topBound = max(54, safe.top + 12)
            let bottomBound = screenH - max(22, safe.bottom + 14)

            let rawLocalRect: CGRect = {
                if contextMenuSourceRect.width > 20 && contextMenuSourceRect.height > 20 {
                    return CGRect(
                        x: contextMenuSourceRect.minX - origin.x,
                        y: contextMenuSourceRect.minY - origin.y,
                        width: contextMenuSourceRect.width,
                        height: contextMenuSourceRect.height
                    )
                }
                let fallbackW = min(210, screenW * 0.54)
                let fallbackH = min(230, fallbackW * 1.18)
                return CGRect(
                    x: (screenW - fallbackW) * 0.5,
                    y: max(topBound + 24, (screenH - fallbackH - menuGap - estimatedMenuH) * 0.45),
                    width: fallbackW,
                    height: fallbackH
                )
            }()

            let maxAllowedPreviewH = max(130, (bottomBound - topBound) - menuGap - estimatedMenuH)
            let baseScale: CGFloat = contextMenuIsHero ? 0.90 : 1.07
            let targetScale = max(0.62, min(baseScale, maxAllowedPreviewH / max(1, rawLocalRect.height)))
            let scaledW = rawLocalRect.width * targetScale
            let scaledH = rawLocalRect.height * targetScale

            let clampedCenterX = min(max(rawLocalRect.midX, 12 + scaledW * 0.5), screenW - 12 - scaledW * 0.5)
            let minCenterY = topBound + scaledH * 0.5
            let maxCenterY = max(minCenterY, bottomBound - estimatedMenuH - menuGap - scaledH * 0.5)
            let clampedCenterY = max(minCenterY, min(rawLocalRect.midY, maxCenterY))

            let scaledLeft = clampedCenterX - scaledW * 0.5
            let scaledRight = clampedCenterX + scaledW * 0.5
            let scaledBottom = clampedCenterY + scaledH * 0.5

            let isLeftColumn = rawLocalRect.midX < screenW * 0.45
            let isRightColumn = rawLocalRect.midX > screenW * 0.55

            let menuLeft: CGFloat = {
                if isLeftColumn {
                    return min(max(14, scaledLeft), screenW - 14 - menuWidth)
                } else if isRightColumn {
                    return max(14, min(screenW - 14 - menuWidth, scaledRight - menuWidth))
                } else {
                    return max(14, min(screenW - 14 - menuWidth, clampedCenterX - menuWidth * 0.5))
                }
            }()
            let menuTop = min(scaledBottom + menuGap, max(topBound + 40, bottomBound - estimatedMenuH))
            let menuAnchor: UnitPoint = isLeftColumn ? .topLeading : (isRightColumn ? .topTrailing : .top)

            ZStack(alignment: .topLeading) {
                // Full-screen smooth dim backdrop behind lifted card + menu (exact Safari scrim!)
                Color.black.opacity(contextMenuExpanded ? 0.48 : 0.0)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        dismissContextMenu()
                    }

                // In-Place Lifted Tab Thumbnail Preview (exact card shape, scales cleanly above dimmed backdrop!)
                safariTabThumbnailView(
                    tab: targetTab,
                    cardHeight: rawLocalRect.height,
                    isHeroSingle: contextMenuIsHero,
                    isLiftedOverlay: true,
                    showSelectionBadge: false
                )
                .frame(width: rawLocalRect.width, height: rawLocalRect.height)
                .scaleEffect(contextMenuExpanded ? targetScale : contextMenuStartScale)
                .position(
                    x: contextMenuExpanded ? clampedCenterX : rawLocalRect.midX,
                    y: contextMenuExpanded ? clampedCenterY : rawLocalRect.midY
                )
                .onTapGesture {
                    let thumbRect = contextMenuSourceRect
                    let isHero = contextMenuIsHero
                    dismissContextMenu {
                        onSelectTabWithHero(targetTab.id, thumbRect, isHero)
                    }
                }

                // Anchored Liquid Glass Context Menu directly beneath the lifted card!
                LiquidGlassTabCardContextPopover(
                    tab: targetTab,
                    onDismiss: {
                        dismissContextMenu()
                    },
                    onCopyLink: {
                        UIPasteboard.general.string = targetTab.url
                        model.status = "링크를 복사했습니다."
                    },
                    onTogglePin: {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                            model.togglePinTab(targetTab.id)
                        }
                    },
                    onDuplicate: {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                            model.duplicateTab(targetTab.id)
                        }
                    },
                    onSelectTab: {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                            selectionMode = true
                            selectedTabIDs.insert(targetTab.id)
                        }
                    },
                    onMoveTab: {
                        batchMoveIDs = [targetTab.id]
                        showingBatchMove = true
                    },
                    onCloseTab: {
                        closeTabByIDWithSafariAnimation(targetTab.id, in: pagedGroupID)
                    }
                )
                .scaleEffect(contextMenuExpanded ? 1.0 : 0.28, anchor: menuAnchor)
                .blur(radius: contextMenuExpanded ? 0 : 6)
                .opacity(contextMenuExpanded ? 1.0 : 0.0)
                .offset(x: menuLeft, y: menuTop)
            }
        }
        .ignoresSafeArea()
    }

    // Pure thumbnail rounded card body shared by grid slot, floating drag overlay, and in-place context menu preview
    private func safariTabThumbnailView(
        tab: BrowserTab,
        cardHeight: CGFloat,
        isHeroSingle: Bool,
        isLiftedOverlay: Bool,
        showSelectionBadge: Bool = true
    ) -> some View {
        let isActive = tab.id == model.activeID
        let isSelected = selectedTabIDs.contains(tab.id)
        let groupProfileID = model.groups.first(where: { $0.id == tab.groupID })?.profileID ?? tab.profileID
        let profileColor = Color(hex: model.profiles.first(where: { $0.id == groupProfileID })?.colorHex ?? model.activeProfile.colorHex)

        return ZStack(alignment: .topTrailing) {
            Group {
                if let snap = model.tabSnapshots[tab.id] {
                    TopAlignedFillImage(image: snap)
                        .frame(maxWidth: .infinity)
                        .frame(height: cardHeight)
                } else {
                    ZStack {
                        Color(red: 0.08, green: 0.09, blue: 0.11)
                        Image(systemName: tab.url == "about:blank" ? "sparkles" : "safari")
                            .font(.system(size: isHeroSingle ? 40 : 28))
                            .foregroundStyle(.white.opacity(0.22))
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: cardHeight)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: isHeroSingle ? 22 : 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: isHeroSingle ? 22 : 18, style: .continuous)
                    .strokeBorder(
                        isLiftedOverlay
                            ? Color.white.opacity(0.32)
                            : (selectionMode && isSelected)
                                ? Color(red: 0.20, green: 0.56, blue: 1.0)
                                : (isActive ? profileColor : Color.white.opacity(0.14)),
                        lineWidth: (isActive && !isLiftedOverlay && !(selectionMode && isSelected))
                            ? 2.6
                            : ((isLiftedOverlay || (selectionMode && isSelected)) ? 1.8 : 0.9)
                    )
            )
            .shadow(
                color: isLiftedOverlay
                    ? .black.opacity(0.56)
                    : (isActive ? profileColor.opacity(0.36) : .black.opacity(0.40)),
                radius: isLiftedOverlay ? 28 : (isHeroSingle ? 18 : 10),
                y: isLiftedOverlay ? 14 : 6
            )

            // Pinned Badge Top-Left
            if tab.isPinned {
                HStack {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(5)
                        .background(Color.blue.opacity(0.85), in: Circle())
                        .padding(8)
                    Spacer()
                }
            }

            // Selection Checkmark at Top-Right (Close × button is layered ABOVE TabCardGestureOverlay in safariTabCard!)
            if showSelectionBadge && selectionMode {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 22))
                    .foregroundStyle(isSelected ? Color(red: 0.20, green: 0.56, blue: 1.0) : .white.opacity(0.75))
                    .padding(8)
            }
        }
    }

    // Pure visual body shared by grid card and lifted floating drag overlay
    private func safariTabCardVisual(
        tab: BrowserTab,
        cardHeight: CGFloat,
        isHeroSingle: Bool,
        isLiftedOverlay: Bool,
        hideThumbnail: Bool = false
    ) -> some View {
        let host = URL(string: tab.url)?.host?.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        let cardLabel = tab.title.isEmpty || tab.title == "새 탭" ? (host ?? "새 탭") : tab.title

        return VStack(spacing: 7) {
            safariTabThumbnailView(
                tab: tab,
                cardHeight: cardHeight,
                isHeroSingle: isHeroSingle,
                isLiftedOverlay: isLiftedOverlay
            )
            .opacity(hideThumbnail ? 0.0 : 1.0)

            // Icon + Title cleanly BELOW the Card (Exact Video Frames 00:01 & 00:16-00:20!)
            HStack(spacing: 5) {
                if isHeroSingle { Spacer(minLength: 0) }
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.16))
                        .frame(width: 15, height: 15)
                    Image(systemName: tab.isPrivate ? "hand.raised.fill" : "globe")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                }
                Text(cardLabel)
                    .font(.system(size: isHeroSingle ? 13 : 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                if isHeroSingle { Spacer(minLength: 0) }
            }
            .frame(height: 18)
            .padding(.horizontal, 4)
        }
    }

    // Exact Video Frames 00:01 & 00:16-00:20 Tab Card
    // Native UIKit LongPress -> in-place Safari Context Menu (auto-peek on motionless hold OR instant on release) + 120fps drag reorder!
    private func safariTabCard(
        tab: BrowserTab,
        index: Int,
        cardHeight: CGFloat,
        isHeroSingle: Bool,
        outerGeo: GeometryProxy,
        scrollProxy: ScrollViewProxy,
        groupTabs: [BrowserTab],
        onCloseAnimated: (() -> Void)? = nil
    ) -> some View {
        let isDraggingThis = draggingTabID == tab.id
        let isContextMenuThis = contextMenuTab?.id == tab.id
        let isHeroHiddenThis = hiddenHeroTabID == tab.id

        return safariTabCardVisual(
            tab: tab,
            cardHeight: cardHeight,
            isHeroSingle: isHeroSingle,
            isLiftedOverlay: false,
            hideThumbnail: isContextMenuThis || isHeroHiddenThis
        )
        .opacity((isDraggingThis || (isHeroHiddenThis && isExpandingToWeb)) ? 0.0 : 1.0)
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: TabCardFramePreferenceKey.self,
                    value: [tab.id: geo.frame(in: .global)]
                )
            }
        )
        .overlay(
            TabCardGestureOverlay(
                isLongPressEnabled: !selectionMode && contextMenuTab == nil && !isSettlingDrop,
                excludeTopRightCloseSize: (!selectionMode && !isHeroSingle && !isDraggingThis && !isContextMenuThis && !isHeroHiddenThis) ? 38 : 0,
                onTap: {
                    guard draggingTabID == nil && contextMenuTab == nil else { return }
                    if selectionMode {
                        if !selectedTabIDs.insert(tab.id).inserted {
                            selectedTabIDs.remove(tab.id)
                        }
                    } else {
                        let sourceThumbRect = tabFrames[tab.id].map {
                            CGRect(x: $0.minX, y: $0.minY, width: $0.width, height: cardHeight)
                        } ?? model.tabCardThumbRects[tab.id]
                        onSelectTabWithHero(tab.id, sourceThumbRect, isHeroSingle)
                    }
                },
                onLongPressBegan: { screenPt in
                    guard !selectionMode && contextMenuTab == nil && !isSettlingDrop else { return }
                    guard draggingTabID == nil || draggingTabID == tab.id else { return }
                    let fallbackFrame = CGRect(
                        x: UIScreen.main.bounds.midX - 80,
                        y: UIScreen.main.bounds.midY - cardHeight * 0.5,
                        width: 160,
                        height: cardHeight + 24
                    )
                    let frame = tabFrames[tab.id] ?? fallbackFrame
                    let center = CGPoint(x: frame.midX, y: frame.midY)
                    dragSessionID = UUID()
                    dragCardWidth = frame.width
                    dragCardThumbHeight = cardHeight
                    dragCardIsHero = isHeroSingle
                    dragOriginCenter = center
                    dragCardGlobalCenter = center
                    dragCardScale = 1.0
                    dragFirstLocation = screenPt
                    dragMovedBeyondThreshold = false
                    dragOriginIndex = index
                    dragTargetIndex = index
                    dragSlotFrames = groupTabs.map { tabFrames[$0.id] ?? .zero }
                    draggingTabID = tab.id
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    withAnimation(.spring(response: 0.16, dampingFraction: 0.80)) {
                        dragCardScale = 1.06
                    }
                },
                onLongPressChanged: { screenPt in
                    guard draggingTabID == tab.id && !isSettlingDrop else { return }
                    if dragFirstLocation == nil {
                        dragFirstLocation = screenPt
                    }
                    guard let firstLoc = dragFirstLocation else { return }
                    let dx = screenPt.x - firstLoc.x
                    let dy = screenPt.y - firstLoc.y
                    if !dragMovedBeyondThreshold {
                        guard hypot(dx, dy) > 16 else { return }
                        dragMovedBeyondThreshold = true
                    }
                    let nextCenter = CGPoint(
                        x: dragOriginCenter.x + dx,
                        y: dragOriginCenter.y + dy
                    )
                    dragCardGlobalCenter = nextCenter

                    if !isHeroSingle && !searchMode {
                        for candidateIdx in dragSlotFrames.indices {
                            guard candidateIdx < groupTabs.count,
                                  groupTabs[candidateIdx].isPinned == tab.isPinned else { continue }
                            let slotRect = dragSlotFrames[candidateIdx]
                            guard slotRect.width > 10 && slotRect.height > 10 else { continue }
                            if slotRect.insetBy(dx: 14, dy: 14).contains(nextCenter) {
                                if dragTargetIndex != candidateIdx {
                                    dragTargetIndex = candidateIdx
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                }
                                break
                            }
                        }
                    }
                },
                onLongPressEnded: {
                    guard draggingTabID == tab.id else { return }
                    finalizeActiveTabDrag(in: groupTabs)
                },
                onLongPressCancelled: {
                    guard draggingTabID == tab.id && !isSettlingDrop else { return }
                    draggingTabID = nil
                    dragCardScale = 1.0
                    dragFirstLocation = nil
                    dragMovedBeyondThreshold = false
                    dragOriginIndex = nil
                    dragTargetIndex = nil
                    dragSlotFrames = []
                }
            )
        )
        .overlay(alignment: .topTrailing) {
            if !selectionMode && !isHeroSingle && !isDraggingThis && !isContextMenuThis && !isHeroHiddenThis {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    if let onCloseAnimated {
                        onCloseAnimated()
                    } else {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                            model.close(tab.id)
                        }
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.92))
                        .frame(width: 24, height: 24)
                        .background(Color.black.opacity(0.58), in: Circle())
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.20), lineWidth: 0.6))
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(LiquidGlassPressStyle())
                .padding(2)
            }
        }
    }

    private func finalizeActiveTabDrag(in groupTabs: [BrowserTab]) {
        guard let dragID = draggingTabID, !isSettlingDrop else { return }
        let liftedTab = groupTabs.first(where: { $0.id == dragID }) ?? model.tabs.first(where: { $0.id == dragID })
        let wasDragged = dragMovedBeyondThreshold
        let originIdx = dragOriginIndex
        let targetIdx = dragTargetIndex
        let slots = dragSlotFrames
        let savedThumbHeight = dragCardThumbHeight
        let savedWidth = dragCardWidth
        let savedIsHero = dragCardIsHero
        let savedScale = dragCardScale

        dragFirstLocation = nil
        dragMovedBeyondThreshold = false

        if !wasDragged, let liftedTab {
            // Quick hold & release WITHOUT moving -> INSTANTLY open in-place Safari lifted thumbnail + anchored context menu!
            let frame = tabFrames[liftedTab.id] ?? CGRect(
                x: dragOriginCenter.x - savedWidth * 0.5,
                y: dragOriginCenter.y - (savedThumbHeight + 22) * 0.5,
                width: savedWidth,
                height: savedThumbHeight + 22
            )
            let thumbRect = CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: savedThumbHeight)
            draggingTabID = nil
            dragCardScale = 1.0
            dragOriginIndex = nil
            dragTargetIndex = nil
            dragSlotFrames = []
            openContextMenu(for: liftedTab, thumbRect: thumbRect, isHero: savedIsHero, startScale: max(1.02, savedScale))
            return
        }

        // Dragged -> smoothly glide floating card into destination slot and commit order seamlessly!
        isSettlingDrop = true
        let token = dragSessionID
        let destIdx = targetIdx ?? originIdx
        let destRect = destIdx.flatMap { $0 < slots.count ? slots[$0] : nil }
        withAnimation(.spring(response: 0.20, dampingFraction: 0.86)) {
            if let destRect, destRect.width > 10 {
                dragCardGlobalCenter = CGPoint(x: destRect.midX, y: destRect.midY)
            }
            dragCardScale = 1.0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.19) {
            guard dragSessionID == token && draggingTabID == dragID else { return }
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                if let o = originIdx, let t = targetIdx, o != t, t >= 0, t < groupTabs.count {
                    model.moveVisibleTab(fromID: dragID, toID: groupTabs[t].id)
                }
                draggingTabID = nil
                dragOriginIndex = nil
                dragTargetIndex = nil
                dragSlotFrames = []
                isSettlingDrop = false
            }
        }
    }

    private func liquidGlassListRow(tab: BrowserTab) -> some View {
        let isActive = tab.id == model.activeID
        let isSelected = selectedTabIDs.contains(tab.id)
        return HStack(spacing: 12) {
            if selectionMode {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color(red: 0.20, green: 0.56, blue: 1.0) : .white.opacity(0.6))
            } else if tab.isPinned {
                Image(systemName: "pin.fill").font(.caption).foregroundStyle(.blue)
            } else {
                Circle()
                    .fill(isActive ? Color(red: 0.35, green: 0.65, blue: 1.0) : Color.white.opacity(0.35))
                    .frame(width: 8, height: 8)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(tab.title).font(.subheadline.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
                Text(tab.url).font(.caption2).foregroundStyle(.white.opacity(0.62)).lineLimit(1)
            }
            Spacer()
            if !selectionMode {
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) { model.duplicateTab(tab.id) }
                } label: { Image(systemName: "plus.square.on.square").foregroundStyle(.white.opacity(0.75)) }
                .buttonStyle(LiquidGlassPressStyle())
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) { model.close(tab.id) }
                } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.white.opacity(0.65)) }
                .buttonStyle(LiquidGlassPressStyle())
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            LiquidGlassShapeBackground(shape: RoundedRectangle(cornerRadius: 16, style: .continuous), tintOpacity: 0.40, rimOpacity: 0.24, shadowRadius: 6)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            if selectionMode {
                if !selectedTabIDs.insert(tab.id).inserted { selectedTabIDs.remove(tab.id) }
            } else {
                onSelectTabWithHero(tab.id, nil, false)
            }
        }
        .onLongPressGesture(minimumDuration: 0.20) {
            guard !selectionMode else { return }
            openContextMenu(for: tab, thumbRect: .zero, isHero: false, startScale: 0.96)
        }
    }

    // Exact Video Frames 00:01 & 00:15-00:21 Bottom Bar:
    // [ (＋) Glass Circle ]  [ Liquid Glass Group Carousel Pill with Sliding Active Capsule & Soft Edge Fade ]  [ (✓) Blue Circle ]
    private var liquidGlassBottomCarouselBar: some View {
        HStack(spacing: 10) {
            if selectionMode {
                LiquidGlassCircleButton(systemImage: "folder.badge.gearshape", size: 48, iconSize: 18) {
                    guard !selectedTabIDs.isEmpty else { return }
                    batchMoveIDs = selectedTabIDs
                    showingBatchMove = true
                }
                .opacity(selectedTabIDs.isEmpty ? 0.45 : 1)
            } else {
                LiquidGlassCircleButton(systemImage: "plus", size: 48, iconSize: 20) {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    let originRect = overviewPlusButtonRect.width > 10
                        ? overviewPlusButtonRect
                        : computeNewTabSlotRect(for: pagedGroupID).rect
                    onNewTabWithHero(originRect, false)
                }
                .background {
                    GeometryReader { g in
                        Color.clear
                            .onAppear { overviewPlusButtonRect = g.frame(in: .global) }
                            .onChange(of: g.frame(in: .global)) { rect in
                                if rect.width > 10 && rect.height > 10 {
                                    overviewPlusButtonRect = rect
                                }
                            }
                    }
                }
            }

            // Center Liquid Glass Group Carousel Pill with Soft Edge Fade Mask!
            if selectionMode {
                Text("\(selectedTabIDs.count)개 선택됨")
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(LiquidGlassShapeBackground(shape: Capsule(), tintOpacity: 0.38, rimOpacity: 0.34, shadowRadius: 12))
            } else {
                ScrollViewReader { stripProxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(model.workspaceGroupIDs, id: \.self) { groupID in
                                let isCurrent = pagedGroupID == groupID
                                Button {
                                    guard !pillDidDrag else { return }
                                    if isCurrent {
                                        showingGroupManager = true
                                    } else {
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                                            pagedGroupID = groupID
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 5) {
                                        if groupID == BrowserModel.privateGroupID {
                                            Image(systemName: "lock.fill")
                                                .font(.system(size: 12, weight: .semibold))
                                                .foregroundStyle(isCurrent ? .white : Color(hex: "#C4B2FF"))
                                        } else if model.isLocalDefaultGroup(groupID) {
                                            Image(systemName: BrowserModel.localDeviceSymbol)
                                                .font(.system(size: 12, weight: .semibold))
                                                .foregroundStyle(isCurrent ? .white : Color(hex: "#7AD7F0"))
                                        }
                                        Text(model.groupDisplayName(for: groupID))
                                            .font(.system(size: 14, weight: isCurrent ? .semibold : .medium))
                                            .foregroundStyle(isCurrent ? .white : .white.opacity(0.60))
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 14)
                                    .frame(height: 36)
                                        .background {
                                            if isCurrent {
                                                Capsule()
                                                    .fill(Color.white.opacity(0.22))
                                                    .overlay(
                                                        Capsule()
                                                            .strokeBorder(Color.white.opacity(0.32), lineWidth: 0.8)
                                                    )
                                                    .matchedGeometryEffect(id: "activeGroupCapsule", in: pillNamespace)
                                            }
                                        }
                                }
                                .buttonStyle(.plain)
                                .id(groupID)
                            }
                        }
                        .padding(.horizontal, 26)
                        .frame(minHeight: 46)
                        .offset(x: pillDragVisualOffset)
                    }
                    .scrollDisabled(true)
                    .onAppear {
                        DispatchQueue.main.async {
                            stripProxy.scrollTo(pagedGroupID, anchor: .center)
                        }
                    }
                    .onChange(of: pagedGroupID) { target in
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                            stripProxy.scrollTo(target, anchor: .center)
                        }
                    }
                }
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .black, location: 0.12),
                            .init(color: .black, location: 0.88),
                            .init(color: .clear, location: 1.0)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .frame(height: 46)
                .background(
                    LiquidGlassShapeBackground(shape: Capsule(), tintOpacity: 0.36, rimOpacity: 0.34, specularOpacity: 0.22, shadowRadius: 12)
                )
                .clipShape(Capsule())
                .contentShape(Capsule())
                .simultaneousGesture(
                    DragGesture(minimumDistance: 12)
                        .onChanged { value in
                            let ids = model.workspaceGroupIDs
                            guard ids.count > 1 else { return }
                            guard abs(value.translation.width) > abs(value.translation.height) * 0.75 else { return }
                            pillDidDrag = true
                            if pillDragStartIndex == nil {
                                let start = ids.firstIndex(of: pagedGroupID) ?? 0
                                pillDragStartIndex = start
                                pillDragLastSteppedIndex = start
                            }
                            guard let startIdx = pillDragStartIndex else { return }
                            let stepWidth: CGFloat = 68
                            let rawSteps = Int((-value.translation.width / stepWidth).rounded(.towardZero))
                            let targetIdx = min(ids.count - 1, max(0, startIdx + rawSteps))
                            let remainder = value.translation.width + CGFloat(targetIdx - startIdx) * stepWidth
                            pillDragVisualOffset = max(-22, min(22, remainder * 0.35))

                            if targetIdx != pillDragLastSteppedIndex {
                                pillDragLastSteppedIndex = targetIdx
                                UISelectionFeedbackGenerator().selectionChanged()
                                withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                                    pagedGroupID = ids[targetIdx]
                                }
                            }
                        }
                        .onEnded { value in
                            let ids = model.workspaceGroupIDs
                            if ids.count > 1, let startIdx = pillDragStartIndex, pillDragLastSteppedIndex == startIdx {
                                let effectiveDX = abs(value.predictedEndTranslation.width) > abs(value.translation.width)
                                    ? value.predictedEndTranslation.width
                                    : value.translation.width
                                if effectiveDX < -24 && startIdx + 1 < ids.count {
                                    UISelectionFeedbackGenerator().selectionChanged()
                                    withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                                        pagedGroupID = ids[startIdx + 1]
                                    }
                                } else if effectiveDX > 24 && startIdx - 1 >= 0 {
                                    UISelectionFeedbackGenerator().selectionChanged()
                                    withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                                        pagedGroupID = ids[startIdx - 1]
                                    }
                                }
                            }
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                                pillDragVisualOffset = 0
                            }
                            pillDragStartIndex = nil
                            pillDragLastSteppedIndex = nil
                            DispatchQueue.main.async {
                                pillDidDrag = false
                            }
                        }
                )
            }

            // Vibrant iOS 26 Safari Blue Checkmark Circle (✓)
            LiquidGlassCircleButton(
                systemImage: "checkmark",
                size: 48,
                iconSize: 18,
                tint: Color(red: 0.08, green: 0.48, blue: 1.0)
            ) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                if selectionMode {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                        selectionMode = false
                        selectedTabIDs.removeAll()
                    }
                } else {
                    onDismiss()
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }
}

// MARK: - Hierarchical Bookmarks Sheet (Android BookmarksDialog.kt + BookmarkEditDialog.kt Parity!)

struct BookmarksSheet: View {
    @EnvironmentObject private var model: BrowserModel
    @Environment(\.dismiss) private var dismiss
    @State private var currentFolderID: String? = nil
    @State private var search = ""
    @State private var showAddFolder = false
    @State private var newFolderName = ""
    @State private var editingBookmark: BrowserBookmark? = nil
    @State private var editTitle = ""
    @State private var editURL = ""
    @State private var showAddBookmark = false

    private var currentFolderName: String {
        guard let id = currentFolderID,
              let folder = model.bookmarkFolders.first(where: { $0.id == id }) else {
            return "북마크"
        }
        return folder.name
    }

    private var childFolders: [BookmarkFolder] {
        guard search.isEmpty else { return [] }
        return model.bookmarkFolders.filter { $0.parentID == currentFolderID }
    }

    private var visibleBookmarks: [BrowserBookmark] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        if !q.isEmpty {
            return model.bookmarks.filter { $0.title.lowercased().contains(q) || $0.url.lowercased().contains(q) }
        }
        return model.bookmarks.filter { $0.folderID == currentFolderID }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    if currentFolderID != nil {
                        Button {
                            currentFolderID = model.bookmarkFolders.first(where: { $0.id == currentFolderID })?.parentID
                        } label: {
                            Label("상위 폴더", systemImage: "chevron.left")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color(red: 0.17, green: 0.17, blue: 0.20), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    Button {
                        newFolderName = ""
                        showAddFolder = true
                    } label: {
                        Label("새 폴더", systemImage: "folder.badge.plus")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(Color(red: 0.16, green: 0.16, blue: 0.19), in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)

                    Button {
                        editTitle = model.activeTab?.title ?? ""
                        editURL = model.currentURL == "about:blank" ? "" : model.currentURL
                        showAddBookmark = true
                    } label: {
                        Label("현재 페이지 북마크", systemImage: "star.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.blue)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(Color(red: 0.16, green: 0.16, blue: 0.19), in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                List {
                    ForEach(childFolders) { folder in
                        Button {
                            currentFolderID = folder.id
                        } label: {
                            HStack {
                                Image(systemName: "folder.fill").foregroundStyle(.blue)
                                Text(folder.name).font(.subheadline.weight(.semibold))
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions {
                            Button("삭제", role: .destructive) {
                                model.bookmarkFolders.removeAll { $0.id == folder.id }
                                for i in model.bookmarks.indices where model.bookmarks[i].folderID == folder.id {
                                    model.bookmarks[i].folderID = folder.parentID
                                }
                                model.persist()
                            }
                        }
                    }

                    ForEach(visibleBookmarks) { item in
                        Button {
                            model.open(item.url)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                                Text(item.url).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .contextMenu {
                            Button {
                                editingBookmark = item
                                editTitle = item.title
                                editURL = item.url
                            } label: { Label("편집", systemImage: "pencil") }
                            Button(role: .destructive) {
                                model.bookmarks.removeAll { $0.id == item.id }
                                model.persist()
                            } label: { Label("삭제", systemImage: "trash") }
                        }
                        .swipeActions {
                            Button("삭제", role: .destructive) {
                                model.bookmarks.removeAll { $0.id == item.id }
                                model.persist()
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
            .searchable(text: $search, prompt: "북마크 검색")
            .navigationTitle(currentFolderName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("완료") { dismiss() } }
            }
            .alert("새 북마크 폴더", isPresented: $showAddFolder) {
                TextField("폴더 이름", text: $newFolderName)
                Button("만들기") {
                    let trimmed = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    model.bookmarkFolders.append(BookmarkFolder(name: trimmed, parentID: currentFolderID))
                    model.persist()
                }
                Button("취소", role: .cancel) {}
            }
            .alert("북마크 추가", isPresented: $showAddBookmark) {
                TextField("제목", text: $editTitle)
                TextField("URL", text: $editURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("추가") {
                    guard !editURL.isEmpty else { return }
                    let u = editURL.contains("://") ? editURL : "https://" + editURL
                    model.bookmarks.append(BrowserBookmark(title: editTitle.isEmpty ? u : editTitle, url: u, folderID: currentFolderID))
                    model.persist()
                }
                Button("취소", role: .cancel) {}
            }
            .alert("북마크 편집", isPresented: Binding(get: { editingBookmark != nil }, set: { if !$0 { editingBookmark = nil } })) {
                TextField("제목", text: $editTitle)
                TextField("URL", text: $editURL)
                Button("저장") {
                    if let target = editingBookmark, let idx = model.bookmarks.firstIndex(where: { $0.id == target.id }) {
                        model.bookmarks[idx].title = editTitle.isEmpty ? editURL : editTitle
                        model.bookmarks[idx].url = editURL.contains("://") ? editURL : "https://" + editURL
                        model.persist()
                    }
                    editingBookmark = nil
                }
                Button("취소", role: .cancel) { editingBookmark = nil }
            }
        }
    }
}

// MARK: - Date-Grouped History Sheet (Android HistoryDialog.kt Parity!)

struct HistorySheet: View {
    @EnvironmentObject private var model: BrowserModel
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var confirmClear = false

    private var filtered: [HistoryEntry] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return model.history }
        return model.history.filter { $0.title.lowercased().contains(q) || $0.url.lowercased().contains(q) }
    }

    private func groupedHistory() -> [(title: String, items: [HistoryEntry])] {
        let cal = Calendar.current
        let now = Date()
        var today: [HistoryEntry] = []
        var yesterday: [HistoryEntry] = []
        var thisWeek: [HistoryEntry] = []
        var older: [HistoryEntry] = []
        for entry in filtered {
            let d = Date(timeIntervalSince1970: Double(entry.visitedAtEpochMs) / 1000.0)
            if cal.isDateInToday(d) { today.append(entry) }
            else if cal.isDateInYesterday(d) { yesterday.append(entry) }
            else if let days = cal.dateComponents([.day], from: d, to: now).day, days <= 7 { thisWeek.append(entry) }
            else { older.append(entry) }
        }
        var result: [(String, [HistoryEntry])] = []
        if !today.isEmpty { result.append(("오늘", today)) }
        if !yesterday.isEmpty { result.append(("어제", yesterday)) }
        if !thisWeek.isEmpty { result.append(("이번 주", thisWeek)) }
        if !older.isEmpty { result.append(("이전 기록", older)) }
        return result
    }

    var body: some View {
        NavigationStack {
            List {
                let groups = groupedHistory()
                if groups.isEmpty {
                    Text("방문 기록이 없습니다.").foregroundStyle(.secondary)
                } else {
                    ForEach(groups, id: \.title) { section in
                        Section(section.title) {
                            ForEach(section.items) { item in
                                Button {
                                    model.open(item.url)
                                    dismiss()
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                                            Text(item.url).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                        Spacer()
                                        Text(Date(timeIntervalSince1970: Double(item.visitedAtEpochMs) / 1000.0), format: .dateTime.hour().minute())
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .swipeActions {
                                    Button("삭제", role: .destructive) {
                                        model.history.removeAll { $0.id == item.id }
                                        model.persist()
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .searchable(text: $search, prompt: "방문 기록 검색")
            .navigationTitle("방문 기록")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("전체 삭제", role: .destructive) { confirmClear = true }
                        .disabled(model.history.isEmpty)
                }
                ToolbarItem(placement: .confirmationAction) { Button("완료") { dismiss() } }
            }
            .confirmationDialog("모든 방문 기록을 삭제할까요?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("모두 삭제", role: .destructive) {
                    model.history.removeAll()
                    model.persist()
                }
                Button("취소", role: .cancel) {}
            }
        }
    }
}

// MARK: - Download Confirmation Sheet (Android DownloadConfirmationDialog.kt Parity!)

struct DownloadConfirmationSheet: View {
    let prompt: PendingDownloadPrompt
    @ObservedObject var model: BrowserModel
    @ObservedObject var shelf: ShelfModel = .shared
    @State private var fileName: String = ""
    @State private var selectedFolder: String = ""
    @State private var showNewFolder = false
    @State private var newFolderName = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("파일 정보") {
                    TextField("파일 이름", text: $fileName)
                        .autocorrectionDisabled()
                    LabeledContent("유형") { Text(prompt.mimeType).font(.caption).foregroundStyle(.secondary) }
                }

                if prompt.isImage {
                    Section("책장에 바로 저장 (이미지)") {
                        Picker("대상 책장 폴더", selection: $selectedFolder) {
                            ForEach(shelf.allDisplayFolders, id: \.self) { folder in
                                Text(folder).tag(folder)
                            }
                        }
                        Button {
                            newFolderName = ""
                            showNewFolder = true
                        } label: {
                            Label("새 책장 폴더 추가", systemImage: "folder.badge.plus")
                        }
                        Button {
                            let target = selectedFolder.isEmpty ? shelf.activeFolder : selectedFolder
                            model.commitPendingDownload(fileName: fileName, saveToBookshelfFolder: target)
                        } label: {
                            Label("책장에 바로 저장", systemImage: "books.vertical.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }

                Section {
                    Button {
                        model.commitPendingDownload(fileName: fileName, saveToBookshelfFolder: nil)
                    } label: {
                        Label("다운로드 폴더에 저장", systemImage: "arrow.down.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .navigationTitle("파일 다운로드")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                fileName = prompt.suggestedFilename
                selectedFolder = shelf.activeFolder
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("취소") { model.cancelPendingDownload() }
                }
            }
            .alert("새 책장 폴더", isPresented: $showNewFolder) {
                TextField("폴더 이름", text: $newFolderName)
                Button("만들기") {
                    if let created = shelf.addFolder(newFolderName, select: false) {
                        selectedFolder = created
                    }
                }
                Button("취소", role: .cancel) {}
            }
        }
        .presentationDetents([.medium, .large])
    }
}

struct DownloadsSheet: View {
    @EnvironmentObject private var model: BrowserModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if model.downloads.isEmpty {
                    Text("다운로드한 파일이 없습니다.").font(.subheadline).foregroundStyle(.secondary)
                } else {
                    ForEach(model.downloads, id: \.self) { file in
                        HStack {
                            Image(systemName: "doc.fill").foregroundStyle(.blue)
                            Text(file.lastPathComponent).lineLimit(1)
                            Spacer()
                            ShareLink(item: file) { Image(systemName: "square.and.arrow.up") }
                        }
                        .swipeActions {
                            Button("삭제", role: .destructive) {
                                try? FileManager.default.removeItem(at: file)
                                model.refreshDownloadsList()
                            }
                        }
                    }
                }
            }
            .navigationTitle("다운로드")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { model.refreshDownloadsList() }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("완료") { dismiss() } }
            }
        }
    }
}

// MARK: - Profile Manager With 18 Icons & Color Palette + ColorPicker + HEX (Android ProfileSettingsActivity Parity!)

struct ProfileManagerSheet: View {
    @EnvironmentObject private var model: BrowserModel
    @Environment(\.dismiss) private var dismiss
    @State private var editingProfile: BrowserProfile? = nil

    var body: some View {
        NavigationStack {
            List {
                Section("프로필 (최대 8개)") {
                    ForEach(model.profiles) { profile in
                        HStack(spacing: 12) {
                            Image(systemName: profile.icon)
                                .font(.title3)
                                .foregroundStyle(Color(hex: profile.colorHex))
                                .frame(width: 34, height: 34)
                                .background(Color(hex: profile.colorHex).opacity(0.16), in: Circle())
                            VStack(alignment: .leading, spacing: 2) {
                                Text(profile.name).font(.subheadline.weight(.semibold))
                                if profile.id == model.activeProfileID {
                                    Text("현재 활성 프로필").font(.caption2).foregroundStyle(.blue)
                                }
                            }
                            Spacer()
                            Button("편집") { editingProfile = profile }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            model.selectProfile(profile.id)
                            dismiss()
                        }
                        .swipeActions {
                            if profile.id != BrowserModel.defaultProfileID {
                                Button("삭제", role: .destructive) { model.deleteProfile(profile.id) }
                            }
                        }
                    }
                }
            }
            .navigationTitle("프로필 관리")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        editingProfile = BrowserProfile(name: "", icon: "person.fill", colorHex: "#0A84FF")
                    } label: {
                        Image(systemName: "plus")
                    }
                    .disabled(model.profiles.count >= 8)
                }
                ToolbarItem(placement: .confirmationAction) { Button("완료") { dismiss() } }
            }
            .sheet(item: $editingProfile) { prof in
                ProfileEditorSheet(initial: prof) { saved in
                    model.saveProfile(saved)
                }
            }
        }
    }
}

private struct ProfileEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let initial: BrowserProfile
    let onSave: (BrowserProfile) -> Void
    @State private var name: String = ""
    @State private var icon: String = "person.fill"
    @State private var hex: String = "#0A84FF"
    @State private var pickedColor: Color = .blue

    private let iconChoices = [
        "person.fill", "briefcase.fill", "star.fill", "heart.fill", "flame.fill", "bolt.fill",
        "book.fill", "gamecontroller.fill", "graduationcap.fill", "music.note", "film.fill", "camera.fill",
        "globe", "shield.fill", "sparkles", "moon.fill", "sun.max.fill", "leaf.fill"
    ]
    private let paletteHex = ["#0A84FF", "#30D158", "#FF9F0A", "#FF453A", "#BF5AF2", "#64D2FF", "#FF375F", "#FFD60A"]

    var body: some View {
        NavigationStack {
            Form {
                Section("프로필 이름") {
                    TextField("이름 (예: 개인, 업무, 웹툰)", text: $name)
                }
                Section("아이콘 선택") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: 12) {
                        ForEach(iconChoices, id: \.self) { sym in
                            Button {
                                icon = sym
                            } label: {
                                Image(systemName: sym)
                                    .font(.title3)
                                    .foregroundStyle(Color(hex: hex))
                                    .frame(width: 40, height: 40)
                                    .background(icon == sym ? Color.blue.opacity(0.28) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }
                Section("색상 선택") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(paletteHex, id: \.self) { code in
                                Circle()
                                    .fill(Color(hex: code))
                                    .frame(width: 32, height: 32)
                                    .overlay(Circle().strokeBorder(.white, lineWidth: hex == code ? 2.5 : 0))
                                    .onTapGesture {
                                        hex = code
                                        pickedColor = Color(hex: code)
                                    }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    ColorPicker("사용자 지정 색상", selection: $pickedColor, supportsOpacity: false)
                        .onChange(of: pickedColor) { newColor in
                            hex = newColor.toHexString()
                        }
                    TextField("#0A84FF", text: $hex)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                }
            }
            .navigationTitle(initial.name.isEmpty ? "새 프로필" : "프로필 편집")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                name = initial.name
                icon = initial.icon
                hex = initial.colorHex
                pickedColor = Color(hex: initial.colorHex)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("저장") {
                        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        var updated = initial
                        updated.name = trimmed
                        updated.icon = icon
                        updated.colorHex = hex
                        onSave(updated)
                        dismiss()
                    }
                }
            }
        }
    }
}

// MARK: - Toolbar Shortcuts Editor Sheet (All 20 Android Shortcuts!)

struct ToolbarEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: BrowserModel

    private var availableToAdd: [ToolbarShortcutAction] {
        let active = Set(model.preferences.toolbarShortcuts)
        return ToolbarShortcutAction.allCases.filter { !active.contains($0) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("현재 도구모음 버튼 (드래그하여 순서 변경)") {
                    ForEach(model.preferences.toolbarShortcuts) { action in
                        HStack {
                            Label(action.title, systemImage: action.systemImage)
                            Spacer()
                            if model.preferences.toolbarShortcuts.count > 2 {
                                Button(role: .destructive) {
                                    model.preferences.toolbarShortcuts.removeAll { $0 == action }
                                    model.savePreferences()
                                } label: {
                                    Image(systemName: "minus.circle.fill").foregroundStyle(.red)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .onMove { src, dst in
                        model.preferences.toolbarShortcuts.move(fromOffsets: src, toOffset: dst)
                        model.savePreferences()
                    }
                }

                Section("추가 가능한 바로가기 (\(availableToAdd.count))") {
                    ForEach(availableToAdd) { action in
                        Button {
                            model.preferences.toolbarShortcuts.append(action)
                            model.savePreferences()
                        } label: {
                            HStack {
                                Label(action.title, systemImage: action.systemImage)
                                Spacer()
                                Image(systemName: "plus.circle.fill").foregroundStyle(.blue)
                            }
                        }
                    }
                }

                Section {
                    Button("기본 도구모음 구성으로 복원") {
                        model.preferences.toolbarShortcuts = ToolbarShortcutAction.defaultOrder
                        model.savePreferences()
                    }
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("도구모음 바로가기 편집")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("완료") { dismiss() } }
            }
        }
    }
}

// MARK: - Page Tools Menu Editor Sheet (URL Field Left Button Customization!)

struct PageToolsEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: BrowserModel

    private var availableToAdd: [PageToolsMenuItem] {
        let active = Set(model.preferences.pageToolsItems)
        return PageToolsMenuItem.allCases.filter { !active.contains($0) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(model.preferences.pageToolsItems) { item in
                        HStack {
                            Label(item.title, systemImage: item.systemImage)
                            Spacer()
                            if model.preferences.pageToolsItems.count > 1 {
                                Button(role: .destructive) {
                                    model.preferences.pageToolsItems.removeAll { $0 == item }
                                    model.savePreferences()
                                } label: {
                                    Image(systemName: "minus.circle.fill").foregroundStyle(.red)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .onMove { src, dst in
                        model.preferences.pageToolsItems.move(fromOffsets: src, toOffset: dst)
                        model.savePreferences()
                    }
                } header: {
                    Text("현재 페이지 도구 항목 (드래그하여 순서 변경)")
                } footer: {
                    Text("주소창 왼쪽 버튼(페이지 도구)을 눌렀을 때 표시되는 항목과 순서를 자유롭게 편집할 수 있습니다.")
                }

                if !availableToAdd.isEmpty {
                    Section("추가 가능한 항목 (\(availableToAdd.count))") {
                        ForEach(availableToAdd) { item in
                            Button {
                                model.preferences.pageToolsItems.append(item)
                                model.savePreferences()
                            } label: {
                                HStack {
                                    Label(item.title, systemImage: item.systemImage)
                                    Spacer()
                                    Image(systemName: "plus.circle.fill").foregroundStyle(.blue)
                                }
                            }
                        }
                    }
                }

                Section {
                    Button("기본 페이지 도구 구성으로 복원") {
                        model.preferences.pageToolsItems = PageToolsMenuItem.defaultOrder
                        model.savePreferences()
                    }
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("페이지 도구 메뉴 편집")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("완료") { dismiss() } }
            }
        }
    }
}

// MARK: - Full Categorized Settings Sheet (Exact 8-Category Android SettingsActivity.kt Parity!)

struct SettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: BrowserModel
    @ObservedObject private var appLock = AppLockManager.shared
    @ObservedObject private var bookshelfLock = BookshelfLockManager.shared
    var onCheckUpdates: () async -> String
    @State private var showToolbarEditor = false
    @State private var showPageToolsEditor = false
    @State private var showAppLockSheet = false
    @State private var showBookshelfLockSheet = false
    @State private var showNetworkSheet = false
    @State private var showSyncSheet = false
    @State private var showExtensionsSheet = false
    @State private var showProfilesSheet = false
    @State private var settingsUpdateMessage: String? = nil
    @State private var confirmClearAllData = false
    @State private var confirmResetSettings = false

    private var sheetColorScheme: ColorScheme {
        model.preferences.pageColorScheme.resolvedSheetColorScheme
    }

    var body: some View {
        NavigationStack {
            List {
                // 0. VPN & Security DNS
                Section {
                    Button {
                        showNetworkSheet = true
                    } label: {
                        Label("VPN · 보안 DNS (DoH / WireGuard)", systemImage: "network.badge.shield.half.filled")
                    }
                }

                // 1. General
                Section("일반") {
                    NavigationLink {
                        Form {
                            Section("시작 페이지 / 홈페이지") {
                                TextField("about:blank 또는 URL", text: $model.preferences.homePage)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                            }
                            Section("기본 검색 엔진") {
                                Picker("검색 엔진", selection: $model.preferences.searchEngine) {
                                    ForEach(SearchEngineChoice.allCases) { eng in
                                        Text(eng.rawValue).tag(eng)
                                    }
                                }
                                if model.preferences.searchEngine == .custom {
                                    TextField("https://example.com/search?q=%s", text: $model.preferences.customSearchTemplate)
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled()
                                }
                            }
                            Section("미디어 / PiP") {
                                Stepper("건너뛰기 시간: \(model.preferences.pipSeekSeconds)초", value: $model.preferences.pipSeekSeconds, in: 1...3600, step: 5)
                            }
                        }
                        .navigationTitle("일반")
                    } label: {
                        Label("일반 (검색 엔진 · 시작 페이지 · PiP)", systemImage: "slider.horizontal.3")
                    }

                    // 2. Appearance
                    NavigationLink {
                        Form {
                            Section("테마 및 시각 효과") {
                                Picker("페이지 색상 테마", selection: $model.preferences.pageColorScheme) {
                                    ForEach(PageColorSchemeChoice.allCases) { scheme in
                                        Text(scheme.rawValue).tag(scheme)
                                    }
                                }
                                Toggle("Liquid Glass UI (반투명 글래스)", isOn: $model.preferences.liquidGlassUi)
                                Toggle("컴팩트 도구모음", isOn: $model.preferences.compactToolbar)
                            }
                            Section("주소창 및 스크롤 동작") {
                                Picker("주소창 위치", selection: $model.preferences.addressBarPosition) {
                                    ForEach(AddressBarPositionChoice.allCases) { pos in
                                        Text(pos.rawValue).tag(pos)
                                    }
                                }
                                .pickerStyle(.segmented)
                                Toggle("스크롤 시 도구모음 숨기기", isOn: $model.preferences.hideToolbarOnScroll)
                                Toggle("위로 스크롤 시 도구모음 펼치기", isOn: $model.preferences.expandToolbarOnScrollUp)
                                Toggle(isOn: Binding(
                                    get: { !model.preferences.showFullURL },
                                    set: { model.preferences.showFullURL = !$0 }
                                )) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("주소창에 도메인만 표시")
                                        Text("예: naver.com (꺼도 주소창 축소 시 도메인만 표시)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Toggle("캡처 영역 좌우 여백 표시", isOn: $model.preferences.captureSideMargins)
                                Button("도구모음 바로가기 편집...") { showToolbarEditor = true }
                                Button("페이지 도구 메뉴 편집 (URL 왼쪽 버튼)...") { showPageToolsEditor = true }
                            }
                            Section("글자 및 페이지 기본 배율") {
                                Stepper("기본 배율: \(Int((model.preferences.fontScale * 100).rounded()))%",
                                        value: $model.preferences.fontScale, in: 0.5...2.0, step: 0.05)
                            }
                        }
                        .navigationTitle("화면 및 모양")
                    } label: {
                        Label("화면 및 모양 (테마 · Liquid Glass · 주소창)", systemImage: "paintbrush")
                    }

                    // 3. Tabs
                    NavigationLink {
                        Form {
                            Section("탭 목록 레이아웃") {
                                Picker("탭 썸네일 비율", selection: $model.preferences.tabThumbnailAspectRatio) {
                                    ForEach(TabAspectRatioChoice.allCases) { ratio in
                                        Text(ratio.rawValue).tag(ratio)
                                    }
                                }
                                Stepper("가로 탭 칸 수: \(model.preferences.tabGridColumns)열", value: $model.preferences.tabGridColumns, in: 1...10)
                                Toggle("아래쪽부터 탭 배치", isOn: $model.preferences.tabsStartFromBottom)
                                Toggle("탭 미리보기 썸네일 유지", isOn: $model.preferences.showTabThumbnails)
                            }
                            Section("탭 동작") {
                                Toggle("새 창 링크를 새 탭에서 열기", isOn: $model.preferences.openLinksInNewTab)
                                Toggle("새 탭 열 때 키보드 자동 표시", isOn: $model.preferences.showKeyboardOnNewTab)
                                Toggle("탭 전환 시 키보드 유지", isOn: $model.preferences.keepKeyboardAcrossTabSwitch)
                                Toggle("앱 시작 시 이전 열린 탭 복원", isOn: $model.preferences.restoreTabs)
                                Button("프로필 관리 (생성 · 아이콘 · 색상)...") { showProfilesSheet = true }
                            }
                        }
                        .navigationTitle("탭 설정")
                    } label: {
                        Label("탭 (비율 · 칸 수 · 키보드 · 프로필)", systemImage: "square.on.square")
                    }
                }

                // 4. Privacy & Security
                Section("보안 · 동기화 · 고급") {
                    NavigationLink {
                        Form {
                            Section("추적 및 쿠키 보호") {
                                Picker("추적 방지 수준", selection: $model.preferences.trackingProtection) {
                                    ForEach(TrackingProtectionLevel.allCases) { lvl in
                                        Text(lvl.rawValue).tag(lvl)
                                    }
                                }
                                Picker("쿠키 정책", selection: $model.preferences.cookiePolicy) {
                                    ForEach(CookiePolicyLevel.allCases) { pol in
                                        Text(pol.rawValue).tag(pol)
                                    }
                                }
                                Toggle("Global Privacy Control (GPC) 신호 전송", isOn: $model.preferences.globalPrivacyControl)
                                Toggle("HTTPS 전용 연결 업그레이드", isOn: $model.preferences.automaticHTTPS)
                                Toggle("팝업 창 차단", isOn: $model.preferences.blockPopups)
                                Toggle("앱 종료 시 브라우징 데이터 자동 삭제", isOn: $model.preferences.clearDataOnExit)
                            }
                            Section("앱 잠금 및 화면 보호") {
                                Button {
                                    showAppLockSheet = true
                                } label: {
                                    HStack {
                                        Text("앱 잠금 설정 (PIN · 비밀번호 · 아이폰 잠금 연동)")
                                        Spacer()
                                        Text(appLock.isEnabled && appLock.hasSecret ? "사용 중" : "꺼짐")
                                            .font(.caption)
                                            .foregroundStyle(appLock.isEnabled && appLock.hasSecret ? .green : .secondary)
                                    }
                                }
                                Button {
                                    showBookshelfLockSheet = true
                                } label: {
                                    HStack {
                                        Text("책장 잠금 설정 (잠금 시간 · 아이폰 잠금 연동)")
                                        Spacer()
                                        Text(bookshelfLock.isEnabled && bookshelfLock.hasSecret ? "사용 중" : "꺼짐")
                                            .font(.caption)
                                            .foregroundStyle(bookshelfLock.isEnabled && bookshelfLock.hasSecret ? .green : .secondary)
                                    }
                                }
                            }
                            Section("데이터 및 예외 관리") {
                                Button("사이트별 콘텐츠 차단 예외 초기화 (\(model.preferences.contentBlockingExceptions.count)곳)", role: .destructive) {
                                    model.clearContentBlockingExceptions()
                                }
                                Button("방문 기록 · 쿠키 · 캐시 · 미리보기 모두 삭제", role: .destructive) {
                                    confirmClearAllData = true
                                }
                            }
                        }
                        .navigationTitle("개인정보 보호")
                    } label: {
                        Label("개인정보 보호 (추적 차단 · 잠금 · 삭제)", systemImage: "lock.shield")
                    }

                    // 5. Sync
                    Button {
                        showSyncSheet = true
                    } label: {
                        Label("동기화 (Google Drive · 암호화 파일)", systemImage: "arrow.triangle.2.circlepath.icloud")
                    }

                    // 6. Advanced
                    NavigationLink {
                        Form {
                            Section("브라우징 고급 옵션") {
                                Toggle("백그라운드 오디오 재생 허용", isOn: $model.preferences.backgroundAudio)
                                Toggle("JavaScript 실행 허용", isOn: $model.preferences.javaScriptEnabled)
                                Toggle("기본적으로 데스크톱 사이트 요청", isOn: $model.preferences.desktopModeDefault)
                                Button("확장 기능 · 이미지 선로딩 · 유저스크립트") { showExtensionsSheet = true }
                            }
                            Section("워터마크 삭제 웹 도구 URL") {
                                TextField("예: https://www.watermarkremover.io/ko", text: $model.preferences.watermarkRemoverUrl)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .keyboardType(.URL)
                            }
                            Section("초기화") {
                                Button("저장된 탭 미리보기만 삭제", role: .destructive) {
                                    model.clearTabPreviews()
                                }
                                Button("모든 설정 기본값으로 초기화", role: .destructive) {
                                    confirmResetSettings = true
                                }
                            }
                        }
                        .navigationTitle("고급 설정")
                    } label: {
                        Label("고급 (확장 기능 · 워터마크 URL · 초기화)", systemImage: "gearshape.2")
                    }

                    // 7. App Info
                    NavigationLink {
                        Form {
                            Section("앱 정보") {
                                LabeledContent("앱 이름") { Text("Omyaru Browser") }
                                LabeledContent("버전") { Text("v\(BrowserModel.appVersionName) (\(BrowserModel.appBuildNumber))") }
                                LabeledContent("브라우저 엔진") { Text("Apple WebKit (WKWebView)") }
                                Button("GitHub / AltStore 업데이트 확인") {
                                    Task { settingsUpdateMessage = await onCheckUpdates() }
                                }
                                Button("GitHub 저장소 열기") {
                                    dismiss()
                                    model.open("https://github.com/omyeol/Omyaru-Browser")
                                }
                            }
                        }
                        .navigationTitle("정보")
                    } label: {
                        Label("정보 (v\(BrowserModel.appVersionName) · 업데이트)", systemImage: "info.circle")
                    }
                }
            }
            .onChange(of: model.preferences) { _ in
                model.savePreferences()
                model.applyUserScriptsToAllWebViews()
            }
            .navigationTitle("설정")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("완료") { dismiss() } }
            }
            .sheet(isPresented: $showToolbarEditor) {
                ToolbarEditorSheet(model: model)
                    .preferredColorScheme(sheetColorScheme)
            }
            .sheet(isPresented: $showPageToolsEditor) {
                PageToolsEditorSheet(model: model)
                    .preferredColorScheme(sheetColorScheme)
            }
            .sheet(isPresented: $showAppLockSheet) {
                AppLockSettingsSheet()
                    .preferredColorScheme(sheetColorScheme)
            }
            .sheet(isPresented: $showBookshelfLockSheet) {
                BookshelfLockSettingsSheet()
                    .preferredColorScheme(sheetColorScheme)
            }
            .sheet(isPresented: $showNetworkSheet) {
                NetworkPrivacySheet(model: model)
                    .preferredColorScheme(sheetColorScheme)
            }
            .sheet(isPresented: $showSyncSheet) {
                DriveSyncSheet(browser: model, shelf: .shared)
                    .preferredColorScheme(sheetColorScheme)
            }
            .sheet(isPresented: $showExtensionsSheet) {
                ExtensionSettingsSheet(model: model)
                    .preferredColorScheme(sheetColorScheme)
            }
            .sheet(isPresented: $showProfilesSheet) {
                ProfileManagerSheet()
                    .environmentObject(model)
                    .preferredColorScheme(sheetColorScheme)
            }
            .confirmationDialog("방문 기록·쿠키·캐시·미리보기를 모두 삭제할까요?", isPresented: $confirmClearAllData, titleVisibility: .visible) {
                Button("모두 삭제", role: .destructive) { Task { await model.clearBrowsingData() } }
                Button("취소", role: .cancel) {}
            }
            .confirmationDialog("모든 설정을 기본값으로 초기화할까요?", isPresented: $confirmResetSettings, titleVisibility: .visible) {
                Button("초기화", role: .destructive) { model.resetAllPreferences() }
                Button("취소", role: .cancel) {}
            }
            .alert("업데이트 확인", isPresented: Binding(get: { settingsUpdateMessage != nil }, set: { if !$0 { settingsUpdateMessage = nil } })) {
                Button("확인", role: .cancel) { settingsUpdateMessage = nil }
            } message: {
                Text(settingsUpdateMessage ?? "")
            }
        }
        .preferredColorScheme(sheetColorScheme)
    }
}

// MARK: - Color Hex Helpers

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r, g, b: Double
        if cleaned.count == 6 {
            r = Double((int >> 16) & 0xFF) / 255.0
            g = Double((int >> 8) & 0xFF) / 255.0
            b = Double(int & 0xFF) / 255.0
        } else {
            r = 0.04; g = 0.52; b = 1.0
        }
        self.init(red: r, green: g, blue: b)
    }

    func toHexString() -> String {
        let ui = UIColor(self)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ui.getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "#%02X%02X%02X", Int(r * 255), Int(g * 255), Int(b * 255))
    }
}

// MARK: - Safari-grade UIKit Address TextField (Auto Select-All on Keyboard Open + Native Cut/Copy/Paste Menu)

private final class SafariAddressUITextField: UITextField {
    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: super.intrinsicContentSize.height)
    }
}

private struct SafariAddressTextField: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    let placeholder: String
    let textColor: UIColor
    let placeholderColor: UIColor
    let tintColor: UIColor
    let fullURLOnFocus: () -> String
    let onSubmit: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UITextField {
        let tf = SafariAddressUITextField(frame: .zero)
        tf.delegate = context.coordinator
        tf.font = UIFont.systemFont(ofSize: 15, weight: .regular)
        tf.textColor = textColor
        tf.tintColor = tintColor
        tf.textAlignment = .left
        tf.borderStyle = .none
        tf.backgroundColor = .clear
        tf.keyboardType = .webSearch
        tf.returnKeyType = .go
        tf.autocapitalizationType = .none
        tf.autocorrectionType = .no
        tf.spellCheckingType = .no
        tf.smartQuotesType = .no
        tf.smartDashesType = .no
        tf.smartInsertDeleteType = .no
        tf.clearButtonMode = .never
        tf.clearsOnBeginEditing = false
        tf.enablesReturnKeyAutomatically = false
        tf.overrideUserInterfaceStyle = .dark
        tf.attributedPlaceholder = NSAttributedString(
            string: placeholder,
            attributes: [.foregroundColor: placeholderColor]
        )
        tf.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tf.setContentHuggingPriority(.defaultLow, for: .horizontal)
        tf.addTarget(context.coordinator, action: #selector(Coordinator.editingChanged(_:)), for: .editingChanged)
        context.coordinator.textField = tf
        return tf
    }

    func updateUIView(_ uiView: UITextField, context: Context) {
        context.coordinator.parent = self
        uiView.textColor = textColor
        uiView.tintColor = tintColor
        if uiView.attributedPlaceholder?.string != placeholder {
            uiView.attributedPlaceholder = NSAttributedString(
                string: placeholder,
                attributes: [.foregroundColor: placeholderColor]
            )
        }

        // Preserve Hangul/CJK IME markedTextRange unless explicitly cleared to empty
        if (text.isEmpty && !(uiView.text ?? "").isEmpty) || (uiView.markedTextRange == nil && uiView.text != text) {
            uiView.text = text
        }

        if isFocused {
            if !uiView.isFirstResponder && !context.coordinator.pendingFocus {
                context.coordinator.pendingFocus = true
                let full = fullURLOnFocus()
                if !full.isEmpty && uiView.text != full {
                    uiView.text = full
                }
                DispatchQueue.main.async {
                    context.coordinator.pendingFocus = false
                    guard context.coordinator.parent.isFocused, uiView.window != nil else { return }
                    if !uiView.isFirstResponder {
                        uiView.becomeFirstResponder()
                    }
                }
            }
        } else {
            context.coordinator.pendingFocus = false
            if uiView.isFirstResponder {
                uiView.resignFirstResponder()
            }
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: SafariAddressTextField
        weak var textField: UITextField?
        var pendingFocus = false

        init(parent: SafariAddressTextField) {
            self.parent = parent
        }

        @objc func editingChanged(_ sender: UITextField) {
            let value = sender.text ?? ""
            if parent.text != value {
                parent.text = value
            }
        }

        func textFieldDidBeginEditing(_ textField: UITextField) {
            let full = parent.fullURLOnFocus()
            if !full.isEmpty && textField.text != full {
                textField.text = full
                if parent.text != full {
                    DispatchQueue.main.async {
                        self.parent.text = full
                    }
                }
            }
            if !parent.isFocused {
                DispatchQueue.main.async {
                    self.parent.isFocused = true
                }
            }
            // Select the entire URL right after first-responder setup completes;
            // tapping the highlighted URL natively triggers iOS's Cut / Copy / Paste menu!
            DispatchQueue.main.async {
                guard textField.isFirstResponder else { return }
                if let current = textField.text, !current.isEmpty {
                    textField.selectedTextRange = textField.textRange(
                        from: textField.beginningOfDocument,
                        to: textField.endOfDocument
                    )
                }
            }
        }

        func textFieldDidEndEditing(_ textField: UITextField) {
            textField.selectedTextRange = nil
            if parent.isFocused {
                DispatchQueue.main.async {
                    self.parent.isFocused = false
                }
            }
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            let current = textField.text ?? ""
            parent.text = current
            parent.onSubmit(current)
            textField.resignFirstResponder()
            return true
        }
    }
}

// MARK: - Left-Edge Swipe Back to Opener Tab (When Popup/Child Tab Has No Internal WebKit Back History)

private struct OpenerEdgeSwipeBackOverlay: View {
    let onGoBackToOpener: () -> Void
    @State private var dragX: CGFloat = 0
    @State private var isTracking = false
    @State private var thresholdReached = false

    private let commitThreshold: CGFloat = 72

    var body: some View {
        ZStack(alignment: .leading) {
            Color.clear
                .frame(width: 28)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 10, coordinateSpace: .global)
                        .onChanged { value in
                            let dx = value.translation.width
                            let dy = value.translation.height
                            if !isTracking {
                                guard dx > 8 && abs(dx) > abs(dy) * 1.35 else { return }
                                isTracking = true
                            }
                            let clamped = max(0, min(120, dx))
                            dragX = clamped
                            let reached = clamped >= commitThreshold
                            if reached != thresholdReached {
                                thresholdReached = reached
                                if reached {
                                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                }
                            }
                        }
                        .onEnded { value in
                            let shouldGoBack = isTracking && (
                                dragX >= commitThreshold || value.predictedEndTranslation.width >= 115
                            )
                            withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
                                dragX = 0
                                isTracking = false
                                thresholdReached = false
                            }
                            if shouldGoBack {
                                onGoBackToOpener()
                            }
                        }
                )

            if dragX > 2 {
                let progress = min(1.2, dragX / commitThreshold)
                Image(systemName: "chevron.left")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(
                        Circle()
                            .fill(thresholdReached ? Color.blue : Color.black.opacity(0.76))
                            .overlay(
                                Circle()
                                    .strokeBorder(Color.white.opacity(0.32), lineWidth: 1)
                            )
                            .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                    )
                    .scaleEffect(thresholdReached ? 1.08 : (0.84 + 0.16 * min(1, progress)))
                    .opacity(min(1, Double(progress * 1.4)))
                    .offset(x: -44 + 66 * min(1.1, progress))
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}
