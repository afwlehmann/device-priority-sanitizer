import AVFoundation
import AppKit
import CoreAudio
import Foundation

// MARK: - Config lookup (I/O boundary)

/// Loads the config JSON; a missing file is a warning (empty priority lists),
/// an unparseable file is `dataInvalid`.
func loadConfig(_ explicitPath: String?) throws -> AppConfig {
    let path = explicitPath ?? defaultConfigPath()
    // A typo in an explicit --config must not silently run with nothing managed.
    if explicitPath != nil, !FileManager.default.fileExists(atPath: path) {
        throw CliFailure.noDevice("config not found at \(path)")
    }
    guard FileManager.default.fileExists(atPath: path) else {
        logStderr("warning: no config found — running with empty priority lists")
        return .empty
    }
    do {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return try JSONDecoder().decode(AppConfig.self, from: data)
    } catch {
        throw CliFailure.dataInvalid("invalid config at \(path): \(error)")
    }
}

/// Real CoreAudio + AVFoundation unless a fixture table was injected
/// (headless test seam).
func makeSource(from options: Options, config: AppConfig) throws -> DeviceSource {
    guard let devicesPath = options.devicesPath else {
        return SystemDeviceSource(manageSoundEffects: config.managesSoundEffects)
    }
    do {
        return try FixtureDeviceSource(path: devicesPath, manageSoundEffects: config.managesSoundEffects)
    } catch {
        throw CliFailure.dataInvalid("invalid devices fixture \(devicesPath): \(error)")
    }
}

// MARK: - Argument parsing (pure fold over argv; failures are typed)

func parseArguments(_ arguments: [String]) throws -> Options {
    var configPath: String?
    var devicesPath: String?
    var statePath: String?
    var levelsPath: String?
    var launchdPlistPath: String?
    var appBundlePath: String?
    var dryRun = false
    var json = false
    var tier: String?
    var helpRequested = false
    var positional: [String] = []

    var iterator = arguments.makeIterator()
    /// The value of a path flag. A missing value — or one that is itself a
    /// flag (`--config --dry-run`) — is a usage error instead of silently
    /// swallowing the next flag as a path.
    func pathValue(for flag: String) throws -> String {
        guard let value = iterator.next(), !value.hasPrefix("--") else {
            throw CliFailure.usage("\(flag) requires a path")
        }
        return value
    }
    var afterTerminator = false
    while let argument = iterator.next() {
        if afterTerminator {
            positional.append(argument)
            continue
        }
        switch argument {
        case "--":
            // Everything after is positional (e.g. a device named "--help").
            afterTerminator = true
        case "--config":
            configPath = try pathValue(for: "--config")
        case "--devices":
            devicesPath = try pathValue(for: "--devices")
        case "--state":
            statePath = try pathValue(for: "--state")
        case "--levels":
            levelsPath = try pathValue(for: "--levels")
        case "--launchd-plist":
            launchdPlistPath = try pathValue(for: "--launchd-plist")
        case "--app-bundle":
            appBundlePath = try pathValue(for: "--app-bundle")
        case "--tier":
            guard let value = iterator.next() else {
                throw CliFailure.usage("--tier requires a title")
            }
            tier = value
        case "--dry-run":
            dryRun = true
        case "--json":
            json = true
        case "--help", "-h":
            helpRequested = true
        default:
            positional.append(argument)
        }
    }
    return Options(
        helpRequested: helpRequested,
        configPath: configPath,
        devicesPath: devicesPath,
        statePath: statePath,
        levelsPath: levelsPath,
        launchdPlistPath: launchdPlistPath,
        appBundlePath: appBundlePath,
        dryRun: dryRun,
        json: json,
        tier: tier,
        positional: positional
    )
}

func printUsage() {
    print(
        """
        Usage: \(programName) [flags] [command]

        Commands:
          list [output|input|camera]    List devices (current marked with *; includes excluded)
          current [output|input|camera] Print current device name(s)
          set <output|input|camera> <name>
                                       Set the default device by name
          set <output|input|camera> --tier <title>
                                       Set the best connected device in a configured tier
          reapply                       Force-apply the configured priority (all managed targets)
          cycle <output|input|camera>  Advance to the next visible device (wrapping)
          enable                        Enable automatic prioritization
          disable                       Disable automatic prioritization
          status [--json]               Show the switch and per-target managed state
          start                         Start the app (launchd agent when installed, else launch the bundle)
          stop                          Stop the app (boots out the launchd agent; manual instances terminate)
          volume get <output|input>      Print the current device's volume (0…1)
          volume set <output|input> <0…1>
                                        Set the current device's volume live
          volume save <output|input>    Save the current device's volume as its restore level
          volume clear <output|input>   Remove the current device's saved restore level
          volume show [--json]         List saved restore levels
          config                        Open the configuration window (AppKit)
          menu-text                     Print the dropdown as deterministic text (test seam)

        Flags:
          --config <path>    Config JSON (default: ~/Library/Application Support/device-priority-sanitizer/config.json)
          --devices <path>   Device table JSON fixture (headless test seam; writes require --dry-run)
          --state <path>     Runtime state JSON (default: ~/Library/Application Support/device-priority-sanitizer/state.json)
          --levels <path>    Saved volume levels JSON (default: ~/Library/Application Support/device-priority-sanitizer/levels.json)
          --tier <title>     Tier for `set` (titles come from the configured tiers)
          --dry-run          Report intended changes without applying them
          --json             Machine-readable output for `list`
          --help             Show this help

        Without a command the app runs as a menubar accessory.

        Cameras follow the system-preferred camera; apps with their own pinned
        camera picker (e.g. Zoom) must be set to "System Default" to follow it.

        Exit codes: 64 usage, 65 invalid config/fixture, 66 no device, 3 ambiguous, 70 software error.
        """
    )
}

