import AppKit
import Foundation

final class ActionPayload: NSObject {
    enum Kind {
        case select(Target, MediaDevice)
        case cycle(Target)
        case reapply
        case togglePrioritization
        case configure
        case settings
        case quit
    }

    let kind: Kind

    init(_ kind: Kind) {
        self.kind = kind
    }
}

/// Pure visual-weight normalization for a set of menubar glyphs: SF Symbols
/// have wildly different ink coverage at one point size (a wide
/// `laptopcomputer` dwarfs a thin `mic`), so each glyph's measured ink area
/// is scaled toward the group mean. The target is the mean of the *positive*
/// areas, so an all-laptop set stays untouched and mixed sets redistribute
/// ink instead of growing or shrinking the composite overall. `range` keeps
/// outliers sane — a heavy glyph never becomes unrecognizable, a light one
/// never balloons. Zero measurements (render failed) leave the glyph at its
/// base size.
func symbolWeightScales(
    inkAreas: [CGFloat],
    range: ClosedRange<CGFloat> = 0.85...1.3
) -> [CGFloat] {
    let positive = inkAreas.filter { $0 > 0 }
    guard !positive.isEmpty else { return inkAreas.map { _ in 1 } }
    let mean = positive.reduce(0, +) / CGFloat(positive.count)
    return inkAreas.map { area in
        guard area > 0 else { return 1 }
        return min(max((mean / area).squareRoot(), range.lowerBound), range.upperBound)
    }
}

/// Owns the `NSStatusItem`: the three-symbol menubar image and the dropdown.
///
/// Menubar: [speaker slot][microphone slot][camera slot], each an SF Symbol
/// for the category of the current device of that target; a synthetic
/// (excluded) current device renders the dedicated "not managed" glyph. A
/// globally disabled switch appends `pause.circle` — the app leaves
/// everything alone, but says so. The dropdown leads with a checkable
/// Enabled item (the master toggle), a Configure Devices… entry, and
/// greys out Reapply while disabled; between the device submenus and the
/// Cycle items sit the per-device volume rows (slider + Save/Clear, see
/// `LevelRowView`); it ends with a Quit item. Manual device picks and Cycle
/// remain available. `update(engine:source:)` swaps the engine/source after
/// a configuration save without recreating the status item. The dropdown is
/// rebuilt on every refresh *and* on open (`menuNeedsUpdate`), so sliders
/// and saved-state markers always render fresh values.
final class MenuController: NSObject {
    private var engine: PriorityEngine
    private var source: DeviceSource
    private let statusItem: NSStatusItem
    private let dropdown = NSMenu()
    private var devicesSnapshot: [MediaDevice] = []
    private var prioritizationEnabledSnapshot = true
    /// The level rows of the last populate — the live-level push updates
    /// them in place instead of rebuilding (an open menu must not be
    /// disrupted).
    private var levelRows: [Target: LevelRowView] = [:]

    /// Targets that carry a volume row, in dropdown order ("same order as
    /// the items above": output first, then input).
    private static let levelTargets: [Target] = [.output, .input]

    var onSelect: ((Target, MediaDevice) -> Void)?
    var onCycle: ((Target) -> Void)?
    var onReapply: (() -> Void)?
    var onTogglePrioritization: (() -> Void)?
    var onConfigure: (() -> Void)?
    var onQuit: (() -> Void)?
    var onSetVolume: ((Target, Float) -> Void)?
    /// Saves the current device's level; returns the saved value, `nil` on failure.
    var onSaveLevel: ((Target) -> Float?)?
    /// Removes the entry applying to the current device; returns whether one existed.
    var onClearLevel: ((Target) -> Bool)?
    /// Fresh row snapshot for one audio target (policy lives in the delegate owner).
    var onLevelState: ((Target) -> LevelRowState)?

    init(engine: PriorityEngine, source: DeviceSource) {
        self.engine = engine
        self.source = source
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        dropdown.autoenablesItems = false
        dropdown.delegate = self
        statusItem.menu = dropdown
    }

    /// Hot-swaps the engine and source after a configuration save/reload —
    /// the status item (and its menu) stay alive.
    func update(engine: PriorityEngine, source: DeviceSource) {
        self.engine = engine
        self.source = source
    }

