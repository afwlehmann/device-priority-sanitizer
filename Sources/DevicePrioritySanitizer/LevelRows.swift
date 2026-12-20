import AppKit
import Foundation

// MARK: - Per-device volume rows

/// One audio target's row snapshot — all policy (current device, saved-level
/// lookup) lives with the owner of the `on*` callbacks; the row renders.
struct LevelRowState: Equatable, Sendable {
    /// `nil` → "no device".
    var deviceName: String?
    /// The device's live level; `nil` → it has no volume control.
    var liveLevel: Float?
    /// The stored level applying to this device (exact or replacement match);
    /// `nil` → "do not restore" and Clear dimmed.
    var savedLevel: Float?
}

/// Pure x↔value mapping for `LevelSliderControl`, kept as free functions so
/// the geometry is unit-testable. The knob center travels between
/// `knobRadius` and `width - knobRadius`, so the knob never clips the track.
func sliderKnobX(for value: Float, width: CGFloat, knobRadius: CGFloat) -> CGFloat {
    let usable = width - knobRadius * 2
    guard usable > 0 else { return knobRadius }
    let clamped = CGFloat(min(max(value, 0), 1))
    return knobRadius + clamped * usable
}

func sliderValue(forX x: CGFloat, width: CGFloat, knobRadius: CGFloat) -> Float {
    let usable = width - knobRadius * 2
    guard usable > 0 else { return 0 }
    return Float(min(max((x - knobRadius) / usable, 0), 1))
}

/// Custom-drawn volume slider. `NSSliderCell` insets its bar by the knob
/// thickness — metrics that varied between rows and visibly misaligned the
/// two tracks. This control draws everything itself (track, filled portion,
/// saved-level tick, knob) from its own bounds, so every row shares the same
/// geometry and the track starts exactly at the row's leading edge.
final class LevelSliderControl: NSControl {
    /// Live 0…1 level.
    var level: Float = 0 {
        didSet {
            needsDisplay = true
            refreshAccessibility()
        }
    }
    /// Stored level rendered as an accent tick; `nil` → no tick.
    var savedLevel: Float? {
        didSet {
            needsDisplay = true
            refreshAccessibility()
        }
    }

    /// Keyboard / VoiceOver adjustment granularity (5 %).
    private static let adjustStep: Float = 0.05

    /// True while the user is dragging the knob — external level pushes are
    /// ignored so an echoed notification cannot fight the drag.
    private(set) var isDragging = false

    private let knobRadius: CGFloat = 5
    private let trackHeight: CGFloat = 4

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityRole(.slider)
        setAccessibilityMinValue(0)
        setAccessibilityMaxValue(1)
        refreshAccessibility()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("LevelSliderControl is built programmatically")
    }

    override func draw(_ dirtyRect: NSRect) {
        let midY = bounds.midY
        let knobX = sliderKnobX(for: level, width: bounds.width, knobRadius: knobRadius)
        let track = NSRect(x: 0, y: midY - trackHeight / 2, width: bounds.width, height: trackHeight)

        // Track and the filled portion up to the knob.
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: track, xRadius: trackHeight / 2, yRadius: trackHeight / 2).fill()
        let fill = NSRect(x: 0, y: track.minY, width: knobX, height: trackHeight)
        if fill.width > 0 {
            NSColor.secondaryLabelColor.setFill()
            NSBezierPath(roundedRect: fill, xRadius: trackHeight / 2, yRadius: trackHeight / 2).fill()
        }

        // Stored-level tick: a small accent bar spanning the track.
        if let savedLevel {
            let x = sliderKnobX(for: savedLevel, width: bounds.width, knobRadius: knobRadius)
            let tick = NSRect(x: x - 1, y: midY - 7, width: 2, height: 14)
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: tick, xRadius: 1, yRadius: 1).fill()
        }

        // Knob.
        let knob = NSRect(x: knobX - knobRadius, y: midY - knobRadius, width: knobRadius * 2, height: knobRadius * 2)
        (isEnabled ? NSColor.labelColor : NSColor.disabledControlTextColor).setFill()
        NSBezierPath(ovalIn: knob).fill()
    }

    // MARK: Interaction

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isDragging = true
        updateLevel(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled else { return }
        isDragging = true
        updateLevel(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        isDragging = false
        updateLevel(with: event)
    }

    private func updateLevel(with event: NSEvent) {
        guard isEnabled else { return }
        let point = convert(event.locationInWindow, from: nil)
        level = sliderValue(forX: point.x, width: bounds.width, knobRadius: knobRadius)
        sendAction(action, to: target)
    }

    // MARK: Accessibility and keyboard

    /// Mirrors the *current* state (initial value, live pushes, drags) to
    /// assistive tech, including the saved position the tick shows visually.
    private func refreshAccessibility() {
        setAccessibilityValue(NSNumber(value: Double(level)))
        let percent = levelPercent(level)
        var description = String(localized: "\(percent) percent")
        if let savedLevel {
            description += ", " + String(localized: "saved at \(levelPercent(savedLevel)) percent")
        }
        setAccessibilityValueDescription(description)
    }

    override func isAccessibilityElement() -> Bool { true }

    override func accessibilityPerformIncrement() -> Bool { nudge(by: Self.adjustStep) }

    override func accessibilityPerformDecrement() -> Bool { nudge(by: -Self.adjustStep) }

    override var acceptsFirstResponder: Bool { isEnabled }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123, 125: _ = nudge(by: -Self.adjustStep)  // left, down
        case 124, 126: _ = nudge(by: Self.adjustStep)  // right, up
        default: super.keyDown(with: event)
        }
    }

    private func nudge(by delta: Float) -> Bool {
        guard isEnabled else { return false }
        level = min(max(level + delta, 0), 1)
        sendAction(action, to: target)
        return true
    }
}

