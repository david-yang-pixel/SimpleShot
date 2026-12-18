import AppKit
import ApplicationServices
import Carbon.HIToolbox
import NaturalLanguage

// MARK: - 读取其他应用中选中的文字

enum SelectedTextReader {
    private static var enabledAXApps: Set<pid_t> = []

    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// 弹出系统的“辅助功能”授权提示
    static func requestTrust() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 先用辅助功能接口读取；应用不支持时，再模拟 ⌘C 读取并恢复剪贴板
    @MainActor
    static func read(from app: NSRunningApplication) async -> String? {
        switch readViaAccessibility(app: app) {
        case .text(let text):
            return text
        case .empty:
            return nil
        case .unsupported:
            // 访达里拖动是在选文件，不要模拟 ⌘C
            if app.bundleIdentifier == "com.apple.finder" { return nil }
            return await readViaCopy()
        }
    }

    private enum AXResult {
        case text(String), empty, unsupported
    }

    private static func readViaAccessibility(app: NSRunningApplication) -> AXResult {
        let pid = app.processIdentifier
        // Chrome / Electron 等应用需要显式打开辅助功能树
        if !enabledAXApps.contains(pid) {
            let axApp = AXUIElementCreateApplication(pid)
            AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            enabledAXApps.insert(pid)
        }

        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.5)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return .unsupported }
        let element = focused as! AXUIElement
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &value)
        guard error == .success, let text = value as? String else { return .unsupported }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .empty : .text(text)
    }

    /// 选中文字在屏幕上的位置（Cocoa 全局坐标）；应用不支持时返回 nil
    static func selectionBounds() -> CGRect? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.5)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let element = focused as! AXUIElement
        var range: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &range) == .success,
              let range else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString,
                                                         range, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(value as! AXValue, .cgRect, &rect), rect.width > 1, rect.height > 1 else { return nil }
        // 辅助功能坐标原点在主屏左上角，转换为 Cocoa 坐标（左下角）
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// 模拟 ⌘C 读取选中文字，读完恢复原来的剪贴板内容
    @MainActor
    private static func readViaCopy() async -> String? {
        let pasteboard = NSPasteboard.general
        let saved: [[NSPasteboard.PasteboardType: Data]] = (pasteboard.pasteboardItems ?? []).map { item in
            var entry: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) { entry[type] = data }
            }
            return entry
        }
        let before = pasteboard.changeCount

        let source = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)

        // 最多等 0.3 秒看剪贴板有没有变化
        for _ in 0..<15 {
            try? await Task.sleep(nanoseconds: 20_000_000)
            if pasteboard.changeCount != before { break }
        }
        guard pasteboard.changeCount != before else { return nil }

        let types = pasteboard.types ?? []
        let text = types.contains(.fileURL) ? nil : pasteboard.string(forType: .string)

        // 恢复剪贴板
        pasteboard.clearContents()
        let items: [NSPasteboardItem] = saved.map { entry in
            let item = NSPasteboardItem()
            for (type, data) in entry { item.setData(data, forType: type) }
            return item
        }
        if !items.isEmpty { pasteboard.writeObjects(items) }
        return text
    }
}

// MARK: - 划词翻译：监听鼠标选中文字，选中外文时显示翻译图标

@MainActor
final class SelectionTranslator {
    static let shared = SelectionTranslator()

    private var monitors: [Any] = []
    private var downPoint: CGPoint = .zero
    private var iconPanel: SelectionIconPanel?
    private var popup: SelectionTranslatePanel?
    private var hideIconTask: Task<Void, Never>?

    var isRunning: Bool { !monitors.isEmpty }

    func applySetting() {
        if Settings.shared.selectionTranslateEnabled { start() } else { stop() }
    }

