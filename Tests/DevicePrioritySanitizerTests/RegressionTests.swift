import Foundation

// Regression tests for the review fixes: apply policy, execution/restore
// ordering, lid seam, lock, levels store, launchd label, regex limits.

/// A DeviceSource double whose writes to one target fail (OSStatus paramErr).
final class RejectingSource: DeviceSource, @unchecked Sendable {
    let base: OverlaySource
    let rejected: Target

    init(base: OverlaySource, rejecting rejected: Target) {
        self.base = base
        self.rejected = rejected
    }

    func allDevices() -> [MediaDevice] { base.allDevices() }

    func defaultDevice(for target: Target) -> MediaDevice? { base.defaultDevice(for: target) }

    @discardableResult
    func setDefault(_ device: MediaDevice, target: Target) -> OSStatus {
        target == rejected ? OSStatus(paramErr) : base.setDefault(device, target: target)
    }
}

/// Runs `body` with a fresh, private temporary directory.
private func withTempDirectory(_ body: (String) throws -> Void) throws {
    let directory = NSTemporaryDirectory() + "dps-regression-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: directory) }
    try body(directory)
}

func runRegressionTests() {
    // MARK: Deterministic ordering

    run("identically named devices order by uid, whatever the enumeration order") {
        let engine = try Fixtures.engine()
        func twin(_ uid: String) -> MediaDevice {
            MediaDevice(
                uid: uid, name: "Generic USB Audio", transportClass: .usb, deviceType: nil, capabilities: [.output])
        }
        let forward = engine.orderedManagedDevices(.output, devices: [twin("a"), twin("b")])
        let backward = engine.orderedManagedDevices(.output, devices: [twin("b"), twin("a")])
        try expectEqual(forward.map(\.uid), ["a", "b"], "forward enumeration")
        try expectEqual(backward.map(\.uid), ["a", "b"], "reversed enumeration gives the same order")
    }

    // MARK: When auto-selection runs

    run("auto-selection runs for every target at start and nothing when sets are unchanged") {
        let sets = deviceSets(Fixtures.devices())
        try expectEqual(
            targetsToApply(previous: [:], current: sets, initial: true), [.output, .input, .camera],
            "initial pass applies everything")
        try expectEqual(
            targetsToApply(previous: sets, current: sets, initial: false), [],
            "an unchanged device set applies nothing (a manual pick persists)")
        try expectEqual(
            targetsToApply(previous: [:], current: sets, initial: false), [.output, .input, .camera],
            "a first non-initial pass has no baseline, so it applies")
    }

    run("auto-selection is per target: only a changed set triggers it") {
        let before = deviceSets(Fixtures.devices())
        let withoutCamlink = deviceSets(Fixtures.devices().filter { $0.uid != "camlink" })
        try expectEqual(
            targetsToApply(previous: before, current: withoutCamlink, initial: false), [.camera],
            "unplugging a camera leaves audio alone")
        let withoutHeadset = deviceSets(Fixtures.devices().filter { $0.uid != "evolve" })
        try expectEqual(
            targetsToApply(previous: before, current: withoutHeadset, initial: false), [.output, .input],
            "a headset is both an output and an input")
    }

    run("a lid transition applies input and camera, never output") {
        let sets = deviceSets(Fixtures.devices())
        try expectEqual(
            targetsToApply(previous: sets, current: sets, initial: false, lidChanged: true),
            [.input, .camera],
            "the lid affects exactly the built-in microphone and camera")
        try expectEqual(
            targetsToApply(previous: sets, current: sets, initial: false, lidChanged: false), [],
            "no transition, no device-set change — nothing applies")
        let withoutSpeaker = deviceSets(Fixtures.devices().filter { $0.uid != "spk" })
        try expectEqual(
            targetsToApply(previous: sets, current: withoutSpeaker, initial: false, lidChanged: true),
            [.output, .input, .camera],
            "a simultaneous output-set change keeps its own trigger")
    }

    // MARK: Executing a plan

    run("activations are only the entries that switch to a different device") {
        let engine = try Fixtures.engine()
        let source = Fixtures.overlay(output: "evolve", input: "mic", camera: "camlink")
        let plan = planApply(source: source, engine: engine, devices: Fixtures.devices(), force: true)
        try expectEqual(
            activations(in: plan).map(\.target), [.input], "output and camera are already on their targets")
    }

    run("a failing write to one target does not skip the others, and the failure is reported") {
        let engine = try Fixtures.engine()
        let base = Fixtures.overlay(output: "spk", input: "mic", camera: "facetime")
        let source = RejectingSource(base: base, rejecting: .output)
        let plan = planApply(source: source, engine: engine, devices: Fixtures.devices(), force: true)
        do {
            try performPlan(plan, on: source, dryRun: false)
            throw UnitTestFailure("a rejected write must surface as an error")
        } catch let failure as CliFailure {
            guard case .software(let message) = failure else {
                throw UnitTestFailure("expected a software failure, got \(failure)")
            }
            try check(message.contains("output"), "the message names the failed target: \(message)")
        }
        try expectEqual(base.defaultDevice(for: .input)?.uid, "evolve", "input was still switched")
        try expectEqual(base.defaultDevice(for: .camera)?.uid, "camlink", "camera was still switched")
        try expectEqual(base.defaultDevice(for: .output)?.uid, "spk", "the rejected output is unchanged")
    }

    // MARK: Lid-closed seam

    run("the lid state comes from the source, so the lid path is testable") {
        let engine = try PriorityEngine(
            config: AppConfig(
                outputs: [],
                inputs: [
                    PriorityEntry(match: "MacBook Pro Microphone", symbol: "laptopcomputer", title: "Built-in"),
                    PriorityEntry(match: "SPEAK 510", symbol: "hifispeaker.fill", title: "Speaker"),
                ],
                fallbackSymbol: nil, debounceMs: nil))
        let source = Fixtures.overlay(output: nil, input: "jabra510")
        func inputTarget(lidClosed: Bool) -> String? {
            planApply(
                source: source, engine: engine, devices: Fixtures.devices(), force: true,
                prioritizationEnabled: true, lidClosed: lidClosed
            )
            .first { $0.target == .input }?.device?.uid
        }
        try expectEqual(inputTarget(lidClosed: false), "mic", "lid open: the built-in tier wins")
        try expectEqual(inputTarget(lidClosed: true), "jabra510", "lid closed: falls through to the next tier")
        try check(!source.lidClosed(), "a plain double reports an open lid")
        let closed = FixtureDeviceSource(
            devices: Fixtures.devices(), defaultOutput: nil, defaultInput: nil, lidClosed: true)
        try check(closed.lidClosed(), "a fixture can carry a closed lid")
        let decoded = try JSONDecoder().decode(
            FixtureData.self, from: Data(#"{"devices": [], "lidClosed": true}"#.utf8))
        try expectEqual(decoded.lidClosed, true, "fixture JSON decodes lidClosed")
    }

    // MARK: Config lock

    run("config lock: a held lock refuses a second holder and frees on release") {
        try withTempDirectory { directory in
            let configPath = directory + "/config.json"
            try expectEqual(ConfigLock.acquire(configPath: configPath), nil, "first acquire succeeds")
            ConfigLock.release(configPath: configPath)

            // Another open file description (as another process would hold) refuses us.
            let rival = open(ConfigLock.path(for: configPath), O_RDWR)
            try check(rival >= 0, "lock file persists after release (it is never unlinked)")
            try check(flock(rival, LOCK_EX | LOCK_NB) == 0, "the released lock can be taken by a rival")
            let refusal = ConfigLock.acquire(configPath: configPath)
            try check(
                refusal?.contains("another configuration window") == true,
                "a held lock is refused: \(refusal ?? "nil")")
            flock(rival, LOCK_UN)
            close(rival)

            try expectEqual(ConfigLock.acquire(configPath: configPath), nil, "acquirable again once the rival let go")
            ConfigLock.release(configPath: configPath)
        }
    }

    // MARK: Saved levels

    run("restore clamps an out-of-range saved level and ignores a non-finite one") {
        func entry(_ level: Float) -> SavedLevel {
            SavedLevel(
                uid: "evolve", name: "Jabra Evolve 75 SE", modelUID: nil, transport: .bluetooth,
                level: level, savedAt: "2026-01-01T00:00:00Z")
        }
        let evolve = Fixtures.devices().first { $0.uid == "evolve" }!
        let source = Fixtures.overlay(output: nil, input: nil, volumes: [.output: ["evolve": 0.3]])
        func restore(_ level: Float) -> LevelRestoreOutcome {
            restoreSavedLevel(
                device: evolve, target: .output, source: source,
                document: LevelsDocument(output: ["evolve": entry(level)], input: [:]),
                connectedUIDs: ["evolve"], perform: true)
        }
        guard case .restored(let clamped, _) = restore(2.5) else {
            throw UnitTestFailure("an out-of-range level should still restore (clamped)")
        }
        try expectEqual(clamped, 1, "clamped to 1")
        try expectEqual(source.volume(for: evolve, target: .output), 1, "the clamped value was written")
        guard case .noEntry = restore(.nan) else {
            throw UnitTestFailure("a NaN level must not be restored")
        }
        try expectEqual(source.volume(for: evolve, target: .output), 1, "nothing was written for NaN")
    }

    run("saving over an unreadable levels file keeps a backup of it") {
        try withTempDirectory { directory in
            let path = directory + "/levels.json"
            try "not json".write(toFile: path, atomically: true, encoding: .utf8)
            try saveLevelsDocument(LevelsDocument.empty, to: path)
            let backups = try FileManager.default.contentsOfDirectory(atPath: directory)
                .filter { $0.hasPrefix("levels.json.invalid-") }
            try expectEqual(backups.count, 1, "exactly one backup")
            let kept = try String(contentsOfFile: directory + "/" + backups[0], encoding: .utf8)
            try expectEqual(kept, "not json", "the original content survives")
            _ = try JSONDecoder().decode(LevelsDocument.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        }
        try withTempDirectory { directory in
            let path = directory + "/levels.json"
            try saveLevelsDocument(LevelsDocument.empty, to: path)
            try saveLevelsDocument(LevelsDocument.empty, to: path)
            let backups = try FileManager.default.contentsOfDirectory(atPath: directory)
                .filter { $0.contains(".invalid-") }
            try check(backups.isEmpty, "a healthy file is never backed up")
        }
    }

    // MARK: launchd label

    run("only plain reverse-DNS style labels are accepted for launchctl targets") {
        for good in ["io.github.afwlehmann.device-priority-sanitizer", "bats.device-priority-sanitizer", "a_b.c-d.1"] {
            try check(isValidLaunchdLabel(good), "\(good) should be valid")
        }
        for bad in ["", "-flag", "a/b", "gui/501/x", "a b", "a;b", "a$(b)", "ä.b"] {
            try check(!isValidLaunchdLabel(bad), "'\(bad)' should be rejected")
        }
    }

    // MARK: Config document limits

    run("a config pattern over the length cap is rejected at load") {
        let pattern = String(repeating: "a", count: 600)
        let json = #"{"outputs": [{"title": "T", "match": "\#(pattern)", "symbol": "mic"}]}"#
        try withTempDirectory { directory in
            let path = directory + "/config.json"
            try json.write(toFile: path, atomically: true, encoding: .utf8)
            do {
                _ = try ConfigDocument.load(path)
                throw UnitTestFailure("an overlong pattern must fail validation")
            } catch let error as ConfigDocumentError {
                guard case .invalidRegex = error else {
                    throw UnitTestFailure("expected invalidRegex, got \(error)")
                }
            }
        }
    }

    run("document rows still classify devices after compiling each tier once") {
        let json = #"{"outputs": [{"title": "Headset", "match": "Evolve", "symbol": "headphones"}]}"#
        try withTempDirectory { directory in
            let path = directory + "/config.json"
            try json.write(toFile: path, atomically: true, encoding: .utf8)
            let rows = try ConfigDocument.load(path).rows(for: .output, devices: Fixtures.devices())
            try expectEqual(rows.priority.first?.connected.map(\.uid), ["evolve"], "tier matches the headset only")
            try check(!rows.available.contains { $0.uid == "evolve" }, "a covered device is not available")
            try check(rows.available.contains { $0.uid == "jabra510" }, "an uncovered device is available")
        }
    }

    // MARK: Cross-process levels store

    run("locked read-modify-write keeps earlier entries and sequential updates accumulate") {
        try withTempDirectory { directory in
            let path = directory + "/state/levels.json"
            func entry(_ uid: String, _ level: Float) -> SavedLevel {
                SavedLevel(
                    uid: uid, name: uid, modelUID: nil, transport: .usb, level: level,
                    savedAt: "2026-01-01T00:00:00Z")
            }
            try mutateLevelsDocument(path) { $0.upsert(entry("a", 0.1), for: .output) }
            try mutateLevelsDocument(path) { $0.upsert(entry("b", 0.2), for: .input) }
            try mutateLevelsDocument(path) { $0.upsert(entry("c", 0.3), for: .output) }
            try mutateLevelsDocument(path) { $0.remove(uid: "a", for: .output) }
            let document = loadLevelsDocument(path)
            try expectEqual(Set(document.output.keys), ["c"], "output entries")
            try expectEqual(Set(document.input.keys), ["b"], "input entries")
            try check(
                FileManager.default.fileExists(atPath: path + ".lock"), "the lock file is kept for the next writer")
        }
    }

    // MARK: Log rotation and file stamps

    run("the agent log reports when it outgrew its cap") {
        try withTempDirectory { directory in
            let log = AgentLog(directory: directory)
            try check(!log.needsRotation(maxBytes: 10), "a missing log never needs rotation")
            try String(repeating: "x", count: 100).write(toFile: log.path, atomically: true, encoding: .utf8)
            try check(log.needsRotation(maxBytes: 10), "100 bytes exceed a 10 byte cap")
            try check(!log.needsRotation(maxBytes: 1_000), "100 bytes fit a 1000 byte cap")
        }
    }

    run("a file's modification date changes when it is rewritten and is nil when absent") {
        try withTempDirectory { directory in
            let path = directory + "/config.json"
            try expectEqual(fileModificationDate(path), nil, "absent file")
            try "{}".write(toFile: path, atomically: true, encoding: .utf8)
            let first = fileModificationDate(path)
            try check(first != nil, "present file has a date")
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: path)
            try check(fileModificationDate(path) != first, "a rewrite is visible as a different stamp")
        }
    }
}
