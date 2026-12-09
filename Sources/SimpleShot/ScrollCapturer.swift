import AppKit
import Carbon.HIToolbox
import CoreMedia
import CoreVideo
import ScreenCaptureKit

// MARK: - 滚动截屏控制（开始 / 完成 / 取消 / 自动滚动）

@MainActor
final class ScrollCaptureController {
    static let shared = ScrollCaptureController()

    private(set) var isCapturing = false
    /// 状态变化（是否在截屏、当前总高度像素），菜单栏图标据此更新
    var onStateChange: ((Bool, Int) -> Void)?

    private var session: ScrollCaptureSession?
    private var borderWindow: NSWindow?
    private var hud: ScrollCaptureHUD?
    private var previewPanel: ScrollPreviewPanel?
    private var autoScroller: AutoScroller?
    private var isStarting = false
    private var isFinishing = false
    private var pixelScale: CGFloat = 2
    private var currentHeightPx = 0
    private var lastStitchedHeightForAutoScroll = 0
    private var autoScrollStalledTicks = 0
    private var captureScreen: NSScreen?
    private var captureRect: CGRect = .zero

    func start(screen: NSScreen, rect: CGRect) {
        guard !isCapturing, !isStarting, !isFinishing else { return }
        guard !RecordingController.shared.isRecording else { return }
        guard rect.width >= 20, rect.height >= 40 else {
            showAlert("选区太小", "请选择更大的区域进行滚动截屏。")
            return
        }
        isStarting = true
        captureScreen = screen
        captureRect = rect
        currentHeightPx = 0
        lastStitchedHeightForAutoScroll = 0
        autoScrollStalledTicks = 0

        Task { @MainActor in
            defer { self.isStarting = false }
            do {
                let session = ScrollCaptureSession(
                    onUpdate: { [weak self] update in
                        self?.handleUpdate(update)
                    },
                    onError: { [weak self] error in
                        self?.handleStreamError(error)
                    }
                )
                let scale = try await session.start(screen: screen, rect: rect)
                self.session = session
                self.pixelScale = scale
                self.isCapturing = true
                self.showBorder(screen: screen, rect: rect)
                self.showPreview(screen: screen, rect: rect)
                self.showHUD(screen: screen, rect: rect)
                self.onStateChange?(true, 0)
                // 注册临时 Esc 全局热键，随时取消（无需辅助功能权限）
                HotKeyManager.shared.registerTemporary(keyCode: UInt32(kVK_Escape), modifiers: 0) { [weak self] in
                    self?.cancel()
                }
                AppLog.capture.info("scroll capture started rect=\(NSStringFromRect(rect), privacy: .public) scale=\(scale, privacy: .public)")
            } catch {
                self.showAlert("无法开始滚动截屏", error.localizedDescription)
            }
        }
    }

    func finish() {
        guard isCapturing, !isFinishing else { return }
        isFinishing = true
        stopAutoScroll()
        let activeSession = session
        let scale = pixelScale
        teardownUI()
        AppLog.capture.info("scroll capture finish requested")

        Task { @MainActor in
            defer { self.isFinishing = false }
            guard let activeSession else { return }
            let image = await activeSession.stopAndFinalize()
            if let image {
                let pointSize = CGSize(width: CGFloat(image.width) / max(scale, 1),
                                       height: CGFloat(image.height) / max(scale, 1))
                ImageExporter.copyToPasteboard(image, pointSize: pointSize)
                AppLog.capture.info("scroll capture copied to clipboard \(image.width, privacy: .public)x\(image.height, privacy: .public)")
            } else {
                AppLog.capture.info("scroll capture finalized with empty image")
            }
        }
    }

    func cancel() {
        guard isCapturing, !isFinishing else { return }
        stopAutoScroll()
        let activeSession = session
        teardownUI()
        AppLog.capture.info("scroll capture cancelled")
        if let activeSession {
            Task { await activeSession.cancel() }
        }
    }

    func toggleAutoScroll() {
        guard isCapturing else { return }
        if autoScroller != nil {
            stopAutoScroll()
            hud?.setHint("手动向下滚动页面")
            return
        }
        guard SelectedTextReader.isTrusted else {
            showAccessibilityAlert()
            return
        }
        guard let screen = captureScreen else { return }
        lastStitchedHeightForAutoScroll = currentHeightPx
        autoScrollStalledTicks = 0
        let scroller = AutoScroller(
            screen: screen,
            rect: captureRect,
            onTick: { [weak self] in
                self?.checkAutoScrollProgress()
            },
            onUserInterrupted: { [weak self] in
                guard let self, self.autoScroller != nil else { return }
                self.stopAutoScroll()
                self.hud?.setHint("已暂停自动滚动")
            }
        )
        autoScroller = scroller
        hud?.setAutoScrolling(true)
        hud?.setHint("自动滚动中…")
        scroller.start()
    }

    private func stopAutoScroll() {
        autoScroller?.stop()
        autoScroller = nil
        hud?.setAutoScrolling(false)
    }

    private func checkAutoScrollProgress() {
        guard isCapturing, autoScroller != nil else { return }
        if currentHeightPx > lastStitchedHeightForAutoScroll {
            lastStitchedHeightForAutoScroll = currentHeightPx
            autoScrollStalledTicks = 0
        } else {
            autoScrollStalledTicks += 1
            if autoScrollStalledTicks >= 5 {
                stopAutoScroll()
                hud?.setHint("已滚动到底部，点「完成」复制")
            }
        }
    }

    private func handleUpdate(_ update: StitchUpdate) {
        guard isCapturing else { return }
        currentHeightPx = update.pixelHeight
        hud?.updateSize(width: update.pixelWidth, height: update.pixelHeight)
        onStateChange?(true, update.pixelHeight)

        switch update.status {
        case .initial:
            hud?.setHint("向下滚动页面，或点「自动滚动」")
        case .appended:
            if autoScroller != nil {
                hud?.setHint("自动滚动中…")
            } else {
                hud?.setHint("拼接中…继续向下滚动")
            }
        case .reachedMaxHeight:
            stopAutoScroll()
            hud?.setHint("已达最大高度，点「完成」复制")
        case .lostTrack:
            hud?.setHint("滚动太快，请稍微回滚一点")
        case .scrolledUp:
            break
        }

        if let snapshot = update.preview {
            previewPanel?.update(snapshot: snapshot)
        }
    }