func runGUI(
    options: Options,
    config: AppConfig,
    source: DeviceSource,
    engine: PriorityEngine,
    statePath: String
) -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate(
        options: options, config: config, source: source, engine: engine, statePath: statePath
    )
    app.delegate = delegate
    app.run()
    // NSApplication.run never returns on the GUI path; satisfy Never on all
    // paths for the type checker.
    fatalError("unreachable")
}

// MARK: - Standalone configuration window (CLI `config`)

/// Owns the NSApplication lifecycle of a `config` CLI invocation: the process
/// quits when the (only) window closes, releasing the edit lock via the
/// window delegate on the way out.
final class ConfigStandaloneDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

/// Runs the configuration window as its own accessory process. Device
/// enumeration goes through the same source seam (fixtures work for
/// screenshots); a save posts the config-changed notification so a running
/// agent reloads — there is nothing to apply in this process.
func runConfigUI(_ options: Options) -> Never {
    let source = makeSourceOrFail(options)
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = ConfigStandaloneDelegate()
    app.delegate = delegate
    let window = ConfigWindowController(
        configPath: options.configPath ?? defaultConfigPath(),
        statePath: options.statePath ?? defaultStatePath(),
        source: source,
        standalone: true,
        onSaveApply: nil
    )
    // The user declined the recovery of a broken config: nothing to show, and
    // a deliberate decline is not an error (boundary decision, not the view's).
    if window.failedToOpen { exit(0) }
    window.show()
    app.run()
    fatalError("unreachable")
}

// MARK: - Bootstrap (I/O boundary)

/// A device source for commands that need no tier config; a failure is
/// rendered here, at the boundary.
func makeSourceOrFail(_ options: Options) -> DeviceSource {
    do {
        return try makeSource(from: options, config: .empty)
    } catch let failure as CliFailure {
        renderFailure(failure)
    } catch {
        logStderr("unexpected error: \(error)")
        exit(EXIT_FAILURE)
    }
}

func bootstrap(_ options: Options) throws -> (config: AppConfig, engine: PriorityEngine, source: DeviceSource) {
    try bootstrap(options, config: try loadConfig(options.configPath))
}

/// Menubar agent bootstrap: an unusable config must not kill the process —
/// under launchd `KeepAlive` that is an endless restart loop that also rotates
/// the log on every start. Degrade to empty tier lists (nothing is managed, so
/// nothing is written) and keep the menu alive; *Configure Devices…* offers the
/// backup + start-empty recovery for the broken file.
func bootstrapAgent(_ options: Options) throws -> (config: AppConfig, engine: PriorityEngine, source: DeviceSource) {
    do {
        return try bootstrap(options)
    } catch let failure as CliFailure {
        guard case .dataInvalid = failure else { throw failure }
        failure.lines.forEach { logStderr("error: \($0)") }
        logStderr("error: running with empty priority lists until the configuration is fixed")
        return try bootstrap(options, config: .empty)
    }
}

func bootstrap(
    _ options: Options, config: AppConfig
) throws -> (config: AppConfig, engine: PriorityEngine, source: DeviceSource) {
    let engine: PriorityEngine
    do {
        engine = try PriorityEngine(config: config)
    } catch let error as PriorityEngine.InvalidRegexError {
        throw CliFailure.dataInvalid("\(error)")
    }
    let source = try makeSource(from: options, config: config)
    return (config, engine, source)
}

func renderFailure(_ failure: CliFailure) -> Never {
    failure.lines.forEach { line in
        FileHandle.standardError.write(Data("\(line)\n".utf8))
    }
    exit(failure.exitCode)
}

/// Prints command output and exits with its exit code (0 when unset).
func finish(_ output: CommandOutput) -> Never {
    output.lines.forEach { print($0) }
    exit(output.exitCode ?? 0)
}

func main() -> Never {
    do {
        let options = try parseArguments(Array(CommandLine.arguments.dropFirst()))
        if options.helpRequested {
            printUsage()
            exit(0)
        }
        // The prioritization switch is state-only: enable/disable never load
        // the tier config (a broken config must not prevent disabling), and
        // status reads the config leniently without compiling tier regexes.
        // Lifecycle control needs neither config nor engine — stopping the
        // app must always be possible.
        switch options.positional.first {
        case "enable":
            finish(try runPrioritizationSwitch(options, enabled: true))
        case "disable":
            finish(try runPrioritizationSwitch(options, enabled: false))
        case "status":
            finish(try runStatus(options))
        case "start":
            finish(try runAgentCommand(.start, options))
        case "stop":
            finish(try runAgentCommand(.stop, options))
        case "volume":
            // Volume control needs no tier config — only a device source
            // (real, or the `--devices` fixture seam).
            finish(try runVolumeCommand(options, source: makeSourceOrFail(options)))
        case "config":
            try requirePositionalArguments(options, atMost: 1, usage: "config")
            runConfigUI(options)
        default:
            break
        }
        // GUI mode owns agent.log from here on (rotation + stream redirect),
        // so the config warnings below land in the log as well.
        if options.positional.isEmpty {
            setUpAgentLogging()
        }
        let context = options.positional.isEmpty ? try bootstrapAgent(options) : try bootstrap(options)
        guard let command = options.positional.first else {
            runGUI(
                options: options,
                config: context.config,
                source: context.source,
                engine: context.engine,
                statePath: options.statePath ?? defaultStatePath()
            )
        }
        let output = try runCommand(command, options, context.source, context.engine)
        finish(output)
    } catch let failure as CliFailure {
        renderFailure(failure)
    } catch {
        logStderr("unexpected error: \(error)")
        exit(EXIT_FAILURE)
    }
}

main()
