import AppKit

/// Inline editor shown in place of a desktop label while it is being renamed.
///
/// Mission Control keeps keyboard focus for itself, so key events are captured by the
/// event tap and delivered here through `handleKeyEvent(_:)`. Mouse clicks inside the
/// editor reach the panel directly because it floats above Mission Control.
final class RenameEditor: NSObject, NSTextFieldDelegate, NSWindowDelegate {
    enum EndReason { case commit, cancel }

    private(set) var editingKey: String?
    private(set) var editingMode: LabelPlacement.Mode = .collapsed
    var onEnd: ((_ key: String, _ text: String, _ reason: EndReason) -> Void)?

    private let panel: EditorPanel
    private let background = PillLayer(samplesWindowServer: true)
    private let field = EditorTextField()
    private var placement: LabelPlacement?
    private var originalText = ""

    override init() {
        panel = EditorPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 24), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.animationBehavior = .none
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.becomesKeyOnlyIfNeeded = false
        panel.isReleasedWhenClosed = false
        panel.delegate = self

        let content = NSView()
        content.wantsLayer = true
        content.layer?.addSublayer(background)
        if let trigger = InpaintLayer.makeLiveSamplingTrigger() { content.layer?.addSublayer(trigger) }
        panel.contentView = content

        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.textColor = .white
        field.alignment = .center
        field.usesSingleLineMode = true
        field.lineBreakMode = .byClipping
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.maximumNumberOfLines = 1
        field.delegate = self
        content.addSubview(field)
    }

    var isEditing: Bool { editingKey != nil }

    /// Global top-left rect currently covered by the editor (used for click routing).
    var globalFrame: CGRect? {
        guard isEditing, let screen = NSScreen.screens.first else { return nil }
        let f = panel.frame
        return CGRect(x: f.minX, y: screen.frame.height - f.maxY, width: f.width, height: f.height)
    }

    func begin(key: String, text: String, placement: LabelPlacement) {
        if isEditing { end(.commit) }
        editingKey = key
        editingMode = placement.mode
        originalText = text
        self.placement = placement
        field.font = NSFont.systemFont(ofSize: Metrics.fontSize * placement.scale)
        field.stringValue = text
        layout(for: placement)
        panel.orderFrontRegardless()
        panel.makeKey()
        panel.makeFirstResponder(field)
        if let editor = field.currentEditor() as? NSTextView {
            configure(editor)
            editor.selectAll(nil)
        }
    }

    /// Follows the label while Mission Control animates.
    func reposition(_ placement: LabelPlacement) {
        guard isEditing else { return }
        if placement.mode != editingMode || placement.scale != self.placement?.scale {
            editingMode = placement.mode
            let selection = (field.currentEditor() as? NSTextView)?.selectedRange()
            field.font = NSFont.systemFont(ofSize: Metrics.fontSize * placement.scale)
            if let selection, let editor = field.currentEditor() as? NSTextView { editor.setSelectedRange(selection) }
        }
        self.placement = placement
        layout(for: placement)
    }

    func end(_ reason: EndReason) {
        guard let key = editingKey else { return }
        let text = reason == .commit ? field.stringValue : originalText
        editingKey = nil
        placement = nil
        panel.makeFirstResponder(nil)
        panel.orderOut(nil)
        onEnd?(key, text, reason)
    }

    /// Delivers a key event captured by the event tap. Returns true if consumed.
    func handleKeyEvent(_ event: NSEvent) -> Bool {
        guard isEditing else { return false }
        if event.type == .keyDown {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags.contains(.command), let chars = event.charactersIgnoringModifiers?.lowercased(),
               let editor = field.currentEditor() as? NSTextView {
                switch chars {
                case "a": editor.selectAll(nil); return true
                case "c": editor.copy(nil); return true
                case "x": editor.cut(nil); textDidChange(); return true
                case "v": editor.pasteAsPlainText(nil); textDidChange(); return true
                case "z":
                    if flags.contains(.shift) { editor.undoManager?.redo() } else { editor.undoManager?.undo() }
                    textDidChange(); return true
                default: return true // swallow other shortcuts so Mission Control doesn't act on them
                }
            }
        }
        panel.sendEvent(event)
        return true
    }

    // MARK: - Layout

    private func layout(for placement: LabelPlacement) {
        let font = field.font ?? NSFont.systemFont(ofSize: Metrics.fontSize)
        let measured = (field.stringValue as NSString).size(withAttributes: [.font: font]).width
        let padding = Metrics.pillHorizontalPadding
        let width = min(max(measured + 2 * padding + 8, 64), max(placement.maxWidth + 2 * padding, 80))
        let height = Metrics.pillHeight * (placement.scale > 1 ? 1 : 0.9)

        // Align the field's first baseline with the label's baseline.
        let fieldHeight = ceil(font.ascender - font.descender + 4)
        field.frame = NSRect(x: padding / 2, y: (height - fieldHeight) / 2, width: width - padding, height: fieldHeight)
        let baselineInPanelFromTop = (height - fieldHeight) / 2 + field.firstBaselineOffsetFromTop

        guard let screen = NSScreen.screens.first else { return }
        let top = placement.baselineY - baselineInPanelFromTop
        let frame = NSRect(x: placement.centerX - width / 2, y: screen.frame.height - top - height, width: width, height: height)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        background.frame = CGRect(x: 0, y: 0, width: width, height: height)
        CATransaction.commit()
    }

    private func configure(_ editor: NSTextView) {
        editor.insertionPointColor = .white
        editor.selectedTextAttributes = [
            .backgroundColor: NSColor.selectedTextBackgroundColor,
            .foregroundColor: NSColor.white,
        ]
        editor.allowsUndo = true
        editor.isRichText = false
        editor.importsGraphics = false
    }

    private func textDidChange() {
        if let placement { layout(for: placement) }
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        if field.stringValue.count > NameStore.maximumLength {
            field.stringValue = String(field.stringValue.prefix(NameStore.maximumLength))
        }
        textDidChange()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)),
             #selector(NSResponder.insertBacktab(_:)), #selector(NSResponder.insertLineBreak(_:)):
            end(.commit); return true
        case #selector(NSResponder.cancelOperation(_:)):
            end(.cancel); return true
        default:
            return false
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        // Losing key status (e.g. another app took focus) commits, like Finder renames.
        if isEditing { end(.commit) }
    }
}

private final class EditorPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    /// The editor sits over Mission Control's bar, which may overlap the menu bar area.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

private final class EditorTextField: NSTextField {
    override var acceptsFirstResponder: Bool { true }
}