    private func handleStreamError(_ error: Error) {
        guard isCapturing else { return }
        AppLog.capture.error("scroll capture stream error: \(error.localizedDescription, privacy: .public)")
        stopAutoScroll()
        teardownUI()
        showAlert("滚动截屏中断", error.localizedDescription)
    }

    private func teardownUI() {
        isCapturing = false
        session = nil
        HotKeyManager.shared.unregisterTemporary()
        borderWindow?.orderOut(nil)
        borderWindow = nil
        hud?.orderOut(nil)
        hud = nil
        previewPanel?.orderOut(nil)
        previewPanel = nil
        onStateChange?(false, 0)
    }

    // MARK: - 覆盖层 UI 布局

    private func showBorder(screen: NSScreen, rect: CGRect) {
        let inset: CGFloat = 4
        let frame = rect.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY).insetBy(dx: -inset, dy: -inset)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .statusBar
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.contentView = ScrollDashedBorderView(frame: NSRect(origin: .zero, size: frame.size))
        window.orderFrontRegardless()
        borderWindow = window
    }

    /// 实时预览小窗：优先放在选区右侧，放不下时放左侧；全屏选区放不下时隐藏
    private func showPreview(screen: NSScreen, rect: CGRect) {
        let visible = screen.visibleFrame
        let global = rect.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
        let previewWidth: CGFloat = 116
        let gap: CGFloat = 10
        let x: CGFloat
        if global.maxX + gap + previewWidth <= visible.maxX - 4 {
            x = global.maxX + gap
        } else if global.minX - gap - previewWidth >= visible.minX + 4 {
            x = global.minX - gap - previewWidth
        } else {
            return
        }
        let maxHeight = min(max(global.height, 220), visible.height * 0.72)
        let y = min(max(global.maxY - maxHeight, visible.minY + 4), visible.maxY - maxHeight - 4)
        let frame = NSRect(x: x, y: y, width: previewWidth, height: maxHeight)
        let panel = ScrollPreviewPanel.make(frame: frame)
        panel.orderFrontRegardless()
        previewPanel = panel
    }

    /// 悬浮控制条：放在选区下方右对齐，下方放不下时放选区内右下角
    private func showHUD(screen: NSScreen, rect: CGRect) {
        let panel = ScrollCaptureHUD.make(
            onAutoScroll: { [weak self] in self?.toggleAutoScroll() },
            onCancel: { [weak self] in self?.cancel() },
            onFinish: { [weak self] in self?.finish() }
        )
        let size = panel.frame.size
        let visible = screen.visibleFrame
        let global = rect.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
        let gap: CGFloat = 8
        var origin = CGPoint(x: global.maxX - size.width, y: global.minY - size.height - gap)
        if origin.y < visible.minY + 4 {
            origin.y = global.minY + gap
            origin.x = global.maxX - size.width - gap
        }
        origin.x = min(max(origin.x, visible.minX + 4), visible.maxX - size.width - 4)
        origin.y = min(max(origin.y, visible.minY + 4), visible.maxY - size.height - 4)
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
        hud = panel
    }

    private func showAlert(_ title: String, _ text: String = "") {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    private func showAccessibilityAlert() {
        SelectedTextReader.requestTrust()
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "自动滚动需要“辅助功能”权限"
        alert.informativeText = "手动滚动不需要任何额外权限，直接用鼠标滚轮或触控板向下滚动即可。\n\n如需使用「自动滚动」，请在 系统设置 › 隐私与安全性 › 辅助功能 中打开 SimpleShot。"
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "改用手动滚动")
        if alert.runModal() == .alertFirstButtonReturn {
            SelectedTextReader.openAccessibilitySettings()
        }
    }
}

// MARK: - 帧采集会话（ScreenCaptureKit 连续采帧，兼容 macOS 14+）

private struct PreviewSnapshot {
    let header: CGImage?
    let bodies: [CGImage]
    let footer: CGImage?
    let totalPixelWidth: Int
    let totalPixelHeight: Int
}

private enum StitchStatus {
    case initial
    case appended
    case reachedMaxHeight
    case lostTrack
    case scrolledUp
}

private struct StitchUpdate {
    let pixelWidth: Int
    let pixelHeight: Int
    let status: StitchStatus
    let preview: PreviewSnapshot?
}

private final class ScrollCaptureSession: NSObject, SCStreamOutput, SCStreamDelegate {
    private let sampleQueue = DispatchQueue(label: "io.github.simpleshot.scrollcapture", qos: .userInitiated)
    private let onUpdate: @MainActor (StitchUpdate) -> Void
    private let onError: @MainActor (Error) -> Void

    private var stream: SCStream?
    private var stitcher: ScrollStitcher?
    private var isStopped = false

    init(onUpdate: @escaping @MainActor (StitchUpdate) -> Void,
         onError: @escaping @MainActor (Error) -> Void) {
        self.onUpdate = onUpdate
        self.onError = onError
    }