/// The two-line dropdown row for one audio target:
///
/// ```
/// Jabra Evolve 75 SE                    restore     ← device + state label
/// [────────────────●─────────────]   Save   Clear   ← live slider + actions
/// ```
///
/// Line 1 identifies the *device* the controls act on (the current default),
/// line 2 holds the live slider (drag = set the device volume, never
/// persisted) and the Save/Clear pair. The state label spans exactly the two
/// buttons, left-aligned; both label and buttons use the small system font.
/// Button clicks update their own state in place — no menu rebuild while
/// the menu is open.
final class LevelRowView: NSView {
    private let target: Target
    private weak var menuController: MenuController?
    private let deviceLabel: NSTextField
    private let suffixLabel: NSTextField
    private let restoreLabel: NSTextField
    private let slider: LevelSliderControl
    private let saveButton: NSButton
    private let clearButton: NSButton

    private static let rowWidth: CGFloat = 320
    private static let rowHeight: CGFloat = 44
    private static let saveWidth: CGFloat = 48
    private static let clearWidth: CGFloat = 56
    private static let buttonGap: CGFloat = 6
    /// Space between the slider's right edge and the right-hand column
    /// (state label over Save/Clear). The slider narrows to provide it —
    /// the row width (and with it the menu) stays fixed.
    private static let sliderRightGap: CGFloat = 12
    /// Space between the device name and the right-aligned target suffix.
    private static let nameSuffixGap: CGFloat = 4
    /// Exactly spans Save + gap + Clear; the state label shares this width.
    private static let rightColumnWidth: CGFloat = saveWidth + buttonGap + clearWidth
    /// AppKit's menu-item title origin, counted from the item rect origin:
    /// `NSMenuItem.view` content is NOT inset by the state/title gutter that
    /// regular items draw, so the row pads by the title origin itself.
    /// Derived from AppKit's public menu item cell
    /// (`NSMenuItemCell.titleRect(forBounds:)`), not a tuned constant — the
    /// representative item mirrors the main menu (state column reserved, no
    /// image), so a macOS gutter change follows along. `layoutFrames`
    /// subtracts this view's own x within the menu window (the metric and
    /// the view placement have different origins).
    private static let textInset: CGFloat = {
        let cell = NSMenuItemCell(textCell: "")
        let representative = NSMenuItem(title: "Representative", action: nil, keyEquivalent: "")
        representative.state = .on
        cell.menuItem = representative
        cell.calcSize()
        let inset = cell.titleRect(forBounds: NSRect(x: 0, y: 0, width: rowWidth, height: 22)).minX
        if ProcessInfo.processInfo.environment["DPS_DEBUG_LAYOUT"] != nil {
            logStderr("debug layout: derived menu text inset \(inset)")
        }
        return inset
    }()

    /// Row target marker: distinguishes the output and input rows when both
    /// show the same device (a headset used for both directions).
    private static func suffix(for target: Target) -> String {
        switch target {
        case .output: return "(out)"
        case .input: return "(in)"
        case .camera: return ""
        }
    }