    func start() {
        guard monitors.isEmpty else { return }
        if !SelectedTextReader.isTrusted && !Settings.shared.accessibilityPromptShown {
            Settings.shared.accessibilityPromptShown = true
            askForAccessibility()
        }
        let mouse = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleMouse(event)
            }
        }
        let other = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .scrollWheel, .rightMouseDown]) { [weak self] event in
            MainActor.assumeIsolated {
                self?.hideIcon()
                if event.type == .keyDown && Int(event.keyCode) == kVK_Escape {
                    self?.popup?.close()
                }
            }
        }
        monitors = [mouse, other].compactMap { $0 }
    }

    func stop() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        hideIcon()
    }

    private func askForAccessibility() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "划词翻译需要“辅助功能”权限"
        alert.informativeText = """
            用来读取你在其他应用中选中的文字。SimpleShot 只在你选中文字时读取选中的内容，不会记录键盘输入。

            接下来系统会弹出提示，请在 系统设置 › 隐私与安全性 › 辅助功能 中打开 SimpleShot。\
            不想用划词翻译，可以在 SimpleShot 设置里关掉。
            """
        alert.addButton(withTitle: "去授权")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn {
            SelectedTextReader.requestTrust()
        }
    }

    // MARK: 鼠标事件（全局监听只会收到其他应用的事件）

    private func handleMouse(_ event: NSEvent) {
        let location = NSEvent.mouseLocation
        switch event.type {
        case .leftMouseDown:
            downPoint = location
            hideIcon()
            popup?.closeIfNotPinned()
        case .leftMouseUp:
            let down = downPoint
            let dragged = hypot(location.x - downPoint.x, location.y - downPoint.y) > 6
            guard dragged || event.clickCount >= 2 else { return }
            guard SelectedTextReader.isTrusted,
                  let app = NSWorkspace.shared.frontmostApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            Task { @MainActor in
                // 等目标应用更新好选区
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard let text = await SelectedTextReader.read(from: app),
                      SelectionTranslator.isForeign(text) else { return }
                self.showIcon(at: location, text: text,
                              selection: SelectionTranslator.selectionArea(down: down, up: location))
            }
        default:
            break
        }
    }

    /// 选中文字大致占据的区域：优先用辅助功能读到的实际位置；读不到就用按下/松开鼠标的位置估算
    static func selectionArea(down: CGPoint, up: CGPoint) -> CGRect {
        let lineHalf: CGFloat = 16
        var estimate = CGRect(x: min(down.x, up.x), y: min(down.y, up.y) - lineHalf,
                              width: abs(up.x - down.x), height: abs(up.y - down.y) + lineHalf * 2)
        if estimate.width < 1 { estimate = estimate.insetBy(dx: -60, dy: 0) } // 双击选词：左右各留一点
        // 实际位置要在鼠标附近才可信（个别应用会返回错误坐标）
        if let exact = SelectedTextReader.selectionBounds(),
           exact.insetBy(dx: -300, dy: -300).contains(up) {
            return exact.union(estimate)
        }
        return estimate
    }

    /// 只有选中的不是中文时才提供翻译
    static func isForeign(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, trimmed.count <= 5000 else { return false }
        let scalars = trimmed.unicodeScalars
        let letters = scalars.filter { CharacterSet.letters.contains($0) }.count
        guard letters > 0 else { return false } // 纯数字、符号不翻译
        // 有假名或韩文：日语 / 韩语
        if scalars.contains(where: { (0x3040...0x30FF).contains($0.value) || (0xAC00...0xD7AF).contains($0.value) }) {
            return true
        }
        let han = scalars.filter { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }.count
        if Double(han) / Double(letters) > 0.3 { return false }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(trimmed)
        if let lang = recognizer.dominantLanguage, lang == .simplifiedChinese || lang == .traditionalChinese {
            return false
        }
        return true
    }

    // MARK: 图标与浮窗

    private func showIcon(at point: CGPoint, text: String, selection: CGRect) {
        hideIcon()
        let panel = SelectionIconPanel.make { [weak self] in
            guard let self else { return }
            // 以被点击的图标为基准定位浮窗
            let anchor = self.iconPanel?.frame ?? CGRect(origin: point, size: .zero)
            self.hideIcon()
            self.showPopup(text: text, anchor: anchor, avoiding: selection)
        }
        panel.show(near: point)
        iconPanel = panel
        hideIconTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if !Task.isCancelled { self?.hideIcon() }
        }
    }

    private func hideIcon() {
        hideIconTask?.cancel()
        hideIconTask = nil
        iconPanel?.orderOut(nil)
        iconPanel = nil
    }

    private func showPopup(text: String, anchor: CGRect, avoiding selection: CGRect) {
        popup?.close()
        let panel = SelectionTranslatePanel.make(source: text)
        panel.onClose = { [weak self, weak panel] in
            if self?.popup === panel { self?.popup = nil }
        }
        popup = panel
        panel.show(anchor: anchor, avoiding: selection)
    }
}