    @MainActor
    func start(screen: NSScreen, rect: CGRect) async throws -> CGFloat {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let id = screen.displayID,
              let display = content.displays.first(where: { $0.displayID == id }) else {
            throw NSError(domain: "SimpleShot", code: 10,
                          userInfo: [NSLocalizedDescriptionKey: "找不到要截取的屏幕"])
        }

        // 排除 SimpleShot 自己的窗口（虚线框、预览小窗、悬浮控制条）
        let myPID = ProcessInfo.processInfo.processIdentifier
        let me = content.applications.filter { $0.processID == myPID }
        let filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])
        let scale = CGFloat(filter.pointPixelScale)

        let config = SCStreamConfiguration()
        config.sourceRect = CGRect(x: rect.minX,
                                   y: screen.frame.height - rect.maxY,
                                   width: rect.width,
                                   height: rect.height)
        config.width = max(16, Int((rect.width * scale).rounded()))
        config.height = max(16, Int((rect.height * scale).rounded()))
        config.minimumFrameInterval = CMTime(value: 1, timescale: 15)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.showsCursor = false
        config.captureResolution = .best
        config.queueDepth = 3

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let newStitcher = ScrollStitcher(colorSpace: colorSpace)
        sampleQueue.sync {
            self.stitcher = newStitcher
            self.isStopped = false
        }

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try await stream.startCapture()
        self.stream = stream
        return scale
    }

    @MainActor
    func stopAndFinalize() async -> CGImage? {
        if let stream {
            try? await stream.stopCapture()
        }
        stream = nil
        return await withCheckedContinuation { continuation in
            sampleQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                self.isStopped = true
                let image = self.stitcher?.finalize()
                self.stitcher = nil
                continuation.resume(returning: image)
            }
        }
    }

    @MainActor
    func cancel() async {
        if let stream {
            try? await stream.stopCapture()
        }
        stream = nil
        sampleQueue.async { [weak self] in
            self?.isStopped = true
            self?.stitcher = nil
        }
    }

    // MARK: SCStreamOutput / SCStreamDelegate

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !isStopped, type == .screen, sampleBuffer.isValid else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[SCStreamFrameInfo.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw),
              status == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let stitcher
        else { return }

        guard let update = stitcher.process(pixelBuffer: pixelBuffer) else { return }
        Task { @MainActor [weak self] in
            self?.onUpdate(update)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        sampleQueue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.isStopped = true
            Task { @MainActor [weak self] in
                self?.onError(error)
            }
        }
    }
}

// MARK: - 图像拼接引擎（在后台串行队列中运行）

private final class ScrollStitcher {
    /// 限制最大拼接高度，防止内存暴涨
    static let maxTotalHeight = 30_000
    /// 实时预览缩略图宽度（像素）
    private static let previewWidth = 220

    private let colorSpace: CGColorSpace

    private var frameWidth = 0
    private var frameHeight = 0

    /// 第 0 帧原图（在首次确认滚动、锁定粘性头尾前保留）
    private var initialFrameImage: CGImage?
    /// 上一次提交条带时对应的参考帧签名
    private var lastCommittedSig: FrameSignature?
    /// 小幅滚动时的暂存帧（未满最小提交阈值时暂存，结束时补齐）
    private var pendingImage: CGImage?
    private var pendingSig: FrameSignature?
    private var pendingDy = 0
    private var pendingStickyTop = 0
    private var pendingStickyBottom = 0

    private var insetsLocked = false
    private var topInset = 0
    private var bottomInset = 0

    private var headerStrip: CGImage?
    private var bodyStrips: [CGImage] = []
    private var footerStrip: CGImage?

    private var headerPreview: CGImage?
    private var bodyPreviews: [CGImage] = []
    private var footerPreview: CGImage?

    private var totalBodyHeight = 0
    private var reachedLimit = false

    init(colorSpace: CGColorSpace) {
        self.colorSpace = colorSpace
    }

    private var totalPixelHeight: Int {
        if insetsLocked {
            return (headerStrip?.height ?? 0) + totalBodyHeight + (footerStrip?.height ?? 0)
        }
        return initialFrameImage?.height ?? 0
    }

    /// 处理一帧屏幕像素，返回需要刷新 UI 的更新（画面无变化时返回 nil）
    func process(pixelBuffer: CVPixelBuffer) -> StitchUpdate? {
        guard !reachedLimit else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width >= 16, height >= 32 else { return nil }

        let sig = FrameSignature(bgraBase: base.assumingMemoryBound(to: UInt8.self),
                                 width: width, height: height, bytesPerRow: bytesPerRow)

        // 首帧
        guard let prevSig = lastCommittedSig else {
            guard let fullImage = makeCGImage(bgraBase: base, width: width, bytesPerRow: bytesPerRow,
                                              rowStart: 0, rowEnd: height) else { return nil }
            frameWidth = width
            frameHeight = height
            initialFrameImage = fullImage
            lastCommittedSig = sig
            if let thumb = makePreviewImage(from: fullImage) {
                bodyPreviews = [thumb]
            }
            return StitchUpdate(pixelWidth: width, pixelHeight: height, status: .initial,
                                preview: currentPreviewSnapshot())
        }

        guard width == frameWidth, height == frameHeight else { return nil }

        // 与上一次提交帧对比
        let match = FrameMatcher.match(prev: prevSig, curr: sig,
                                       lockedTop: insetsLocked ? topInset : nil,
                                       lockedBottom: insetsLocked ? bottomInset : nil)
        switch match {
        case .unchanged:
            return nil

        case .scrolledUp:
            return StitchUpdate(pixelWidth: frameWidth, pixelHeight: totalPixelHeight,
                                status: .scrolledUp, preview: nil)

        case .lostTrack:
            return StitchUpdate(pixelWidth: frameWidth, pixelHeight: totalPixelHeight,
                                status: .lostTrack, preview: nil)

        case .shifted(let dy, let stickyTop, let stickyBottom):
            let activeH = height - (insetsLocked ? (topInset + bottomInset) : (stickyTop + stickyBottom))
            let minCommitDy = min(28, max(12, activeH / 12))

            if dy < minCommitDy {
                // 暂存小幅滚动，待滚动幅度足够或用户点完成时提交
                if dy > pendingDy,
                   let img = makeCGImage(bgraBase: base, width: width, bytesPerRow: bytesPerRow,
                                         rowStart: 0, rowEnd: height) {
                    pendingImage = img
                    pendingSig = sig
                    pendingDy = dy
                    pendingStickyTop = stickyTop
                    pendingStickyBottom = stickyBottom
                }
                return nil
            }

            let effectiveTop = insetsLocked ? topInset : stickyTop
            let effectiveBottom = insetsLocked ? bottomInset : stickyBottom
            let stripStart = height - effectiveBottom - dy
            let stripEnd = height - effectiveBottom
            guard stripStart >= effectiveTop, stripEnd > stripStart else { return nil }

            guard let newBody = makeCGImage(bgraBase: base, width: width, bytesPerRow: bytesPerRow,
                                            rowStart: stripStart, rowEnd: stripEnd) else { return nil }
            let newFooter: CGImage? = effectiveBottom > 0
                ? makeCGImage(bgraBase: base, width: width, bytesPerRow: bytesPerRow,
                              rowStart: height - effectiveBottom, rowEnd: height)
                : nil

            commitStrip(newBody: newBody, newFooter: newFooter, newSig: sig,
                        stickyTop: effectiveTop, stickyBottom: effectiveBottom)

            let status: StitchStatus = reachedLimit ? .reachedMaxHeight : .appended
            return StitchUpdate(pixelWidth: frameWidth, pixelHeight: totalPixelHeight,
                                status: status, preview: currentPreviewSnapshot())
        }
    }