    func update(devices: [MediaDevice], prioritizationEnabled: Bool) {
        devicesSnapshot = devices
        prioritizationEnabledSnapshot = prioritizationEnabled
        let currents = Target.allCases.map { ($0, source.defaultDevice(for: $0)) }
        var symbols = currents.map { target, current in
            (symbol: engine.slotSymbol(for: current, target: target), description: target.menuTitle)
        }
        if !prioritizationEnabled {
            symbols.append((symbol: "pause.circle", description: "Prioritization"))
        }

        if let image = Self.statusImage(symbols: symbols) {
            statusItem.button?.image = image
        }
        statusItem.button?.toolTip =
            currents
            .map { "\($0.0.menuTitle): \($0.1?.name ?? "none")" }
            .joined(separator: " · ")
            + (prioritizationEnabled ? "" : " · Prioritization disabled")
        rebuild()
    }

    private func rebuild() {
        populate(dropdown)
    }

    /// Live level push from the volume property listener: updates the
    /// displayed row in place — a menu rebuild would disrupt an open menu.
    /// When the menu is closed the cached row is updated harmlessly; the
    /// next open re-populates from fresh reads anyway.
    func setLiveLevel(_ level: Float, for target: Target) {
        levelRows[target]?.setLiveLevel(level)
    }

    // MARK: - Status image

    /// Point size of the menubar symbols — smaller than the system default so
    /// the three-slot composite stays compact.
    private static let symbolPointSize: CGFloat = 11