// MARK: - 选中文字后出现的小图标

/// 在非活动窗口上第一次点击就生效的按钮
final class FirstMouseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class SelectionIconPanel: NSPanel {
    private var onClick: (() -> Void)?

    static func make(onClick: @escaping () -> Void) -> SelectionIconPanel {
        let panel = SelectionIconPanel(contentRect: NSRect(x: 0, y: 0, width: 30, height: 30),
                                       styleMask: [.borderless, .nonactivatingPanel],
                                       backing: .buffered, defer: false)
        panel.onClick = onClick
        panel.configure()
        return panel
    }

    private func configure() {
        isFloatingPanel = true
        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        let button = FirstMouseButton(frame: NSRect(x: 0, y: 0, width: 30, height: 30))
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 8
        button.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        button.image = NSImage(systemSymbolName: "translate", accessibilityDescription: "翻译")
        button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        button.contentTintColor = .white
        button.toolTip = "翻译选中的文字"
        button.target = self
        button.action = #selector(clicked)
        contentView = button
    }

    override var canBecomeKey: Bool { false }

    @objc private func clicked() { onClick?() }

    func show(near point: CGPoint) {
        var origin = CGPoint(x: point.x + 8, y: point.y - 8 - frame.height)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) {
            let visible = screen.visibleFrame
            origin.x = min(max(origin.x, visible.minX), visible.maxX - frame.width)
            origin.y = min(max(origin.y, visible.minY), visible.maxY - frame.height)
        }
        setFrameOrigin(origin)
        orderFrontRegardless()
    }
}

// MARK: - 划词翻译浮窗

final class SelectionTranslatePanel: NSPanel {
    var onClose: (() -> Void)?
    private var sourceText = ""
    private var sourceScroll: NSScrollView!
    private var sourceView: NSTextView!
    private var sourceHeightConstraint: NSLayoutConstraint!
    private let directionLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let copyButton = NSButton(title: "复制译文", target: nil, action: nil)
    private var bar: NSStackView!
    private var resultView: NSTextView!
    private var scrollView: NSScrollView!
    private var runner: TranslationRunner?
    private var translation = ""

    /// 被点击的翻译图标、选中原文的位置，以及所在屏幕的可用区域（用于摆放浮窗）
    private var anchor: CGRect = .zero
    private var selection: CGRect = .zero
    private var visibleArea = CGRect(x: 0, y: 0, width: 10000, height: 10000)
    /// 最近一次由程序设置的窗口位置；与当前位置不同说明用户拖动或缩放过浮窗
    private var placedFrame: CGRect = .null

    private static let sourceFont = NSFont.systemFont(ofSize: 12)
    private static let resultFont = NSFont.systemFont(ofSize: 15)
    /// 原文最多显示几行，超出部分在原文框里滚动查看，把空间留给译文
    private static let sourceMaxLines: CGFloat = 3
    private static let topInset: CGFloat = 30
    private static let sideInset: CGFloat = 16
    private static let bottomInset: CGFloat = 12
    private static let screenMargin: CGFloat = 8
    /// 译文太长时浮窗最多加宽到这个宽度
    private static let maxPanelWidth: CGFloat = 720