    /// 结束采集：补齐末尾未提交的小幅滚动，并将所有条带无损合成为一张长图
    func finalize() -> CGImage? {
        if let img = pendingImage, let sig = pendingSig, pendingDy >= 2, !reachedLimit {
            let effectiveTop = insetsLocked ? topInset : pendingStickyTop
            let effectiveBottom = insetsLocked ? bottomInset : pendingStickyBottom
            let stripStart = frameHeight - effectiveBottom - pendingDy
            let stripEnd = frameHeight - effectiveBottom
            if stripStart >= effectiveTop, stripEnd > stripStart,
               let newBody = crop(img, rowStart: stripStart, rowEnd: stripEnd) {
                let newFooter = effectiveBottom > 0 ? crop(img, rowStart: frameHeight - effectiveBottom, rowEnd: frameHeight) : nil
                commitStrip(newBody: newBody, newFooter: newFooter, newSig: sig,
                            stickyTop: effectiveTop, stickyBottom: effectiveBottom)
            }
        }

        // 未发生滚动，直接返回首帧
        if !insetsLocked {
            return initialFrameImage
        }

        var allStrips: [CGImage] = []
        if let headerStrip { allStrips.append(headerStrip) }
        allStrips.append(contentsOf: bodyStrips)
        if let footerStrip { allStrips.append(footerStrip) }
        guard !allStrips.isEmpty else { return initialFrameImage }

        let totalHeight = allStrips.reduce(0) { $0 + $1.height }
        guard frameWidth > 0, totalHeight > 0 else { return nil }

        let bitmapInfo = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: nil,
                                  width: frameWidth,
                                  height: totalHeight,
                                  bitsPerComponent: 8,
                                  bytesPerRow: frameWidth * 4,
                                  space: colorSpace,
                                  bitmapInfo: bitmapInfo) else { return nil }
        ctx.interpolationQuality = .none

        // CoreGraphics 坐标系原点在左下，从顶向下依次绘制各条带
        var cursorY = totalHeight
        for strip in allStrips {
            let h = strip.height
            cursorY -= h
            ctx.draw(strip, in: CGRect(x: 0, y: cursorY, width: frameWidth, height: h))
        }
        return ctx.makeImage()
    }

    // MARK: 内部辅助

    private func commitStrip(newBody: CGImage, newFooter: CGImage?, newSig: FrameSignature,
                             stickyTop: Int, stickyBottom: Int) {
        if !insetsLocked {
            insetsLocked = true
            topInset = stickyTop
            bottomInset = stickyBottom
            if let base = initialFrameImage {
                if topInset > 0, let h = crop(base, rowStart: 0, rowEnd: topInset) {
                    headerStrip = h
                    headerPreview = makePreviewImage(from: h)
                }
                if let b0 = crop(base, rowStart: topInset, rowEnd: frameHeight - bottomInset) {
                    bodyStrips = [b0]
                    totalBodyHeight = b0.height
                    bodyPreviews = makePreviewImage(from: b0).map { [$0] } ?? []
                }
            }
            initialFrameImage = nil
        }

        let currentTotal = (headerStrip?.height ?? 0) + totalBodyHeight + (newFooter?.height ?? bottomInset)
        let allowed = ScrollStitcher.maxTotalHeight - currentTotal
        if allowed <= 0 {
            reachedLimit = true
            return
        }

        let stripToAdd: CGImage
        if newBody.height > allowed, let clipped = crop(newBody, rowStart: 0, rowEnd: allowed) {
            stripToAdd = clipped
            reachedLimit = true
        } else {
            stripToAdd = newBody
        }

        bodyStrips.append(stripToAdd)
        totalBodyHeight += stripToAdd.height
        if let thumb = makePreviewImage(from: stripToAdd) {
            bodyPreviews.append(thumb)
        }
        if let newFooter {
            footerStrip = newFooter
            footerPreview = makePreviewImage(from: newFooter)
        }

        lastCommittedSig = newSig
        pendingImage = nil
        pendingSig = nil
        pendingDy = 0

        if totalPixelHeight >= ScrollStitcher.maxTotalHeight {
            reachedLimit = true
        }
    }

    private func currentPreviewSnapshot() -> PreviewSnapshot {
        PreviewSnapshot(
            header: headerPreview,
            bodies: bodyPreviews,
            footer: footerPreview,
            totalPixelWidth: frameWidth,
            totalPixelHeight: totalPixelHeight
        )
    }

    private func makeCGImage(bgraBase: UnsafeMutableRawPointer, width: Int, bytesPerRow: Int,
                             rowStart: Int, rowEnd: Int) -> CGImage? {
        let sliceHeight = rowEnd - rowStart
        guard sliceHeight > 0 else { return nil }
        let dstBytesPerRow = width * 4
        var data = Data(count: sliceHeight * dstBytesPerRow)
        data.withUnsafeMutableBytes { dstBuf in
            guard let dstBase = dstBuf.baseAddress else { return }
            let srcBase = bgraBase.assumingMemoryBound(to: UInt8.self)
            for row in 0..<sliceHeight {
                memcpy(dstBase.advanced(by: row * dstBytesPerRow),
                       srcBase.advanced(by: (rowStart + row) * bytesPerRow),
                       dstBytesPerRow)
            }
        }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(width: width,
                       height: sliceHeight,
                       bitsPerComponent: 8,
                       bitsPerPixel: 32,
                       bytesPerRow: dstBytesPerRow,
                       space: colorSpace,
                       bitmapInfo: bitmapInfo,
                       provider: provider,
                       decode: nil,
                       shouldInterpolate: false,
                       intent: .defaultIntent)
    }

    private func crop(_ image: CGImage, rowStart: Int, rowEnd: Int) -> CGImage? {
        let h = rowEnd - rowStart
        guard h > 0, rowStart >= 0, rowEnd <= image.height else { return nil }
        return image.cropping(to: CGRect(x: 0, y: rowStart, width: image.width, height: h))
    }

    private func makePreviewImage(from image: CGImage) -> CGImage? {
        let targetW = min(ScrollStitcher.previewWidth, image.width)
        let scale = CGFloat(targetW) / CGFloat(max(image.width, 1))
        let targetH = max(1, Int((CGFloat(image.height) * scale).rounded()))
        let bitmapInfo = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: nil,
                                  width: targetW,
                                  height: targetH,
                                  bitsPerComponent: 8,
                                  bytesPerRow: targetW * 4,
                                  space: colorSpace,
                                  bitmapInfo: bitmapInfo) else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage()
    }
}