    init(target: Target, state: LevelRowState, menuController: MenuController) {
        self.target = target
        self.menuController = menuController

        deviceLabel = NSTextField(labelWithString: "")
        deviceLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        deviceLabel.lineBreakMode = .byTruncatingTail

        suffixLabel = NSTextField(labelWithString: Self.suffix(for: target))
        suffixLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        suffixLabel.textColor = .secondaryLabelColor

        restoreLabel = NSTextField(labelWithString: "")
        restoreLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        restoreLabel.lineBreakMode = .byTruncatingTail

        slider = LevelSliderControl(frame: .zero)
        slider.setAccessibilityLabel("\(target.menuTitle) volume")

        saveButton = Self.smallButton(title: "Save", action: #selector(saveClicked), frame: .zero)
        saveButton.setAccessibilityLabel("Save \(target.menuTitle) level")
        clearButton = Self.smallButton(title: "Clear", action: #selector(clearClicked), frame: .zero)
        clearButton.setAccessibilityLabel("Clear saved \(target.menuTitle) level")

        super.init(frame: NSRect(x: 0, y: 0, width: Self.rowWidth, height: Self.rowHeight))
        // Targets reference self — only assignable after super.init.
        slider.target = self
        slider.action = #selector(sliderMoved)
        saveButton.target = self
        clearButton.target = self
        [deviceLabel, suffixLabel, restoreLabel, slider, saveButton, clearButton].forEach {
            addSubview($0)
        }
        layoutFrames()
        apply(state)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("LevelRowView is built programmatically")
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutFrames()
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        layoutFrames()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        layoutFrames()
        if ProcessInfo.processInfo.environment["DPS_DEBUG_LAYOUT"] != nil, window != nil {
            logStderr(
                "debug layout: row frame=\(NSStringFromRect(frame)) "
                    + "superview=\(NSStringFromRect(superview?.frame ?? .zero)) "
                    + "metric=\(Self.textInset) effectiveLeft=\(max(0, Self.textInset - frame.minX))"
            )
        }
    }

    override func viewWillDraw() {
        super.viewWillDraw()
        // Safety net: if the menu places the view without going through the
        // frame setters above, the geometry still converges before the
        // first draw — the frame math is idempotent (equal rects are no-ops).
        layoutFrames()
    }

    /// One geometry pass shared by both rows: the right column (state label
    /// over Save/Clear) is pinned to the trailing edge, the left column
    /// (device name over the slider) fills the remainder. The left column
    /// starts at the menu's title grid: the cell metric counts from the item
    /// rect's origin, while this view sits at the menu's content origin, so
    /// the view's own x within its superview is subtracted. The slider ends
    /// `sliderRightGap` before the right column, and the target suffix is
    /// right-aligned on the slider's right edge.
    private func layoutFrames() {
        let leftX = max(0, Self.textInset - frame.minX)
        let rightX = bounds.width - Self.rightColumnWidth - 4
        let sliderRightX = rightX - Self.sliderRightGap
        // Line 1: the device name truncates before the right-aligned
        // (out)/(in) suffix — a long name ellipsizes, the marker never
        // disappears, and its right edge sits on the slider's right edge.
        let suffixWidth = suffixLabel.intrinsicContentSize.width.rounded(.up)
        let maxNameWidth = max(0, sliderRightX - leftX - suffixWidth - Self.nameSuffixGap)
        let nameWidth = min(
            (deviceLabel.stringValue as NSString)
                .size(withAttributes: [.font: deviceLabel.font ?? .systemFont(ofSize: NSFont.smallSystemFontSize)])
                .width.rounded(.up),
            maxNameWidth
        )
        deviceLabel.frame = NSRect(x: leftX, y: 26, width: nameWidth, height: 14)
        suffixLabel.frame = NSRect(x: sliderRightX - suffixWidth, y: 26, width: suffixWidth, height: 14)
        restoreLabel.frame = NSRect(x: rightX, y: 26, width: Self.rightColumnWidth, height: 14)
        slider.frame = NSRect(x: leftX, y: 0, width: sliderRightX - leftX, height: 20)
        saveButton.frame = NSRect(x: rightX, y: 0, width: Self.saveWidth, height: 20)
        clearButton.frame = NSRect(
            x: rightX + Self.saveWidth + Self.buttonGap, y: 0, width: Self.clearWidth, height: 20)
    }

    private static func smallButton(title: String, action: Selector, frame: NSRect) -> NSButton {
        let button = NSButton(title: title, target: nil, action: action)
        button.bezelStyle = .recessed
        button.setButtonType(.momentaryPushIn)
        button.controlSize = .small
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        button.frame = frame
        return button
    }
    func apply(_ state: LevelRowState) {
        deviceLabel.stringValue = state.deviceName ?? "no device"
        deviceLabel.toolTip = state.deviceName
        let hasVolume = state.deviceName != nil && state.liveLevel != nil
        slider.isEnabled = hasVolume
        slider.level = state.liveLevel ?? 0
        slider.savedLevel = state.savedLevel
        saveButton.isEnabled = hasVolume
        applySavedLevel(state.savedLevel)
        // The name's measured width feeds the suffix placement — relayout
        // whenever the device (name) changes.
        layoutFrames()
    }

    private func applySavedLevel(_ level: Float?) {
        restoreLabel.stringValue = level == nil ? "do not restore" : "restore"
        clearButton.isEnabled = level != nil
        slider.savedLevel = level
    }

    /// External level push (volume property listener). Ignored while the
    /// user is dragging — our own writes echo back as notifications.
    func setLiveLevel(_ level: Float) {
        guard !slider.isDragging else { return }
        slider.level = level
    }

    @objc private func sliderMoved() {
        menuController?.onSetVolume?(target, slider.level)
    }

    @objc private func saveClicked() {
        guard let level = menuController?.onSaveLevel?(target) else { return }
        applySavedLevel(level)
    }

    @objc private func clearClicked() {
        guard let removed = menuController?.onClearLevel?(target), removed else { return }
        applySavedLevel(nil)
    }
}
