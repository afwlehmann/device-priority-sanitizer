import AVFoundation
import AppKit
import CoreAudio
import Foundation

// MARK: - Menubar agent

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let options: Options
    private let configPath: String
    private let statePath: String
    private let levelsPath: String
    private var config: AppConfig
    private var source: DeviceSource
    private var engine: PriorityEngine
    private let menuController: MenuController
    private var prioritizationEnabled: Bool
    private var devices: [MediaDevice] = []
    private var previousSets: [Target: Set<String>] = [:]
    private var debounceTimer: Timer?
    private var configWindow: ConfigWindowController?
    private var configReloadTimer: Timer?
    private var logRotationTimer: Timer?
    private var lidDebounceTimer: Timer?
    private var lidObservers: [NSObjectProtocol] = []
    private var lastLidClosed = false
    private struct RegisteredListener {
        let address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }

    private var listeners: [RegisteredListener] = []
    private var cameraObservers: [NSObjectProtocol] = []
    private var stateObserver: NSObjectProtocol?
    private var configObserver: NSObjectProtocol?
    private var levelsObserver: NSObjectProtocol?
    /// Volume observation for the current output/input devices — the rows
    /// show exactly those. Cancel closures from `DeviceSource.observeVolume`.
    private var volumeListenerCancels: [() -> Void] = []
    /// Class-property KVO context for `AVCaptureDevice.systemPreferredCamera`.
    private var preferredCameraKVOContext = 0

    init(
        options: Options,
        config: AppConfig,
        source: DeviceSource,
        engine: PriorityEngine,
        statePath: String
    ) {
        self.options = options
        self.configPath = options.configPath ?? defaultConfigPath()
        self.config = config
        self.source = source
        self.engine = engine
        self.statePath = statePath
        self.levelsPath = options.levelsPath ?? defaultLevelsPath()
        prioritizationEnabled = resolveState(statePath).prioritizationEnabled
        menuController = MenuController(engine: engine, source: source)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A long-lived agent (launchd KeepAlive) must not grow agent.log without
        // bound: hourly size check, rotate + reopen the streams when over the cap.
        logRotationTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in
            let log = AgentLog(directory: defaultAgentLogDirectory())
            if log.needsRotation() {
                log.setUp()
                logStderr("log rotated (size cap \(AgentLog.maxBytes) bytes)")
            }
        }
        menuController.onSelect = { [weak self] target, device in
            guard let self = self else { return }
            let status = self.source.setDefault(device, target: target)
            if status != noErr {
                logStderr("failed to select \(device.name): OSStatus \(status)")
            } else {
                self.restoreLevelAfterActivation(device, target: target)
            }
            self.refreshMenu()
        }
        menuController.onCycle = { [weak self] target in
            guard let self = self else { return }
            let current = self.source.defaultDevice(for: target)
            guard
                let next = self.engine.cycleTarget(
                    target, current: current, devices: self.devices
                )
            else { return }
            let status = self.source.setDefault(next, target: target)
            if status != noErr {
                logStderr("failed to cycle \(target.rawValue) to \(next.name): OSStatus \(status)")
            } else {
                self.restoreLevelAfterActivation(next, target: target)
            }
            self.refreshMenu()
        }
        menuController.onReapply = { [weak self] in
            guard let self = self else { return }
            // Explicit user action: bypasses the excluded-current guard.
            // A globally disabled switch still wins — the menu item is
            // greyed, but stay defensive here.
            let plan = planApply(
                source: self.source,
                engine: self.engine,
                devices: self.devices,
                force: true,
                prioritizationEnabled: self.prioritizationEnabled,
                lidClosed: self.source.lidClosed()
            )
            do {
                try performPlan(plan, on: self.source, dryRun: false)
                for activation in activations(in: plan) {
                    self.restoreLevelAfterActivation(activation.device, target: activation.target)
                }
            } catch {
                logStderr("\(error)")
            }
            self.refreshMenu()
        }
        menuController.onTogglePrioritization = { [weak self] in
            self?.togglePrioritization()
        }
        menuController.onConfigure = { [weak self] in
            self?.openConfigWindow()
        }
        menuController.onQuit = {
            // Boots out the launchd job when supervised — KeepAlive would
            // resurrect a plain exit; manual instances terminate directly.
            stopAgentFromWithinApp()
        }
        menuController.onSetVolume = { [weak self] target, level in
            guard let self, let current = self.source.defaultDevice(for: target) else { return }
            let status = self.source.setVolume(level, for: current, target: target)
            if status != noErr {
                logStderr("failed to set \(target.rawValue) volume for \(current.name): OSStatus \(status)")
            }
        }
        menuController.onSaveLevel = { [weak self] target in
            self?.saveCurrentLevel(for: target)
        }
        menuController.onClearLevel = { [weak self] target in
            (self?.clearCurrentLevel(for: target)) ?? false
        }
        menuController.onLevelState = { [weak self] target in
            self?.levelRowState(for: target) ?? LevelRowState(deviceName: nil, liveLevel: nil, savedLevel: nil)
        }

        registerListeners()
        registerCameraObservers()
        registerStateObserver()
        registerConfigObserver()
        registerLevelsObserver()
        lastLidClosed = source.lidClosed()
        registerLidObserver()
        reloadAndApply(initial: true)
    }

    // MARK: Configuration window

    /// The menubar "Configure Devices…" window. Owned by the agent: closing
    /// the window only releases the edit lock, never the agent.
    private func openConfigWindow() {
        if let configWindow {
            configWindow.show()
            return
        }
        let window = ConfigWindowController(
            configPath: configPath,
            statePath: statePath,
            source: source,
            standalone: false
        ) { [weak self] newConfig in
            self?.reloadConfiguration(newConfig)
        }
        if window.failedToOpen {
            logStderr("configuration window could not open — see the alert")
            return
        }
        window.onClose = { [weak self] in self?.configWindow = nil }
        configWindow = window
        window.show()
    }

    /// Rebuilds engine + source from a (validated) config and re-applies. The
    /// source is rebuilt via the original options so a fixture-injected agent
    /// (`--devices`) keeps its seam; `manageSoundEffects` changes take
    /// effect immediately.
    private func reloadConfiguration(_ newConfig: AppConfig) {
        do {
            engine = try PriorityEngine(config: newConfig)
            source = try makeSource(from: options, config: newConfig)
            config = newConfig
            menuController.update(engine: engine, source: source)
            reloadAndApply(initial: true)
        } catch {
            logStderr("failed to apply the new configuration: \(error)")
        }
    }

    /// A standalone config window saved: reload the config from disk (the
    /// window holds no reference to this agent) and apply.
    private func registerConfigObserver() {
        configObserver = DistributedNotificationCenter.default().addObserver(
            forName: configChangedNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            // Any local process can post this payload-less notification: coalesce
            // bursts into one reload so a flood cannot keep the main queue busy.
            self.configReloadTimer?.invalidate()
            self.configReloadTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
                guard let self = self else { return }
                do {
                    self.reloadConfiguration(try loadConfig(self.configPath))
                } catch {
                    logStderr("config-changed reload failed: \(error)")
                }
            }
        }
    }

    // MARK: Prioritization switch

    /// Menubar toggle: write the state, refresh, and apply immediately when
    /// enabling. Disabling never restores previous devices — it only stops
    /// future automatic writes. A failed write logs and reverts the menu.
    private func togglePrioritization() {
        let newValue = !prioritizationEnabled
        do {
            try saveState(
                PrioritizationState(prioritizationEnabled: newValue), to: statePath
            )
        } catch {
            logStderr("failed to write state at \(statePath): \(error)")
            refreshMenu()
            return
        }
        prioritizationEnabled = newValue
        logStderr("prioritization \(newValue ? "enabled" : "disabled")")
        if newValue {
            reloadAndApply(initial: true)
        } else {
            refreshMenu()
        }
    }

    /// The CLI posts `stateChanged` after writing the state file; reload and
    /// apply when the switch was turned on, otherwise just refresh the menu.
    private func registerStateObserver() {
        stateObserver = DistributedNotificationCenter.default().addObserver(
            forName: stateChangedNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            let wasEnabled = self.prioritizationEnabled
            self.prioritizationEnabled = resolveState(self.statePath).prioritizationEnabled
            if self.prioritizationEnabled && !wasEnabled {
                self.reloadAndApply(initial: true)
            } else {
                self.refreshMenu()
            }
        }
    }

    /// The CLI posts `levelsChanged` after a `volume save/clear` on the
    /// default path; the saved-state markers and Clear buttons must follow.
    private func registerLevelsObserver() {
        levelsObserver = DistributedNotificationCenter.default().addObserver(
            forName: levelsChangedNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshMenu()
        }
    }

    // MARK: Per-device volume levels

    /// The row snapshot for one audio target: the current device, its live
    /// level, and the stored level that applies to it (exact UID or unique
    /// replacement match). Camera never reaches here.
    private func levelRowState(for target: Target) -> LevelRowState {
        let current = source.defaultDevice(for: target)
        let match = current.map { savedLevelFor($0, target: target) } ?? .none
        return LevelRowState(
            deviceName: current?.name,
            liveLevel: current.flatMap { source.volume(for: $0, target: target) },
            savedLevel: match.entry?.level
        )
    }

    private func savedLevelFor(_ device: MediaDevice, target: Target) -> LevelMatch {
        savedLevel(
            for: device,
            target: target,
            document: loadLevelsDocument(levelsPath),
            connectedUIDs: Set(devices.map(\.uid))
        )
    }

    /// Menubar Save: upsert the current device's entry. Returns the saved
    /// value (the row updates its marker and Clear button), `nil` on failure.
    private func saveCurrentLevel(for target: Target) -> Float? {
        guard
            let current = source.defaultDevice(for: target),
            let level = source.volume(for: current, target: target)
        else { return nil }
        let entry = SavedLevel(
            uid: current.uid,
            name: current.name,
            modelUID: current.modelUID,
            transport: current.transportClass,
            level: level,
            savedAt: currentTimestamp()
        )
        do {
            try mutateLevelsDocument(levelsPath) { $0.upsert(entry, for: target) }
        } catch {
            logStderr("failed to write saved levels at \(levelsPath): \(error)")
            return nil
        }
        return level
    }

    /// Menubar Clear: removes the entry applying to the current device —
    /// its exact-UID entry, or the unique replacement entry that restored it.
    private func clearCurrentLevel(for target: Target) -> Bool {
        guard let current = source.defaultDevice(for: target) else { return false }
        guard let entry = savedLevelFor(current, target: target).entry else { return false }
        do {
            try mutateLevelsDocument(levelsPath) { $0.remove(uid: entry.uid, for: target) }
        } catch {
            logStderr("failed to write saved levels at \(levelsPath): \(error)")
            return false
        }
        return true
    }

    /// Restore hook after an activation (menu pick, cycle, reapply,
    /// auto-selection): applies the device's saved level, best-effort. NOT
    /// called for an already-current device at startup, nor for external
    /// default changes — a saved level never overwrites a change the user
    /// made outside this app's activations.
    private func restoreLevelAfterActivation(_ device: MediaDevice, target: Target) {
        let outcome = restoreSavedLevel(
            device: device,
            target: target,
            source: source,
            document: loadLevelsDocument(levelsPath),
            connectedUIDs: Set(devices.map(\.uid)),
            perform: true
        )
        switch outcome {
        case .restored(let level, let replacement):
            logStderr(
                "\(target.rawValue): restored saved level \(levelPercent(level))%"
                    + (replacement ? " (replacement match)" : ""))
        case .failed(let status):
            logStderr("failed to restore saved level for \(device.name): OSStatus \(status)")
        case .noEntry, .unsupported:
            break
        }
    }

    // MARK: Listeners

    private func addListener(
        _ selector: AudioObjectPropertySelector,
        handler: @escaping () -> Void
    ) {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let observer: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        listeners.append(RegisteredListener(address: addr, block: observer))
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        let status = AudioObjectAddPropertyListenerBlock(systemObject, &addr, .main, observer)
        if status != noErr {
            logStderr("failed to register listener (selector \(selector)): OSStatus \(status)")
        }
    }

    private func removeListeners() {
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        for listener in listeners {
            var addr = listener.address
            AudioObjectRemovePropertyListenerBlock(systemObject, &addr, .main, listener.block)
        }
        listeners.removeAll()
    }

    private func registerListeners() {
        addListener(kAudioHardwarePropertyDevices) { [weak self] in self?.deviceListChanged() }
        addListener(kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in self?.defaultsChanged() }
        addListener(kAudioHardwarePropertyDefaultInputDevice) { [weak self] in self?.defaultsChanged() }
        addListener(kAudioHardwarePropertyServiceRestarted) { [weak self] in self?.serviceRestarted() }
    }

    /// Camera hotplug and preferred-camera changes: `wasConnected`/
    /// `wasDisconnected` drive the debounced device-list pass; KVO on
    /// `systemPreferredCamera` (a class property — documented as
    /// KVO-observable) refreshes the menu when another app changes the
    /// preferred camera.
    private func registerCameraObservers() {
        cameraObservers.append(
            NotificationCenter.default.addObserver(
                forName: AVCaptureDevice.wasConnectedNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in self?.deviceListChanged() }
        )
        cameraObservers.append(
            NotificationCenter.default.addObserver(
                forName: AVCaptureDevice.wasDisconnectedNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in self?.deviceListChanged() }
        )
        AVCaptureDevice.self.addObserver(
            self,
            forKeyPath: "systemPreferredCamera",
            options: [.new],
            context: &preferredCameraKVOContext
        )
    }

    override func observeValue(
        forKeyPath keyPath: String?,
        of object: Any?,
        change: [NSKeyValueChangeKey: Any]?,
        context: UnsafeMutableRawPointer?
    ) {
        guard context == &preferredCameraKVOContext else {
            super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context)
            return
        }
        DispatchQueue.main.async { [weak self] in
            self?.refreshMenu()
        }
    }

    // MARK: State transitions

    private func registerLidObserver() {
        let handle: (Notification) -> Void = { [weak self] _ in self?.lidEventObserved() }
        lidObservers.append(
            NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main,
                using: handle
            )
        )
        for name in [
            NSWorkspace.willSleepNotification,
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.screensDidWakeNotification,
        ] {
            lidObservers.append(
                NSWorkspace.shared.notificationCenter.addObserver(
                    forName: name,
                    object: nil,
                    queue: .main,
                    using: handle
                )
            )
        }
    }

    /// Lid/display/wake events do not carry the state itself: coalesce their
    /// bursts, then compare the freshly read lid state against the last seen
    /// one. A transition re-runs auto-selection for the lid-affected targets
    /// even when CoreAudio's device set stayed the same.
    private func lidEventObserved() {
        lidDebounceTimer?.invalidate()
        lidDebounceTimer = Timer.scheduledTimer(
            withTimeInterval: config.debounceInterval,
            repeats: false
        ) { [weak self] _ in
            self?.lidStateMayHaveChanged()
        }
    }

    private func lidStateMayHaveChanged() {
        let lidClosed = source.lidClosed()
        guard lidClosed != lastLidClosed else { return }
        lastLidClosed = lidClosed
        logStderr("lid state changed — re-evaluating lid-affected targets")
        reloadAndApply(initial: false, lidChanged: true)
    }

    private func deviceListChanged() {
        debounceTimer?.invalidate()
        debounceTimer = Timer.scheduledTimer(
            withTimeInterval: config.debounceInterval,
            repeats: false
        ) { [weak self] _ in
            self?.reloadAndApply(initial: false)
        }
    }

    private func defaultsChanged() {
        // The rows may now show different devices — observe those instead.
        refreshVolumeListeners()
        refreshMenu()
    }

    private func serviceRestarted() {
        logStderr("coreaudiod restarted — re-registering listeners")
        // CoreAudio drops every property listener when the service restarts.
        removeListeners()
        registerListeners()
        // Not `initial`: auto-selection applies only on a device-set change or at
        // agent start, so a manual pick survives a coreaudiod restart. Listeners
        // and the menu are refreshed by the pass itself.
        reloadAndApply(initial: false)
    }

    private func reloadAndApply(initial: Bool, lidChanged: Bool = false) {
        devices = source.allDevices()
        let currentSets = deviceSets(devices)
        let toApply = targetsToApply(
            previous: previousSets,
            current: currentSets,
            initial: initial,
            lidChanged: lidChanged
        )
        previousSets = currentSets
        toApply.forEach(applyAuto(target:))
        // Covers startup, config reloads, device-set changes, service
        // restarts, and lid transitions — CoreAudio drops volume listeners
        // when coreaudiod restarts, and a changed device set or lid state may
        // have changed the defaults.
        refreshVolumeListeners()
        refreshMenu()
    }

    /// Auto-selection: only on a per-target device-set change, never over a
    /// synthetic (excluded) current device, and never while the global
    /// prioritization switch is off.
    private func applyAuto(target: Target) {
        guard prioritizationEnabled else { return }
        if let current = source.defaultDevice(for: target), !current.isManaged {
            logStderr("skip \(target.rawValue): current '\(current.name)' is not managed")
            return
        }
        guard
            let device = engine.targetDevice(
                target,
                current: source.defaultDevice(for: target),
                devices: devices,
                lidClosed: source.lidClosed()
            )
        else { return }
        guard source.defaultDevice(for: target)?.uid != device.uid else { return }
        let status = source.setDefault(device, target: target)
        logStderr("\(target.rawValue): set to \(device.name) (status \(status))")
        if status == noErr {
            restoreLevelAfterActivation(device, target: target)
        }
    }

    private func refreshMenu() {
        menuController.update(devices: devices, prioritizationEnabled: prioritizationEnabled)
    }

    // MARK: Live volume observation

    /// Registers volume property listeners for the current output and input
    /// devices — the level rows show exactly those. Re-run on every
    /// default-device or device-set change and after coreaudiod restarts.
    private func refreshVolumeListeners() {
        volumeListenerCancels.forEach { $0() }
        volumeListenerCancels = []
        for target in [Target.output, .input] {
            guard let current = source.defaultDevice(for: target) else { continue }
            if let cancel = source.observeVolume(
                of: current,
                target: target,
                handler: { [weak self] in self?.volumeChanged(target: target) }
            ) {
                volumeListenerCancels.append(cancel)
            }
        }
    }

    /// A volume property changed on an observed device — including echoes
    /// of the app's own writes. Re-read the level (channel-wise devices stay
    /// consistent) and push it to the displayed row in place; the row
    /// ignores pushes while its knob is being dragged.
    private func volumeChanged(target: Target) {
        guard
            let current = source.defaultDevice(for: target),
            let level = source.volume(for: current, target: target)
        else { return }
        menuController.setLiveLevel(level, for: target)
    }
}