// MARK: - 帧特征与垂直位移匹配

/// 将每一帧压缩为紧凑的灰度行采样（避开右侧滚动条）和行纹理能量，用于毫秒级精确匹配。
private struct FrameSignature {
    static let coarseBuckets = 32

    let height: Int
    let sampleCols: Int
    /// 每行 sampleCols 个亮度值（按行连续存储）
    let luma: [UInt8]
    /// 每行 32 桶均值（用于快速粗搜索）
    let coarse: [UInt8]
    /// 每行水平+垂直梯度能量（用于区分文字/内容行与纯色空白行）
    let detail: [Float]

    init(bgraBase: UnsafePointer<UInt8>, width: Int, height: Int, bytesPerRow: Int) {
        self.height = height
        // 跳过左侧细边框与右侧 macOS 滚动条，避免滚动条移动干扰匹配
        let leftMargin = min(6, width / 16)
        let rightMargin = min(max(20, width / 24), width / 7)
        let innerW = max(16, width - leftMargin - rightMargin)
        let cols = min(innerW, 256)
        self.sampleCols = cols

        var colOffsets = [Int](repeating: 0, count: cols)
        if cols == 1 {
            colOffsets[0] = leftMargin * 4
        } else {
            let span = innerW - 1
            for i in 0..<cols {
                let x = leftMargin + (i * span) / (cols - 1)
                colOffsets[i] = x * 4
            }
        }

        var luma = [UInt8](repeating: 0, count: height * cols)
        var coarse = [UInt8](repeating: 0, count: height * FrameSignature.coarseBuckets)
        var detail = [Float](repeating: 0, count: height)

        let buckets = FrameSignature.coarseBuckets
        for y in 0..<height {
            let srcRow = bgraBase.advanced(by: y * bytesPerRow)
            let dstOffset = y * cols
            var hGradSum = 0
            var prevL = 0
            for i in 0..<cols {
                let px = srcRow.advanced(by: colOffsets[i])
                // BGRA -> 亮度 (0.299 R + 0.587 G + 0.114 B)
                let b = Int(px[0])
                let g = Int(px[1])
                let r = Int(px[2])
                let lum = (77 * r + 150 * g + 29 * b) >> 8
                luma[dstOffset + i] = UInt8(lum)
                if i > 0 { hGradSum += abs(lum - prevL) }
                prevL = lum
            }

            let coarseOffset = y * buckets
            for b in 0..<buckets {
                let cStart = (b * cols) / buckets
                let cEnd = max(cStart + 1, ((b + 1) * cols) / buckets)
                var sum = 0
                for i in cStart..<cEnd {
                    sum += Int(luma[dstOffset + i])
                }
                coarse[coarseOffset + b] = UInt8(sum / (cEnd - cStart))
            }

            let hEnergy = cols > 1 ? Float(hGradSum) / Float(cols - 1) : 0
            var vEnergy: Float = 0
            if y > 0 {
                let prevOffset = (y - 1) * cols
                var vSum = 0
                for i in stride(from: 0, to: cols, by: 2) {
                    vSum += abs(Int(luma[dstOffset + i]) - Int(luma[prevOffset + i]))
                }
                vEnergy = Float(vSum) / Float(max(1, (cols + 1) / 2))
            }
            detail[y] = hEnergy + vEnergy
        }

        self.luma = luma
        self.coarse = coarse
        self.detail = detail
    }
}

private enum FrameMatchResult {
    case unchanged
    case shifted(dy: Int, stickyTop: Int, stickyBottom: Int)
    case scrolledUp
    case lostTrack
}

private enum FrameMatcher {
    static func match(prev: FrameSignature, curr: FrameSignature,
                      lockedTop: Int?, lockedBottom: Int?) -> FrameMatchResult {
        let h = prev.height
        guard h == curr.height, prev.sampleCols == curr.sampleCols else { return .lostTrack }

        // 1. 先检查 dy = 0 的逐行差异，判断画面是否静止及是否存在固定顶栏/底栏
        var zeroDiff = [Float](repeating: 0, count: h)
        var changedCount = 0
        for y in 0..<h {
            let d = fullRowSAD(prev, y, curr, y)
            zeroDiff[y] = d
            if d > 2.5 { changedCount += 1 }
        }
        if changedCount < max(4, h / 100) {
            return .unchanged
        }

        let top: Int
        let bottom: Int
        if let lockedTop, let lockedBottom {
            top = lockedTop
            bottom = lockedBottom
        } else {
            let detected = detectStickyInsets(zeroDiff: zeroDiff, prevDetail: prev.detail, height: h)
            top = detected.top
            bottom = detected.bottom
        }

        let activeBottom = h - bottom
        guard activeBottom - top >= 48 else { return .lostTrack }

        // 2. 向下滚动搜索（curr[y] 匹配 prev[y + dy]）
        if let dy = findBestForwardShift(prev: prev, curr: curr, top: top, bottom: activeBottom) {
            return .shifted(dy: dy, stickyTop: top, stickyBottom: bottom)
        }

        // 3. 检测是否为向上回滚（互换 prev 与 curr 搜索）
        if findBestForwardShift(prev: curr, curr: prev, top: top, bottom: activeBottom,
                                maxFraction: 0.5) != nil {
            return .scrolledUp
        }

        return .lostTrack
    }

