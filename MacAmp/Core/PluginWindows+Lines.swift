import Cocoa

/// Scrollable line list rendered in the skin's playlist palette (`PLEDIT.TXT`) for plug-in windows, with the
/// plug-in's control bars (`window.controls`) above and below it.
final class PluginLinesView: NSView {
    var onClick: ((Int) -> Void)? {
        get { documentView.onClick }
        set { documentView.onClick = newValue }
    }

    var lines: [String] { documentView.lines }
    var selectedLine: Int? { documentView.selectedIndex }

    var style: PluginWindowStyle {
        get { documentView.style }
        set {
            documentView.style = newValue
            documentView.resize(to: scrollView.contentSize.width)
            documentView.needsDisplay = true
        }
    }

    let controls = PluginControlsModel()
    private let scrollView = NSScrollView()
    private let documentView = PluginLinesDocumentView()
    private lazy var topBar = ScaledHostingContent(PluginControlBar(model: controls, bar: .top), insideScaledFrame: true)
    private lazy var bottomBar = ScaledHostingContent(PluginControlBar(model: controls, bar: .bottom), insideScaledFrame: true)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        scrollView.contentView = PluginLinesClipView()
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.verticalScroller = PluginLinesScroller()
        scrollView.hasVerticalScroller = true
        scrollView.documentView = documentView
        addSubview(scrollView)
        addSubview(topBar)
        addSubview(bottomBar)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        // The bars take their height from the list, as the Library's search row and buttons do
        let top = controls.has(.top) ? PluginControl.Constants.barHeight : 0
        let bottom = controls.has(.bottom) ? PluginControl.Constants.barHeight : 0
        topBar.isHidden = top == 0
        bottomBar.isHidden = bottom == 0
        topBar.frame = NSRect(x: 0, y: bounds.height - top, width: bounds.width, height: top)
        bottomBar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: bottom)
        scrollView.frame = NSRect(x: 0, y: bottom, width: bounds.width, height: max(0, bounds.height - top - bottom))
        documentView.resize(to: scrollView.contentSize.width)
    }

    func setControls(_ controls: [PluginControl]) {
        self.controls.set(controls)
        needsLayout = true
    }

    func setLines(_ lines: [String]) {
        documentView.setLines(lines)
    }

    func selectLine(_ index: Int?) {
        documentView.select(index)
    }
}

/// Draws the whole visible list again on every scroll, not just the strip scrolled in. In a scaled window (1.5×: 413 pt
/// for 275 px) the list's layer pixels don't match the screen's, so each strip's edge stayed a see-through streak.
private final class PluginLinesClipView: NSClipView {
    override func scroll(to newOrigin: NSPoint) {
        super.scroll(to: newOrigin)
        documentView?.setNeedsDisplay(documentVisibleRect.insetBy(dx: 0, dy: -1)) // a row past each edge: seams land unseen
        (superview as? NSScrollView)?.verticalScroller?.needsDisplay = true // its thumb follows this offset
    }
}

/// The playlist's scrollbar: PLEDIT.BMP groove and thumb (pressed while dragged), always there, the thumb only when the
/// lines don't fit. The playlist's up/down buttons don't fit in the GEN frame.
private final class PluginLinesScroller: NSScroller {
    private typealias Layout = AppConstants.Playlist.Layout
    private var isDragging = false { didSet { needsDisplay = true } }

    override class var isCompatibleWithOverlayScrollers: Bool { false }
    override class func scrollerWidth(for controlSize: NSControl.ControlSize, scrollerStyle: NSScroller.Style) -> CGFloat {
        Layout.scrollbarThumbWidth
    }
    override var isFlipped: Bool { true }
    // Whole, never a strip: NSScroller invalidates its own (unused) proportional knob, whose edge left a see-through seam
    override func setNeedsDisplay(_ invalidRect: NSRect) { super.setNeedsDisplay(bounds) }

    private var scrollView: NSScrollView? { superview as? NSScrollView }
    /// How far the list can scroll (0: it fits, no thumb)
    private var maxOffset: CGFloat {
        guard let scrollView, let document = scrollView.documentView else { return 0 }
        return max(0, document.frame.height - scrollView.contentView.bounds.height)
    }
    private var canScroll: Bool { maxOffset > 0 }
    private var travel: CGFloat { max(1, bounds.height - Layout.scrollbarThumbHeight) }
    /// From the list's own offset: `doubleValue` lags when the lines scroll before the window is laid out
    private var thumbY: CGFloat {
        guard let clip = scrollView?.contentView, canScroll else { return 0 }
        return min(1, max(0, clip.bounds.minY / maxOffset)) * travel
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let groove = SpriteCatalog.plScrollGroove.rect
        if let image = SkinManager.shared.image(for: SpriteCatalog.plScrollGroove) {
            ctx.drawTiledVertical(image: image, x: 0, from: 0, to: bounds.height, width: groove.width, height: groove.height)
        }
        let thumb = isDragging ? SpriteCatalog.plScrollHandleSelected : SpriteCatalog.plScrollHandle
        guard canScroll, let image = SkinManager.shared.image(for: thumb) else { return }
        ctx.drawSkinImage(image, in: NSRect(x: 0, y: thumbY.rounded(),
                                            width: Layout.scrollbarThumbWidth, height: Layout.scrollbarThumbHeight))
    }