    /// Ink area of a symbol image in pt²: rasterized at `scale`× resolution,
    /// counting pixels whose alpha exceeds the visibility threshold. UI-layer
    /// effect feeding `symbolWeightScales` — the scale math itself is pure
    /// and unit-tested.
    private static func inkArea(of image: NSImage, scale: CGFloat = 4) -> CGFloat {
        let width = Int(ceil(image.size.width * scale))
        let height = Int(ceil(image.size.height * scale))
        guard width > 0, height > 0 else { return 0 }
        guard
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: width,
                pixelsHigh: height,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
        else { return 0 }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh))
        NSGraphicsContext.restoreGraphicsState()
        var count = 0
        for y in 0..<height {
            for x in 0..<width {
                if (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 { count += 1 }
            }
        }
        return CGFloat(count) / (scale * scale)
    }

    /// How far a symbol's point size may deviate from the base while being
    /// ink-weight-normalized: keeps a wide `laptopcomputer` recognizable and
    /// stops a thin `mic` from ballooning into a huge glyph.
    private static let symbolWeightRange: ClosedRange<CGFloat> = 0.85...1.3

    static func statusImage(symbols: [(symbol: String, description: String)]) -> NSImage? {
        let originals = symbols.compactMap { symbol, description in
            NSImage(systemSymbolName: symbol, accessibilityDescription: description)
        }
        guard originals.count == symbols.count, !originals.isEmpty else { return nil }
        let baseConfiguration = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .regular)
        let baseImages = originals.compactMap { $0.withSymbolConfiguration(baseConfiguration) }
        guard baseImages.count == originals.count else { return nil }
        // Normalize every glyph's ink area to the group mean (see
        // `symbolWeightScales`) and re-render at the adjusted point size —
        // crisp vector output instead of bitmap-scaling.
        let scales = symbolWeightScales(
            inkAreas: baseImages.map { inkArea(of: $0) },
            range: symbolWeightRange
        )
        let images = zip(originals, scales).map { image, scale -> NSImage? in
            let configuration = NSImage.SymbolConfiguration(
                pointSize: symbolPointSize * scale, weight: .regular
            )
            return image.withSymbolConfiguration(configuration)
        }
        let composed = images.compactMap(\.self)
        guard composed.count == originals.count, !composed.isEmpty else { return nil }
        let gap: CGFloat = 2
        let width = composed.reduce(0) { $0 + $1.size.width } + gap * CGFloat(composed.count - 1)
        let height = composed.map(\.size.height).max() ?? 0
        let image = NSImage(size: NSSize(width: width, height: height))
        image.lockFocus()
        var x: CGFloat = 0
        for symbol in composed {
            symbol.draw(
                in: NSRect(
                    x: x,
                    y: (height - symbol.size.height) / 2,
                    width: symbol.size.width,
                    height: symbol.size.height
                ),
                from: .zero,
                operation: .sourceOver,
                fraction: 1
            )
            x += symbol.size.width + gap
        }
        image.unlockFocus()
        image.isTemplate = true
        return image
    }

    // MARK: - Menu

    private func populate(_ menu: NSMenu) {
        let prioritizationEnabled = prioritizationEnabledSnapshot
        menu.removeAllItems()
        let toggle = NSMenuItem(
            title: "Enabled",
            action: #selector(handleMenuItem(_:)),
            keyEquivalent: ""
        )
        toggle.target = self
        toggle.state = prioritizationEnabled ? .on : .off
        toggle.representedObject = ActionPayload(.togglePrioritization)
        menu.addItem(toggle)
        menu.addItem(.separator())
        Target.allCases
            .map { addTargetSubmenu($0, to: menu, devices: devicesSnapshot) }
            .forEach { menu.addItem($0) }
        menu.addItem(.separator())
        levelRows = [:]
        for target in Self.levelTargets {
            let state =
                onLevelState?(target) ?? LevelRowState(deviceName: nil, liveLevel: nil, savedLevel: nil)
            let rowView = LevelRowView(target: target, state: state, menuController: self)
            levelRows[target] = rowView
            let row = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            row.view = rowView
            menu.addItem(row)
        }
        menu.addItem(.separator())
        Target.allCases.forEach { target in
            menu.addItem(makeSubmenu("Cycle \(target.menuTitle)", payload: .cycle(target)))
        }
        menu.addItem(.separator())
        let reapply = makeSubmenu("Reapply Priority", payload: .reapply)
        // Reapply is a prioritization action: while the master switch is
        // off it is greyed out instead of silently no-opping.
        reapply.isEnabled = prioritizationEnabled
        menu.addItem(reapply)
        menu.addItem(makeSubmenu("Configure Devices…", payload: .configure))
        menu.addItem(makeSubmenu("Open Sound Settings", payload: .settings))
        menu.addItem(.separator())
        menu.addItem(makeSubmenu("Quit", payload: .quit))
    }

    private func addTargetSubmenu(
        _ target: Target,
        to menu: NSMenu,
        devices: [MediaDevice]
    ) -> NSMenuItem {
        let title = target.menuTitle
        let submenu = NSMenu(title: title)
        let current = source.defaultDevice(for: target)

        // A target with no priority tiers is not auto-managed: the empty
        // tier list is the switch — say so in the submenu.
        if !engine.isManaged(target) {
            let item = NSMenuItem(
                title: "Not auto-managed (no priority tiers)",
                action: nil,
                keyEquivalent: ""
            )
            item.isEnabled = false
            submenu.addItem(item)
            submenu.addItem(.separator())
        }

        // Out-of-domain current device: the app deliberately does not touch
        // it — say so instead of silently hiding it.
        let managedDevices = engine.orderedSelectableDevices(target, devices: devices)
        let infoItem: NSMenuItem? = current.flatMap { currentDevice in
            guard !currentDevice.isManaged else { return nil }
            let item = NSMenuItem(
                title: "Current: \(currentDevice.name) (not managed)",
                action: nil,
                keyEquivalent: ""
            )
            item.isEnabled = false
            return item
        }
        if let item = infoItem {
            submenu.addItem(item)
            submenu.addItem(.separator())
        }

        managedDevices
            .map { device in makeDeviceItem(device, target: target, current: current) }
            .forEach { submenu.addItem($0) }

        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        parent.submenu = submenu
        return parent
    }

    private func makeDeviceItem(
        _ device: MediaDevice,
        target: Target,
        current currentDevice: MediaDevice?
    ) -> NSMenuItem {
        let line = NSMenuItem(
            title: device.name,
            action: #selector(handleMenuItem(_:)),
            keyEquivalent: ""
        )
        line.target = self
        let symbol = engine.entrySymbol(for: device, target: target)
        line.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        line.state = currentDevice?.uid == device.uid ? .on : .off
        line.representedObject = ActionPayload(.select(target, device))
        return line
    }

    private func makeSubmenu(_ title: String, payload: ActionPayload.Kind) -> NSMenuItem {
        let line = NSMenuItem(
            title: title,
            action: #selector(handleMenuItem(_:)),
            keyEquivalent: ""
        )
        line.target = self
        line.representedObject = ActionPayload(payload)
        return line
    }

    @objc private func handleMenuItem(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? ActionPayload else { return }
        switch payload.kind {
        case .select(let target, let device):
            onSelect?(target, device)
        case .cycle(let target):
            onCycle?(target)
        case .reapply:
            onReapply?()
        case .togglePrioritization:
            onTogglePrioritization?()
        case .configure:
            onConfigure?()
        case .settings:
            if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
                NSWorkspace.shared.open(url)
            }
        case .quit:
            onQuit?()
        }
    }
}

// MARK: - Menu refresh on open

extension MenuController: NSMenuDelegate {
    /// Rebuilds on every open, so the volume sliders read the *current*
    /// levels instead of whatever was true at the last refresh.
    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuild()
    }
}