    /// 识别顶部固定导航栏与底部固定输入栏/状态栏：
    /// 仅当首尾连续不变区域包含实际文字/UI 纹理时才认定为固定栏，纯白留白不计入。
    private static func detectStickyInsets(zeroDiff: [Float], prevDetail: [Float], height: Int) -> (top: Int, bottom: Int) {
        let maxInset = Int(Double(height) * 0.32)
        let minInset = 16

        var sameTop = 0
        while sameTop < maxInset && zeroDiff[sameTop] <= 2.5 {
            sameTop += 1
        }
        var stickyTop = 0
        if sameTop >= minInset {
            var texturedCount = 0
            var lastTextured = -1
            for y in 0..<sameTop where prevDetail[y] > 3.0 {
                texturedCount += 1
                lastTextured = y
            }
            if texturedCount >= 6, lastTextured + 2 >= minInset {
                stickyTop = min(sameTop, lastTextured + 2)
            }
        }

        var sameBottom = 0
        while sameBottom < maxInset && zeroDiff[height - 1 - sameBottom] <= 2.5 {
            sameBottom += 1
        }
        var stickyBottom = 0
        if sameBottom >= minInset {
            let startY = height - sameBottom
            var texturedCount = 0
            var firstTextured = height
            for y in startY..<height where prevDetail[y] > 3.0 {
                texturedCount += 1
                if y < firstTextured { firstTextured = y }
            }
            let trimmed = height - firstTextured + 2
            if texturedCount >= 6, trimmed >= minInset {
                stickyBottom = min(sameBottom, trimmed)
            }
        }

        // 确保中间仍有足够的可滚动视口高度
        if height - stickyTop - stickyBottom < max(64, height / 3) {
            return (0, 0)
        }
        return (stickyTop, stickyBottom)
    }

    private static func findBestForwardShift(prev: FrameSignature, curr: FrameSignature,
                                             top: Int, bottom: Int,
                                             maxFraction: Double = 0.85) -> Int? {
        let activeH = bottom - top
        let minOverlap = max(32, Int(Double(activeH) * (1.0 - maxFraction)))
        let maxDy = activeH - minOverlap
        let minDy = 2
        guard maxDy >= minDy else { return nil }

        // 阶段一：步长 4 像素，使用 32 桶粗特征快速筛选
        var coarseCandidates: [(dy: Int, score: Float)] = []
        coarseCandidates.reserveCapacity((maxDy - minDy) / 4 + 2)

        for dy in stride(from: minDy, through: maxDy, by: 4) {
            let overlap = activeH - dy
            let samples = min(overlap, 48)
            var sum: Float = 0
            var textured = 0
            for s in 0..<samples {
                let k = (s * overlap) / samples
                let py = top + dy + k
                let cy = top + k
                let d = coarseRowSAD(prev, py, curr, cy)
                sum += min(d, 30.0)
                if prev.detail[py] > 2.5 || curr.detail[cy] > 2.5 {
                    textured += 1
                }
            }
            guard textured > 0 else { continue }
            let mean = sum / Float(samples)
            coarseCandidates.append((dy, mean))
        }

        guard !coarseCandidates.isEmpty else { return nil }
        coarseCandidates.sort { $0.score < $1.score }

        // 选取最多 6 个彼此间隔至少 12px 的候选峰值，避免重复排版造成的局部极小误导
        var seeds: [Int] = []
        for c in coarseCandidates {
            if seeds.allSatisfy({ abs($0 - c.dy) >= 12 }) {
                seeds.append(c.dy)
                if seeds.count >= 6 { break }
            }
        }

        // 阶段二：在候选峰值 ±5px 范围内（以及 2..<16 的小位移区）做逐像素全列精匹配
        var tested = Set<Int>()
        var fineCandidates: [Int] = []
        for dy in minDy..<min(16, maxDy + 1) {
            if tested.insert(dy).inserted { fineCandidates.append(dy) }
        }
        for seed in seeds {
            let lo = max(minDy, seed - 5)
            let hi = min(maxDy, seed + 5)
            for dy in lo...hi where tested.insert(dy).inserted {
                fineCandidates.append(dy)
            }
        }

        var bestDy: Int?
        var bestScore: Float = .greatestFiniteMagnitude

        for dy in fineCandidates {
            let overlap = activeH - dy
            let rowStep = overlap > 240 ? 2 : 1
            if let score = evaluateShift(prev: prev, curr: curr, top: top, activeH: activeH, dy: dy, rowStep: rowStep),
               score < bestScore {
                bestScore = score
                bestDy = dy
            }
        }

        // 阶段三：在最佳位移 ±4px 内逐行（rowStep = 1）精修，消除隔行采样可能带来的 1px 奇偶对齐误差
        guard let candidate = bestDy else { return nil }
        var refinedDy: Int?
        var refinedScore: Float = .greatestFiniteMagnitude
        let lo = max(minDy, candidate - 4)
        let hi = min(maxDy, candidate + 4)
        for dy in lo...hi {
            if let score = evaluateShift(prev: prev, curr: curr, top: top, activeH: activeH, dy: dy, rowStep: 1),
               score < refinedScore {
                refinedScore = score
                refinedDy = dy
            }
        }
        return refinedDy
    }