    override func mouseDown(with event: NSEvent) {
        guard canScroll, let scrollView, let window else { return }
        let start = convert(event.locationInWindow, from: nil).y
        let thumbY = self.thumbY
        // The playlist's way: on the thumb the grab point stays, on the groove the thumb's centre jumps to the mouse
        let grab = (thumbY...thumbY + Layout.scrollbarThumbHeight).contains(start) ? start - thumbY : Layout.scrollbarThumbHeight / 2
        func follow(_ y: CGFloat) {
            let clip = scrollView.contentView
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: min(1, max(0, (y - grab) / travel)) * maxOffset))
            scrollView.reflectScrolledClipView(clip)
        }
        isDragging = true
        follow(start)
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]), next.type == .leftMouseDragged {
            follow(convert(next.locationInWindow, from: nil).y)
        }
        isDragging = false
    }
}

private final class PluginLinesDocumentView: NSView {
    private enum Constants {
        static let horizontalInset: CGFloat = 6
        static let verticalInset: CGFloat = 4
        /// The playlist's row: Winamp pixel size + 3, drawn a point smaller on the Mac
        static let rowPadding: CGFloat = 3
        static let pointsBelowPixels: CGFloat = 1
    }

    private var lineHeight: CGFloat { CGFloat(style.fontSize) + Constants.rowPadding }

    var onClick: ((Int) -> Void)?
    var style = PluginWindowStyle()
    private(set) var lines: [String] = []
    private(set) var selectedIndex: Int?

    override var isFlipped: Bool { true }

    func setLines(_ newLines: [String]) {
        lines = newLines
        selectedIndex = nil
        resize(to: frame.width)
        enclosingScrollView?.contentView.scroll(to: .zero)
        needsDisplay = true
    }

    func resize(to width: CGFloat) {
        frame.size = NSSize(width: max(0, width), height: max(enclosingScrollView?.contentSize.height ?? 0,
            Constants.verticalInset * 2 + CGFloat(max(1, lines.count)) * lineHeight))
    }

    func select(_ index: Int?) {
        guard selectedIndex != index else { return }
        selectedIndex = index
        needsDisplay = true
        if let index {
            let row = lineRect(index)
            let viewport = enclosingScrollView?.contentView.bounds.height ?? 0
            scrollToVisible(row.insetBy(dx: 0, dy: -(viewport - row.height) / 2))
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        // The playlist's look: PLEDIT.TXT colours and font, selected line as the playlist's current track
        let skinStyle = SkinManager.shared.currentSkin?.playlistStyle ?? PlaylistStyle()
        skinStyle.normalBGColor.setFill()
        dirtyRect.fill()
        let size = CGFloat(style.fontSize) - Constants.pointsBelowPixels
        let font = style.fontName.flatMap { NSFont(name: $0, size: size) }
            ?? NSFont(name: skinStyle.fontName, size: size)
            ?? NSFont.systemFont(ofSize: size)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = style.alignment.textAlignment
        paragraph.lineBreakMode = .byTruncatingTail
        for index in lines.indices where lineRect(index).intersects(dirtyRect) {
            let selected = index == selectedIndex
            let rect = lineRect(index)
            if selected {
                skinStyle.selectedBGColor.setFill()
                rect.fill()
            }
            let color = selected ? skinStyle.currentColor : skinStyle.normalColor
            let text = NSAttributedString(string: lines[index],
                                          attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph])
            let textHeight = text.size().height
            text.draw(in: NSRect(x: rect.minX + Constants.horizontalInset, y: rect.midY - textHeight / 2,
                                 width: rect.width - Constants.horizontalInset * 2, height: textHeight))
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard point.y >= Constants.verticalInset else { return }
        let index = Int((point.y - Constants.verticalInset) / lineHeight)
        guard lines.indices.contains(index) else { return }
        onClick?(index)
    }

    private func lineRect(_ index: Int) -> NSRect {
        NSRect(x: 0, y: Constants.verticalInset + CGFloat(index) * lineHeight,
               width: bounds.width, height: lineHeight)
    }
}