    static func make(source: String) -> SelectionTranslatePanel {
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let panel = SelectionTranslatePanel(
            contentRect: NSRect(x: 0, y: 0, width: preferredWidth(for: text), height: 200),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.sourceText = text
        panel.configure()
        return panel
    }

    /// 原文越长，浮窗越宽，长段译文读起来更舒服
    private static func preferredWidth(for text: String) -> CGFloat {
        switch text.count {
        case ..<200: return 380
        case ..<600: return 460
        default: return 560
        }
    }

    private func configure() {
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        minSize = NSSize(width: 280, height: 140)
        buildUI()
    }

    private func buildUI() {
        let background = NSVisualEffectView()
        background.material = .popover
        background.state = .active
        background.blendingMode = .behindWindow
        contentView = background

        // 原文：最多显示几行，更长的在框内滚动（不再每段占一行把译文挤出屏幕）
        sourceScroll = NSTextView.scrollableTextView()
        sourceScroll.drawsBackground = false
        sourceScroll.borderType = .noBorder
        sourceScroll.autohidesScrollers = true
        sourceView = sourceScroll.documentView as? NSTextView
        sourceView.drawsBackground = false
        sourceView.isEditable = false
        sourceView.isSelectable = true
        sourceView.textContainerInset = .zero
        sourceView.textContainer?.lineFragmentPadding = 0
        _ = sourceView.layoutManager // 用 TextKit 1 排版，与 textHeight 的测量方式一致
        sourceView.string = sourceText
        sourceView.font = Self.sourceFont
        sourceView.textColor = .secondaryLabelColor

        directionLabel.font = .systemFont(ofSize: 11, weight: .medium)
        directionLabel.textColor = .tertiaryLabelColor
        directionLabel.lineBreakMode = .byTruncatingTail
        directionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        scrollView = NSTextView.scrollableTextView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.autohidesScrollers = true
        resultView = scrollView.documentView as? NSTextView
        _ = resultView.layoutManager // 同上：TextKit 1
        resultView.drawsBackground = false
        resultView.isEditable = false
        resultView.isSelectable = true
        resultView.font = Self.resultFont
        resultView.textContainerInset = NSSize(width: 0, height: 2)
        resultView.textContainer?.lineFragmentPadding = 0

        spinner.style = .spinning
        spinner.controlSize = .small
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        copyButton.bezelStyle = .rounded
        copyButton.controlSize = .small
        copyButton.target = self
        copyButton.action = #selector(copyTranslation)
        copyButton.isEnabled = false

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        bar = NSStackView(views: [spinner, statusLabel, spacer, copyButton])
        bar.orientation = .horizontal
        bar.spacing = 6

        // 从上到下：原文（固定高度）、翻译方向、译文（占满剩余空间）、底栏
        for view in [sourceScroll!, directionLabel, scrollView!, bar!] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            background.addSubview(view)
        }
        sourceHeightConstraint = sourceScroll.heightAnchor.constraint(equalToConstant: 16)
        let inset = Self.sideInset
        NSLayoutConstraint.activate([
            sourceScroll.topAnchor.constraint(equalTo: background.topAnchor, constant: Self.topInset),
            sourceScroll.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: inset),
            sourceScroll.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -inset),
            sourceHeightConstraint,
            directionLabel.topAnchor.constraint(equalTo: sourceScroll.bottomAnchor, constant: 10),
            directionLabel.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: inset),
            directionLabel.trailingAnchor.constraint(lessThanOrEqualTo: background.trailingAnchor, constant: -inset),
            scrollView.topAnchor.constraint(equalTo: directionLabel.bottomAnchor, constant: 6),
            scrollView.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: inset),
            scrollView.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -inset),
            scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 24),
            bar.topAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: 6),
            bar.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: inset),
            bar.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -inset),
            bar.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -Self.bottomInset),
        ])
    }

    // MARK: 尺寸

    /// 文字在给定宽度下排版后的高度（与 NSTextView 相同的排版方式）
    private static func textHeight(_ string: String, font: NSFont, width: CGFloat) -> CGFloat {
        guard !string.isEmpty, width > 0 else { return 0 }
        let storage = NSTextStorage(string: string, attributes: [.font: font])
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        let layout = NSLayoutManager()
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        return ceil(layout.usedRect(for: container).height)
    }

    /// 浮窗为某个宽度时，文字区的可用宽度（扣掉常显滚动条的宽度）
    private func textWidth(forPanelWidth width: CGFloat) -> CGFloat {
        var textWidth = width - 2 * Self.sideInset
        if NSScroller.preferredScrollerStyle == .legacy {
            textWidth -= NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        }
        return max(textWidth, 40)
    }

    private func fullSourceHeight(forPanelWidth width: CGFloat) -> CGFloat {
        Self.textHeight(sourceText, font: Self.sourceFont, width: textWidth(forPanelWidth: width))
    }

    /// 原文框的高度：最多 sourceMaxLines 行
    private func sourceHeight(forPanelWidth width: CGFloat) -> CGFloat {
        let lineHeight = ceil(NSLayoutManager().defaultLineHeight(for: Self.sourceFont))
        return min(max(fullSourceHeight(forPanelWidth: width), lineHeight), lineHeight * Self.sourceMaxLines)
    }

    /// 完整显示译文（或错误信息）所需的高度
    private func resultHeight(forPanelWidth width: CGFloat) -> CGFloat {
        let text = Self.textHeight(resultView.string, font: resultView.font ?? Self.resultFont,
                                   width: textWidth(forPanelWidth: width))
        return max(text + 6, 24)
    }

    /// 原文、译文两块文字以外的高度：标题栏、翻译方向、底栏和间距
    private var chromeHeight: CGFloat {
        Self.topInset + 10 + directionLabel.intrinsicContentSize.height + 6 + 6
            + bar.fittingSize.height + Self.bottomInset
    }

    private func panelHeight(width: CGFloat, resultHeight: CGFloat) -> CGFloat {
        max(chromeHeight + sourceHeight(forPanelWidth: width) + resultHeight, minSize.height)
    }

    // MARK: 摆放

    /// 浮窗在被点击图标的右侧，并且完全避开选中的原文：
    /// 优先放在原文上方，其次下方，再其次原文右侧、左侧；
    /// 都放不下（例如选中了一大段文字）时，放在挡住原文最少的位置
    private func placement(for size: CGSize) -> CGPoint {
        let gap: CGFloat = 6
        let area = visibleArea.insetBy(dx: Self.screenMargin, dy: Self.screenMargin)
        let besideY = selection.midY - size.height / 2
        let candidates = [
            CGPoint(x: anchor.maxX + gap, y: max(anchor.maxY, selection.maxY) + gap),               // 上方
            CGPoint(x: anchor.maxX + gap, y: min(anchor.minY, selection.minY) - gap - size.height), // 下方
            CGPoint(x: max(anchor.maxX, selection.maxX) + gap, y: besideY),                         // 右侧
            CGPoint(x: selection.minX - gap - size.width, y: besideY),                              // 左侧
        ].map { clamp($0, size: size, in: area) }
        func covered(_ origin: CGPoint) -> CGFloat {
            let overlap = CGRect(origin: origin, size: size).intersection(selection)
            return overlap.isNull ? 0 : overlap.width * overlap.height
        }
        if let clear = candidates.first(where: { covered($0) == 0 }) { return clear }
        return candidates.min { covered($0) < covered($1) } ?? candidates[0]
    }

    /// 让浮窗完整落在屏幕可用区域内
    private func clamp(_ origin: CGPoint, size: CGSize, in area: CGRect) -> CGPoint {
        CGPoint(x: max(min(origin.x, area.maxX - size.width), area.minX),
                y: max(min(origin.y, area.maxY - size.height), area.minY))
    }

    private func setPlacedFrame(_ rect: CGRect) {
        setFrame(rect, display: true, animate: false)
        placedFrame = frame
    }

    /// 用户是否拖动或缩放过浮窗
    private var userAdjusted: Bool {
        guard !placedFrame.isNull else { return false }
        return abs(frame.minX - placedFrame.minX) > 1 || abs(frame.minY - placedFrame.minY) > 1
            || abs(frame.width - placedFrame.width) > 1 || abs(frame.height - placedFrame.height) > 1
    }

    func show(anchor: CGRect, avoiding selection: CGRect) {
        self.anchor = anchor
        self.selection = selection
        let center = CGPoint(x: anchor.midX, y: anchor.midY)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main {
            visibleArea = screen.visibleFrame
        }
        let width = min(frame.width, visibleArea.width - 2 * Self.screenMargin)
        let compactSource = sourceHeight(forPanelWidth: width)
        sourceHeightConstraint.constant = compactSource
        let size = CGSize(width: width, height: panelHeight(width: width, resultHeight: 40))
        setPlacedFrame(CGRect(origin: placement(for: size), size: size))
        orderFrontRegardless()
        if fullSourceHeight(forPanelWidth: width) > compactSource + 1 {
            sourceScroll.flashScrollers() // 提示原文框可以滚动
        }
        startTranslation()
    }

    /// 译文出来后调整浮窗：高度尽量完整显示译文（最高到屏幕可用高度，超出可滚动），
    /// 仍然放不下就加宽；然后按新尺寸重新摆放，继续避开原文
    private func fitToContent() {
        let area = visibleArea.insetBy(dx: Self.screenMargin, dy: Self.screenMargin)
        let maxHeight = area.height
        let adjusted = userAdjusted
        var width = min(frame.width, area.width)
        var needed = panelHeight(width: width, resultHeight: resultHeight(forPanelWidth: width))
        if !adjusted {
            let widest = max(min(Self.maxPanelWidth, area.width), width)
            while needed > maxHeight && width < widest {
                width = min(width + 80, widest)
                needed = panelHeight(width: width, resultHeight: resultHeight(forPanelWidth: width))
            }
        }
        sourceHeightConstraint.constant = sourceHeight(forPanelWidth: width)
        let height = adjusted ? max(needed, frame.height) : needed // 用户拉大过就不缩回去
        let size = CGSize(width: width, height: min(height, maxHeight))
        let origin = adjusted
            ? clamp(CGPoint(x: frame.minX, y: frame.maxY - size.height), size: size, in: area) // 用户挪过：保持顶边
            : placement(for: size)
        setPlacedFrame(CGRect(origin: origin, size: size))
    }

    // MARK: 翻译

    private func startTranslation() {
        guard let content = contentView else { return }
        let runner = TranslationRunner(hostView: content)
        self.runner = runner
        spinner.startAnimation(nil)
        let start = Date()
        runner.translate(sourceText, onStart: { [weak self] plan in
            self?.directionLabel.stringValue = plan.direction
            self?.statusLabel.stringValue = plan.busyText
        }, completion: { [weak self] result in
            guard let self else { return }
            self.spinner.stopAnimation(nil)
            self.spinner.isHidden = true
            switch result {
            case .success(let text):
                self.translation = text
                self.resultView.string = text
                self.copyButton.isEnabled = true
                self.statusLabel.stringValue = String(format: "用时 %.1f 秒 · Esc 关闭", Date().timeIntervalSince(start))
            case .failure(let error):
                self.statusLabel.stringValue = "翻译失败"
                self.resultView.string = error.localizedDescription
                self.resultView.textColor = .systemRed
            }
            self.fitToContent()
        })
    }

    @objc private func copyTranslation() {
        guard !translation.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(translation, forType: .string)
        statusLabel.stringValue = "✓ 已复制"
    }

    /// 点击浮窗外部时关闭（鼠标在浮窗上时不关）
    func closeIfNotPinned() {
        if !frame.contains(NSEvent.mouseLocation) { close() }
    }

    override func cancelOperation(_ sender: Any?) {
        close()
    }

    override func close() {
        super.close()
        onClose?()
        onClose = nil
    }
}