    private static func evaluateShift(prev: FrameSignature, curr: FrameSignature,
                                      top: Int, activeH: Int, dy: Int, rowStep: Int) -> Float? {
        let overlap = activeH - dy
        var sampleCount = 0
        var clampedSum: Float = 0
        var inliers = 0

        var detailCount = 0
        var detailSum: Float = 0
        var detailInliers = 0

        var k = 0
        while k < overlap {
            let py = top + dy + k
            let cy = top + k
            let d = fullRowSAD(prev, py, curr, cy)
            sampleCount += 1
            let c = min(d, 25.0)
            clampedSum += c
            if d < 8.0 { inliers += 1 }

            if prev.detail[py] > 2.5 || curr.detail[cy] > 2.5 {
                detailCount += 1
                detailSum += c
                if d < 9.5 { detailInliers += 1 }
            }
            k += rowStep
        }

        guard sampleCount > 0, detailCount >= max(4, sampleCount / 25) else { return nil }
        let overallSAD = clampedSum / Float(sampleCount)
        let detailSAD = detailSum / Float(detailCount)
        let inlierRatio = Float(inliers) / Float(sampleCount)
        let detailInlierRatio = Float(detailInliers) / Float(detailCount)

        guard overallSAD < 6.5, detailSAD < 9.5,
              inlierRatio >= 0.78, detailInlierRatio >= 0.72 else { return nil }

        // 同分时轻微偏好更小位移（更大重叠区）
        return detailSAD * 0.65 + overallSAD * 0.35 + Float(dy) * 0.0005
    }

    private static func coarseRowSAD(_ a: FrameSignature, _ ay: Int,
                                     _ b: FrameSignature, _ by: Int) -> Float {
        let n = FrameSignature.coarseBuckets
        let ao = ay * n
        let bo = by * n
        var sum = 0
        for i in 0..<n {
            sum += abs(Int(a.coarse[ao + i]) - Int(b.coarse[bo + i]))
        }
        return Float(sum) / Float(n)
    }

    private static func fullRowSAD(_ a: FrameSignature, _ ay: Int,
                                   _ b: FrameSignature, _ by: Int) -> Float {
        let n = a.sampleCols
        let ao = ay * n
        let bo = by * n
        var sum = 0
        for i in 0..<n {
            sum += abs(Int(a.luma[ao + i]) - Int(b.luma[bo + i]))
        }
        return Float(sum) / Float(n)
    }
}

// MARK: - 自动滚动（模拟滚轮向下滚动，用户移动鼠标或滚到底部自动停止）

@MainActor
private final class AutoScroller {
    private let targetQuartzPoint: CGPoint
    private let stepPixels: Int32
    private let onTick: () -> Void
    private let onUserInterrupted: () -> Void

    private var task: Task<Void, Never>?
    private var clickMonitor: Any?

    init(screen: NSScreen, rect: CGRect,
         onTick: @escaping () -> Void,
         onUserInterrupted: @escaping () -> Void) {
        let global = rect.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        self.targetQuartzPoint = CGPoint(x: global.midX, y: primaryHeight - global.midY)
        self.stepPixels = Int32(min(max(Int(rect.height * 0.32), 120), 260))
        self.onTick = onTick
        self.onUserInterrupted = onUserInterrupted
    }

    func start() {
        stop()
        // 把光标移到选区中心，确保滚轮事件发送到目标滚动视图
        CGWarpMouseCursorPosition(targetQuartzPoint)

        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.onUserInterrupted() }
        }

        task = Task { @MainActor [weak self] in
            // 等光标位置稳定后记录基准点
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            let anchorMouse = NSEvent.mouseLocation
            while !Task.isCancelled {
                guard let self else { return }
                // 用户手动把鼠标移开时，自动暂停避免抢鼠标
                let mouse = NSEvent.mouseLocation
                if hypot(mouse.x - anchorMouse.x, mouse.y - anchorMouse.y) > 40 {
                    self.onUserInterrupted()
                    return
                }
                await self.sendSmoothScrollDown()
                guard !Task.isCancelled else { return }
                // 等页面渲染和采帧拼接完成
                try? await Task.sleep(nanoseconds: 280_000_000)
                guard !Task.isCancelled else { return }
                self.onTick()
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
            self.clickMonitor = nil
        }
    }

    private func sendSmoothScrollDown() async {
        let subSteps = 4
        let perStep = -max(Int32(15), stepPixels / Int32(subSteps))
        let source = CGEventSource(stateID: .combinedSessionState)
        for _ in 0..<subSteps {
            guard !Task.isCancelled else { return }
            if let event = CGEvent(scrollWheelEvent2Source: source,
                                   units: .pixel,
                                   wheelCount: 1,
                                   wheel1: perStep,
                                   wheel2: 0,
                                   wheel3: 0) {
                event.post(tap: .cghidEventTap)
            }
            try? await Task.sleep(nanoseconds: 22_000_000)
        }
    }
}

// MARK: - 选区虚线边框

private final class ScrollDashedBorderView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), xRadius: 3, yRadius: 3)
        path.lineWidth = 2
        path.setLineDash([6, 4], count: 2, phase: 0)
        NSColor.controlAccentColor.setStroke()
        path.stroke()
    }
}

// MARK: - 滚动截屏悬浮控制条

private final class ScrollCaptureHUD: NSPanel {
    private var onAutoScroll: (() -> Void)?
    private var onCancel: (() -> Void)?
    private var onFinish: (() -> Void)?

    private let sizeLabel = NSTextField(labelWithString: "准备中…")
    private let hintLabel = NSTextField(labelWithString: "向下滚动页面，或点「自动滚动」")
    private var autoScrollButton: FirstMouseButton!

    static func make(onAutoScroll: @escaping () -> Void,
                     onCancel: @escaping () -> Void,
                     onFinish: @escaping () -> Void) -> ScrollCaptureHUD {
        let panel = ScrollCaptureHUD(contentRect: NSRect(x: 0, y: 0, width: 450, height: 48),
                                     styleMask: [.borderless, .nonactivatingPanel],
                                     backing: .buffered, defer: false)
        panel.onAutoScroll = onAutoScroll
        panel.onCancel = onCancel
        panel.onFinish = onFinish
        panel.configure()
        return panel
    }

    override var canBecomeKey: Bool { false }

    private func configure() {
        isFloatingPanel = true
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let background = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
        background.material = .hudWindow
        background.state = .active
        background.blendingMode = .behindWindow
        background.wantsLayer = true
        background.layer?.cornerRadius = 10
        background.layer?.masksToBounds = true
        contentView = background

        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        dot.layer?.cornerRadius = 4.5
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.widthAnchor.constraint(equalToConstant: 9).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 9).isActive = true
        let blink = CABasicAnimation(keyPath: "opacity")
        blink.fromValue = 1
        blink.toValue = 0.25
        blink.duration = 0.85
        blink.autoreverses = true
        blink.repeatCount = .infinity
        dot.layer?.add(blink, forKey: "blink")

        sizeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        sizeLabel.textColor = .labelColor

        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textColumn = NSStackView(views: [sizeLabel, hintLabel])
        textColumn.orientation = .vertical
        textColumn.alignment = .leading
        textColumn.spacing = 1
        textColumn.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textColumn.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        autoScrollButton = FirstMouseButton(title: "自动滚动", target: self, action: #selector(autoScrollTapped))
        autoScrollButton.bezelStyle = .rounded
        autoScrollButton.controlSize = .small
        autoScrollButton.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: "自动滚动")
        autoScrollButton.imagePosition = .imageLeading
        autoScrollButton.toolTip = "自动向下滚动页面（需要辅助功能权限）"
        autoScrollButton.setContentHuggingPriority(.required, for: .horizontal)
        autoScrollButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let cancelButton = FirstMouseButton(title: "", target: self, action: #selector(cancelTapped))
        cancelButton.bezelStyle = .rounded
        cancelButton.controlSize = .small
        cancelButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "取消")
        cancelButton.imagePosition = .imageOnly
        cancelButton.toolTip = "取消 (Esc)"
        cancelButton.setContentHuggingPriority(.required, for: .horizontal)
        cancelButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let finishButton = FirstMouseButton(title: "完成", target: self, action: #selector(finishTapped))
        finishButton.bezelStyle = .rounded
        finishButton.controlSize = .small
        finishButton.bezelColor = .controlAccentColor
        finishButton.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "完成")
        finishButton.imagePosition = .imageLeading
        finishButton.toolTip = "完成并复制到剪贴板（也可以再按一次截图快捷键）"
        finishButton.setContentHuggingPriority(.required, for: .horizontal)
        finishButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let row = NSStackView(views: [dot, textColumn, autoScrollButton, cancelButton, finishButton])
        row.orientation = .horizontal
        row.spacing = 8
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(row)

        NSLayoutConstraint.activate([
            row.centerYAnchor.constraint(equalTo: background.centerYAnchor),
            row.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -10),
        ])
    }

    func updateSize(width: Int, height: Int) {
        sizeLabel.stringValue = "\(width) × \(height) px"
    }

    func setHint(_ text: String) {
        hintLabel.stringValue = text
    }

    func setAutoScrolling(_ active: Bool) {
        autoScrollButton.title = active ? "停止自动" : "自动滚动"
        let symbol = active ? "pause.circle.fill" : "arrow.down.circle"
        autoScrollButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: autoScrollButton.title)
        autoScrollButton.bezelColor = active ? .systemOrange : nil
    }

    @objc private func autoScrollTapped() { onAutoScroll?() }
    @objc private func cancelTapped() { onCancel?() }
    @objc private func finishTapped() { onFinish?() }
}

// MARK: - 实时长图预览小窗

private final class ScrollPreviewPanel: NSPanel {
    private let previewView = ScrollPreviewView()

    static func make(frame: NSRect) -> ScrollPreviewPanel {
        let panel = ScrollPreviewPanel(contentRect: frame,
                                       styleMask: [.borderless, .nonactivatingPanel],
                                       backing: .buffered, defer: false)
        panel.configure()
        return panel
    }

    override var canBecomeKey: Bool { false }

    private func configure() {
        isFloatingPanel = true
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let bg = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
        bg.material = .hudWindow
        bg.state = .active
        bg.blendingMode = .behindWindow
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 8
        bg.layer?.masksToBounds = true
        bg.layer?.borderWidth = 1
        bg.layer?.borderColor = NSColor.separatorColor.cgColor

        previewView.frame = bg.bounds.insetBy(dx: 4, dy: 4)
        previewView.autoresizingMask = [.width, .height]
        previewView.wantsLayer = true
        previewView.layer?.cornerRadius = 5
        previewView.layer?.masksToBounds = true
        bg.addSubview(previewView)
        contentView = bg
    }

    func update(snapshot: PreviewSnapshot) {
        previewView.snapshot = snapshot
    }
}

private final class ScrollPreviewView: NSView {
    var snapshot: PreviewSnapshot? {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext,
              let snapshot, snapshot.totalPixelWidth > 0 else { return }

        NSColor.black.withAlphaComponent(0.18).setFill()
        ctx.fill(bounds)

        var strips: [CGImage] = []
        if let header = snapshot.header { strips.append(header) }
        strips.append(contentsOf: snapshot.bodies)
        if let footer = snapshot.footer { strips.append(footer) }
        guard !strips.isEmpty else { return }

        // 按预览窗宽度等比缩放，超出高度时对齐底部以实时显示最新拼接部分
        let viewW = bounds.width
        let totalThumbH = strips.reduce(0) { $0 + $1.height }
        let thumbW = max(1, strips[0].width)
        let totalDisplayH = viewW * CGFloat(totalThumbH) / CGFloat(thumbW)

        var topY = totalDisplayH <= bounds.height ? bounds.height : totalDisplayH
        ctx.interpolationQuality = .medium
        for strip in strips {
            let h = viewW * CGFloat(strip.height) / CGFloat(max(1, strip.width))
            topY -= h
            let rect = CGRect(x: 0, y: topY, width: viewW, height: h)
            if rect.maxY >= 0 && rect.minY <= bounds.height {
                ctx.draw(strip, in: rect)
            }
        }
    }
}
