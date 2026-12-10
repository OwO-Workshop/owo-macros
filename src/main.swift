// OwO Macros headless macOS daemon: registers Carbon global hotkeys, probes OwO Mux over its local
// Unix socket, falls back to Ghostty/iTerm2/Terminal AppleScript, and runs user-configured local macros.
// Zero native settings windows, zero menu-bar status items, zero network calls.
import AppKit
import Carbon.HIToolbox
import Darwin
import ServiceManagement
import UserNotifications

let owoFolder = NSString(string: "~/.config/owo").expandingTildeInPath
let legacyUwuFolder = NSString(string: "~/.config/uwu").expandingTildeInPath
let macrosFile = owoFolder + "/macros.toml"
let legacyMacrosBackupFile = owoFolder + "/macros.toml.legacy.bak"
let legacyHardwareFile = owoFolder + "/hardware.toml"
let legacyActionsFile = owoFolder + "/actions.json"
let legacyHotkeysFile = owoFolder + "/hotkeys.json"
let legacyBundleIDs = ["dev.constdecimalserrno.owo-helper", "dev.constdecimalserrno.uwu"]
let owoMuxSocketPath = NSString(string: "~/Library/Application Support/owo/mux/control.sock").expandingTildeInPath
let owoHotKeySignature: OSType = 0x6F77_6F21 // "owo!"
let owoMuxTimeoutMs: Int32 = Int32(defaultMuxProbeTimeoutMs)
let maxConfigFileBytes = 1_048_576
let maxHotkeysFileBytes = 65_536

// Prevent broken local Unix sockets from terminating the process with SIGPIPE.
_ = signal(SIGPIPE, SIG_IGN)

// Dispatch `dock-window` early before single-instance guard, SMAppService, or Carbon hotkey startup.
if CommandLine.arguments.count > 1 && CommandLine.arguments[1] == "dock-window" {
    exit(runDockWindowCLI(Array(CommandLine.arguments.dropFirst(2))))
}

func log(_ line: String) { NSLog("owo-macros: %@", line) }

/// Typed result for reading a bounded user config file so missing files and unreadable/rejected files stay distinct.
enum ConfigFileRead: Equatable {
    case missing
    case loaded(String)
    case unusable(String)
}

enum LocalFileError: Error, LocalizedError {
    case symlinkNotAllowed(String)
    case permissionFailed(String)
    case tempFileCreationFailed(String)
    case writeFailed(String)
    case renameFailed(String)

    var errorDescription: String? {
        switch self {
        case .symlinkNotAllowed(let path): return "refusing symlink at \(path)"
        case .permissionFailed(let path): return "failed to set 0700 permissions on \(path)"
        case .tempFileCreationFailed(let path): return "failed to create temp file in \(path)"
        case .writeFailed(let path): return "failed to write \(path)"
        case .renameFailed(let path): return "failed to atomically replace \(path)"
        }
    }
}

/// Returns true if `path` exists as a symbolic link (without following it).
func isSymlink(_ path: String) -> Bool {
    var st = stat()
    guard lstat(path, &st) == 0 else { return false }
    return (st.st_mode & S_IFMT) == S_IFLNK
}

/// Reads a bounded regular non-symlink UTF-8 file directly from an `O_NOFOLLOW` descriptor,
/// verifying parent directory ownership/permissions to prevent symlink and TOCTOU escapes.
func readBoundedFile(
    at path: String = macrosFile,
    displayPath: String = macrosDisplayPath,
    maxBytes: Int = maxConfigFileBytes
) -> ConfigFileRead {
    let parent = (path as NSString).deletingLastPathComponent
    var parentStat = stat()
    if lstat(parent, &parentStat) != 0 {
        if errno == ENOENT { return .missing }
        return .unusable("couldn't inspect parent folder of \(displayPath)")
    }
    let parentType = parentStat.st_mode & S_IFMT
    if parentType == S_IFLNK {
        log("refusing symlink parent folder for \(displayPath)")
        return .unusable("refusing symlink folder for \(displayPath)")
    }
    guard parentType == S_IFDIR, parentStat.st_uid == getuid(), (parentStat.st_mode & 0o022) == 0 else {
        log("refusing unsafe parent folder permissions/ownership for \(displayPath)")
        return .unusable("unsafe parent folder permissions for \(displayPath)")
    }

    let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    if fd < 0 {
        if errno == ENOENT { return .missing }
        if errno == ELOOP {
            log("refusing symlink at \(displayPath)")
            return .unusable("refusing symlink at \(displayPath)")
        }
        return .unusable("couldn't open \(displayPath)")
    }
    defer { _ = Darwin.close(fd) }

    var st = stat()
    guard fstat(fd, &st) == 0 else {
        return .unusable("couldn't inspect \(displayPath)")
    }
    guard (st.st_mode & S_IFMT) == S_IFREG else {
        return .unusable("\(displayPath) is not a regular file")
    }
    guard st.st_size >= 0, Int(st.st_size) <= maxBytes else {
        return .unusable("\(displayPath) exceeds the \(maxBytes) byte safety limit")
    }

    var data = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
        let remaining = (maxBytes + 1) - data.count
        if remaining <= 0 {
            return .unusable("\(displayPath) exceeds the \(maxBytes) byte safety limit")
        }
        let n = Darwin.read(fd, &buf, min(buf.count, remaining))
        if n > 0 {
            data.append(contentsOf: buf[0..<n])
            continue
        }
        if n == 0 { break }
        if errno == EINTR { continue }
        return .unusable("couldn't read \(displayPath)")
    }
    guard data.count <= maxBytes else {
        return .unusable("\(displayPath) exceeds the \(maxBytes) byte safety limit")
    }
    guard let text = String(data: data, encoding: .utf8) else {
        return .unusable("\(displayPath) is not valid UTF-8")
    }
    return .loaded(text)
}

/// Ensures `path` exists as a real non-symlink directory with strict `0700` permissions.
func ensurePrivateDirectory(_ path: String) throws {
    if isSymlink(path) { throw LocalFileError.symlinkNotAllowed(path) }
    try FileManager.default.createDirectory(
        atPath: path,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
    )
    guard chmod(path, 0o700) == 0 else { throw LocalFileError.permissionFailed(path) }
}

/// Atomically writes `content` to `path` at mode `0600` inside `owoFolder`, refusing symlinks.
func writePrivateFile(_ content: String, to path: String) throws {
    let parent = (path as NSString).deletingLastPathComponent
    try ensurePrivateDirectory(parent)
    if isSymlink(path) { throw LocalFileError.symlinkNotAllowed(path) }

    var template = Array((parent + "/.owo-tmp.XXXXXX").utf8CString)
    let fd = template.withUnsafeMutableBufferPointer { buf -> Int32 in
        guard let base = buf.baseAddress else { return -1 }
        return mkstemp(base)
    }
    guard fd >= 0 else { throw LocalFileError.tempFileCreationFailed(parent) }

    let tempPath = template.withUnsafeBufferPointer { buf -> String in
        guard let base = buf.baseAddress else { return "" }
        return String(cString: base)
    }
    var closed = false
    var renamed = false
    defer {
        if !closed { _ = close(fd) }
        if !renamed, !tempPath.isEmpty { _ = unlink(tempPath) }
    }

    guard fchmod(fd, 0o600) == 0 else { throw LocalFileError.writeFailed(path) }
    let bytes = Array(content.utf8)
    var written = 0
    while written < bytes.count {
        let rc = bytes.withUnsafeBytes { raw -> Int in
            guard let ptr = raw.baseAddress else { return -1 }
            return Darwin.write(fd, ptr.advanced(by: written), bytes.count - written)
        }
        if rc <= 0 {
            if rc < 0 && errno == EINTR { continue }
            throw LocalFileError.writeFailed(path)
        }
        written += rc
    }
    _ = fsync(fd)
    _ = close(fd)
    closed = true

    guard rename(tempPath, path) == 0 else { throw LocalFileError.renameFailed(path) }
    renamed = true
}

/// Non-destructively migrates legacy `[hotkeys]`/`[[macros]]` `macros.toml`, `~/.config/owo/hardware.toml` `[macros]`,
/// `~/.config/owo/actions.json` (+ `hotkeys.json`), or `~/.config/uwu/` to schema-compliant `~/.config/owo/macros.toml` (`0600`).
func migrateLegacyConfigIfNeeded() {
    let fm = FileManager.default
    if fm.fileExists(atPath: macrosFile) || isSymlink(macrosFile) {
        guard !isSymlink(macrosFile),
              case .loaded(let existingRaw) = readBoundedFile(at: macrosFile, displayPath: macrosDisplayPath) else {
            return
        }
        if case .success = parseMacrosToml(existingRaw) {
            return
        }
        switch migrateLegacyMacrosToml(existingRaw) {
        case .success(let migrated):
            do {
                if !fm.fileExists(atPath: legacyMacrosBackupFile), !isSymlink(legacyMacrosBackupFile) {
                    try writePrivateFile(existingRaw, to: legacyMacrosBackupFile)
                }
                try writePrivateFile(migrated, to: macrosFile)
                log("migrated legacy [hotkeys]/[[macros]] \(macrosDisplayPath) to schema v1 (backup at macros.toml.legacy.bak)")
            } catch {
                log("couldn't migrate legacy \(macrosDisplayPath): \(error.localizedDescription)")
            }
        case .failure(let reason):
            log("skipped migrating legacy \(macrosDisplayPath): \(reason)")
        }
        return
    }

    // 1. Prefer legacy ~/.config/owo/hardware.toml [macros] section.
    switch readBoundedFile(at: legacyHardwareFile, displayPath: legacyHardwareDisplayPath) {
    case .loaded(let hardwareRaw):
        switch migrateLegacyHardwareToml(hardwareRaw) {
        case .success(let toml):
            do {
                try writePrivateFile(toml, to: macrosFile)
                log("migrated \(legacyHardwareDisplayPath) [macros] to \(macrosDisplayPath) (0600)")
                return
            } catch {
                log("couldn't write migrated \(macrosDisplayPath): \(error.localizedDescription)")
                return
            }
        case .failure(.noMacrosSection):
            break
        case .failure(let reason):
            log("skipped migrating \(legacyHardwareDisplayPath) [macros]: \(reason)")
        }
    case .unusable(let reason):
        log("skipped migrating \(legacyHardwareDisplayPath): \(reason)")
    case .missing:
        break
    }

    // 2. Fall back to legacy ~/.config/owo/actions.json (+ optional hotkeys.json).
    switch readBoundedFile(at: legacyActionsFile, displayPath: actionsDisplayPath) {
    case .loaded(let actionsRaw):
        let hotkeysRaw: String?
        if case .loaded(let hk) = readBoundedFile(at: legacyHotkeysFile, displayPath: hotkeysDisplayPath, maxBytes: maxHotkeysFileBytes) {
            hotkeysRaw = hk
        } else {
            hotkeysRaw = nil
        }
        switch migrateLegacyJsonToToml(actionsText: actionsRaw, hotkeysText: hotkeysRaw) {
        case .success(let toml):
            do {
                try writePrivateFile(toml, to: macrosFile)
                log("migrated \(actionsDisplayPath) to \(macrosDisplayPath) (0600)")
                return
            } catch {
                log("couldn't write migrated \(macrosDisplayPath): \(error.localizedDescription)")
                return
            }
        case .failure(let reason):
            log("skipped migrating \(actionsDisplayPath): \(reason)")
            return
        }
    case .unusable(let reason):
        log("skipped migrating \(actionsDisplayPath): \(reason)")
        return
    case .missing:
        break
    }

    // 3. Fall back to legacy ~/.config/uwu/actions.json (+ custom scripts/).
    guard !isSymlink(legacyUwuFolder) else { return }
    let legacyUwuActions = legacyUwuFolder + "/actions.json"
    switch readBoundedFile(at: legacyUwuActions, displayPath: "~/.config/uwu/actions.json") {
    case .missing:
        return
    case .unusable(let reason):
        log("skipped migrating legacy ~/.config/uwu/actions.json: \(reason)")
        return
    case .loaded(let raw):
        switch migrateLegacyJsonToToml(actionsText: raw, hotkeysText: nil) {
        case .failure(let reason):
            log("skipped migrating legacy ~/.config/uwu/actions.json: \(reason)")
            return
        case .success(let toml):
            do {
                try writePrivateFile(toml, to: macrosFile)
                log("migrated ~/.config/uwu/actions.json to \(macrosDisplayPath) (0600)")

                let legacyScripts = legacyUwuFolder + "/scripts"
                let newScripts = owoFolder + "/scripts"
                var isDir: ObjCBool = false
                if !fm.fileExists(atPath: newScripts),
                   !isSymlink(newScripts),
                   !isSymlink(legacyScripts),
                   fm.fileExists(atPath: legacyScripts, isDirectory: &isDir),
                   isDir.boolValue {
                    try fm.copyItem(atPath: legacyScripts, toPath: newScripts)
                    _ = chmod(newScripts, 0o700)
                    log("copied legacy custom scripts to ~/.config/owo/scripts")
                }
            } catch {
                log("couldn't migrate legacy ~/.config/uwu config: \(error.localizedDescription)")
            }
        }
    }
}

/// Terminates any running legacy `dev.constdecimalserrno.owo-helper` or `dev.constdecimalserrno.uwu` process
/// so global Carbon hotkeys never collide after upgrade.
func retireLegacyHelperInstances() {
    var legacyApps: [NSRunningApplication] = []
    for legacyID in legacyBundleIDs {
        legacyApps.append(contentsOf: NSRunningApplication.runningApplications(withBundleIdentifier: legacyID))
    }
    guard !legacyApps.isEmpty else { return }
    for app in legacyApps {
        log("retiring running legacy \(app.bundleIdentifier ?? "unknown") instance (pid \(app.processIdentifier))")
        app.terminate()
    }
    let deadline = Date().addingTimeInterval(0.3)
    while Date() < deadline && legacyApps.contains(where: { !$0.isTerminated }) {
        Thread.sleep(forTimeInterval: 0.02)
    }
    for app in legacyApps where !app.isTerminated {
        log("force-terminating unresponsive legacy \(app.bundleIdentifier ?? "unknown") instance (pid \(app.processIdentifier))")
        app.forceTerminate()
    }
}

/// Finds the `owo` CLI binary in standard local installation paths.
func findOwoCLI() -> String? {
    let candidates = [
        "/opt/homebrew/bin/owo",
        "/usr/local/bin/owo",
        NSString(string: "~/.local/bin/owo").expandingTildeInPath,
        NSString(string: "~/.cargo/bin/owo").expandingTildeInPath,
    ]
    return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
}

/// Posts a macOS notification instructing the user to install `owo` via Homebrew (zero native windows).
func postMissingOwoNotification(synchronous: Bool = false) {
    let title = "OwO Macros"
    let fallbackScript = "display notification \(quoted(missingOwoNotificationBody)) with title \(quoted(title))"
    if synchronous || Bundle.main.bundleIdentifier == nil {
        _ = applescript(fallbackScript)
        return
    }
    let center = UNUserNotificationCenter.current()
    center.requestAuthorization(options: [.alert]) { granted, error in
        guard granted, error == nil else {
            if let error {
                log("notification authorization failed: \(error.localizedDescription); falling back to AppleScript notification")
            }
            DispatchQueue.main.async { _ = applescript(fallbackScript) }
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = missingOwoNotificationBody
        let request = UNNotificationRequest(
            identifier: "dev.constdecimalserrno.owo-macros.missing-owo",
            content: content,
            trigger: nil
        )
        center.add(request) { addError in
            if let addError {
                log("failed to deliver notification: \(addError.localizedDescription); falling back to AppleScript notification")
                DispatchQueue.main.async { _ = applescript(fallbackScript) }
            }
        }
    }
}

/// Opens the headless config surface (`owo ui macros --detach` or `macros/setup`) when `owo` is installed,
/// or posts a macOS notification with `brew install OwO-Workshop/owo/owo` when absent.
func openMacrosConfigUI(surface: LaunchSurface = .macros, synchronousNotification: Bool = false) {
    guard let args = owoUILaunchArguments(for: surface) else { return }
    guard let owoBin = findOwoCLI() else {
        log("owo CLI not found; install with `\(missingOwoInstallCommand)` and run `owo \(args.joined(separator: " "))`")
        postMissingOwoNotification(synchronous: synchronousNotification)
        return
    }
    log("opening owo \(args.joined(separator: " "))")
    launch(owoBin, args)
}

/// Opens the Pillar 5 Micro-Approval surface (`owo ui approve --detach`) when `owo` is installed.
func openApprovalUI() {
    let args = ["ui", "approve", "--detach"]
    guard let owoBin = findOwoCLI() else {
        log("owo CLI not found; install with `\(missingOwoInstallCommand)` and run `owo ui approve`")
        postMissingOwoNotification(synchronous: false)
        return
    }
    log("opening owo \(args.joined(separator: " "))")
    launch(owoBin, args)
}

// `--uninstall` removes only the login item; install.sh uninstall handles app bundles and defaults.
if CommandLine.arguments.contains("--uninstall") {
    do { try SMAppService.mainApp.unregister(); log("removed from login items") }
    catch { log("couldn't remove from login items: \(error)") }
    exit(0)
}

// Refuse to register login items or populate config when run straight out of a mounted DMG or App Translocation.
if Bundle.main.bundlePath.hasPrefix("/Volumes/") || Bundle.main.bundlePath.contains("/AppTranslocation/") {
    log("refusing to run from mounted disk image or App Translocation; drag OwO Macros.app to /Applications first")
    exit(1)
}

retireLegacyHelperInstances()

// Single-instance guard so two copies never fight over Carbon hotkeys.
if let bundleID = Bundle.main.bundleIdentifier,
   NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains(where: { $0.processIdentifier != getpid() }) {
    log("already running; opening owo ui macros and exiting")
    openMacrosConfigUI(surface: decideLaunchSurface(isFirstRun: false, isLoginItemLaunch: false, isRelaunch: true), synchronousNotification: true)
    exit(0)
}

if SMAppService.mainApp.status != .enabled {
    do { try SMAppService.mainApp.register(); log("registered as login item") }
    catch { log("couldn't register login item: \(error)") }
}

migrateLegacyConfigIfNeeded()

// Seed default macros.toml (0600) and examples/ into ~/.config/owo (0700) on first launch without overwriting edits.
var didSeedDefaultConfig = false
do {
    try ensurePrivateDirectory(owoFolder)
    let fm = FileManager.default
    let hasAnyConfig = fm.fileExists(atPath: macrosFile)
        || isSymlink(macrosFile)
    if !hasAnyConfig,
       let shippedMacros = Bundle.main.resourceURL?.appendingPathComponent("macros.toml").path {
        let content = try String(contentsOfFile: shippedMacros, encoding: .utf8)
        try writePrivateFile(content, to: macrosFile)
        didSeedDefaultConfig = true
        log("installed default \(macrosDisplayPath) (0600)")
    }
    let examplesDst = owoFolder + "/examples"
    if !fm.fileExists(atPath: examplesDst),
       !isSymlink(examplesDst),
       let shippedExamples = Bundle.main.resourceURL?.appendingPathComponent("examples").path {
        try fm.copyItem(atPath: shippedExamples, toPath: examplesDst)
        log("installed default examples at ~/.config/owo/examples")
    }
} catch {
    log("couldn't initialize ~/.config/owo: \(error.localizedDescription)")
}

// Active global hotkey registrations and config loaded from `~/.config/owo/macros.toml`.
var registeredKeys: [(code: UInt32, name: String, key: Key)] = []
private var registeredHotKeyRefs: [EventHotKeyRef] = []
private var lastConfigFileState: ConfigFileRead = .missing
private var activeConfig: MacrosConfig = .default

/// Reads and validates `~/.config/owo/macros.toml` (returning `.default` when missing or invalid).
func loadConfigFromDisk(prefetchedToml: ConfigFileRead? = nil) -> (config: MacrosConfig, warning: String?, fileState: ConfigFileRead) {
    let tomlState = prefetchedToml ?? readBoundedFile(at: macrosFile, displayPath: macrosDisplayPath)
    switch tomlState {
    case .loaded(let content):
        switch parseMacrosToml(content) {
        case .success(let config):
            return (config, nil, tomlState)
        case .failure(let error):
            return (.default, error.description, tomlState)
        }
    case .unusable(let reason):
        return (.default, reason, tomlState)
    case .missing:
        return (.default, nil, .missing)
    }
}

/// Replaces all active Carbon global hotkey registrations for `config`.
private let hotkeyCountLock = NSLock()
private var cachedRegisteredHotkeyCount = 0

/// Returns the current registered Carbon hotkey count without blocking on `DispatchQueue.main`.
func currentRegisteredHotkeyCount() -> Int {
    hotkeyCountLock.lock()
    defer { hotkeyCountLock.unlock() }
    return cachedRegisteredHotkeyCount
}

func registerHotkeys(using config: MacrosConfig) {
    guard let bindings = resolveCarbonHotkeys(config) else {
        log("refusing invalid hotkey config")
        return
    }

    for ref in registeredHotKeyRefs {
        let status = UnregisterEventHotKey(ref)
        if status != noErr {
            log("couldn't unregister previous hotkey (error \(status))")
        }
    }
    registeredHotKeyRefs.removeAll()
    registeredKeys = bindings
    hotkeyCountLock.lock()
    cachedRegisteredHotkeyCount = bindings.count
    hotkeyCountLock.unlock()
    activeConfig = config

    if bindings.isEmpty {
        log("macros disabled in \(macrosDisplayPath); unregistered global hotkeys")
        owoCtlClient?.publishLiveState()
        return
    }

    for (index, entry) in registeredKeys.enumerated() {
        for modifiers in [0, controlKey, optionKey, shiftKey, cmdKey] {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: owoHotKeySignature, id: UInt32(index))
            let status = RegisterEventHotKey(entry.code, UInt32(modifiers), id, GetApplicationEventTarget(), 0, &ref)
            if status == noErr, let ref {
                registeredHotKeyRefs.append(ref)
            } else {
                log("couldn't register \(entry.key) on \(entry.name) with modifiers \(modifiers) (error \(status); another app may hold this hotkey)")
            }
        }
    }
    owoCtlClient?.publishLiveState()
}

/// Compares two resolved Carbon binding arrays for equality.
private func bindingsEqual(
    _ lhs: [(code: UInt32, name: String, key: Key)],
    _ rhs: [(code: UInt32, name: String, key: Key)]
) -> Bool {
    guard lhs.count == rhs.count else { return false }
    for (a, b) in zip(lhs, rhs) {
        if a.code != b.code || a.name != b.name || a.key != b.key { return false }
    }
    return true
}

/// Applies a validated brokered `macros.toml` payload from `owod` `config.get`, deduplicating against disk reloads.
func applyBrokeredConfig(_ brokered: BrokeredMacrosConfig) {
    guard shouldApplyBrokeredConfigReload(
        incomingConfig: brokered.config,
        currentConfig: activeConfig
    ) else {
        return
    }
    // Refresh cached disk state so a concurrent ConfigWatcher notification for the same write won't double-reload.
    let diskState = readBoundedFile(at: macrosFile, displayPath: macrosDisplayPath)
    if case .loaded(let content) = diskState,
       case .success(let parsed) = parseMacrosToml(content),
       parsed == brokered.config {
        lastConfigFileState = diskState
    }
    activeConfig = brokered.config
    if let nextBindings = resolveCarbonHotkeys(brokered.config),
       !bindingsEqual(registeredKeys, nextBindings) {
        registerHotkeys(using: brokered.config)
        let boundNames = nextBindings.map(\.name).joined(separator: ",")
        log("reloaded brokered config (gen=\(brokered.generation), profile=\(brokered.config.keypadProfile.rawValue), enabled=\(brokered.config.enabled), keys=\(boundNames))")
    } else {
        owoCtlClient?.publishLiveState()
    }
}

/// Reloads active config and Carbon hotkeys if `~/.config/owo/macros.toml` changed externally.
func reloadConfigIfChanged(prefetchedToml: ConfigFileRead? = nil) {
    if let prefetchedToml, prefetchedToml != .missing, prefetchedToml == lastConfigFileState {
        return
    }
    let loaded = loadConfigFromDisk(prefetchedToml: prefetchedToml)
    guard loaded.fileState != lastConfigFileState else { return }
    lastConfigFileState = loaded.fileState
    if let warning = loaded.warning {
        log("ignoring invalid config reload: \(warning)")
        owoCtlClient?.publishLiveState()
        return
    }
    if loaded.config == activeConfig {
        owoCtlClient?.publishLiveState()
        return
    }
    owoCtlClient?.clearLastConfigBlake3()
    activeConfig = loaded.config
    guard let nextBindings = resolveCarbonHotkeys(loaded.config),
          !bindingsEqual(registeredKeys, nextBindings) else {
        owoCtlClient?.publishLiveState()
        return
    }
    registerHotkeys(using: loaded.config)
    let boundNames = nextBindings.map(\.name).joined(separator: ",")
    log("reloaded config (profile=\(loaded.config.keypadProfile.rawValue), enabled=\(loaded.config.enabled), keys=\(boundNames))")
}

func remainingMs(until deadline: DispatchTime) -> Int32 {
    let now = DispatchTime.now().uptimeNanoseconds
    let end = deadline.uptimeNanoseconds
    if now >= end { return 0 }
    let diffMs = (end - now) / 1_000_000
    return Int32(min(diffMs, UInt64(Int32.max)))
}

func waitSocket(_ fd: Int32, events: Int16, until deadline: DispatchTime) -> Bool {
    var pfd = pollfd(fd: fd, events: events, revents: 0)
    while true {
        let timeout = remainingMs(until: deadline)
        guard timeout > 0 else { return false }
        let rc = Darwin.poll(&pfd, 1, timeout)
        if rc > 0 { return (pfd.revents & (events | Int16(POLLHUP))) != 0 && (pfd.revents & Int16(POLLERR | POLLNVAL)) == 0 }
        if rc < 0 && errno == EINTR { continue }
        return false
    }
}

/// Sends one newline-delimited JSON-RPC 2.0 request to OwO Mux's local `control.sock` within a strict total timeout.
func owoMuxRequest(_ jsonLine: String, timeoutMs: Int32 = owoMuxTimeoutMs) -> Data? {
    let socketPath = owoMuxSocketPath
    guard isSafeLocalSocket(socketPath, requirePrivateParent: true) else { return nil }
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { _ = Darwin.close(fd) }

    var noSigPipe: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

    let flags = fcntl(fd, F_GETFL, 0)
    guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return nil }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(socketPath.utf8CString)
    let sunPathCapacity = MemoryLayout.size(ofValue: addr.sun_path)
    guard pathBytes.count <= sunPathCapacity else { return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { dst in
        pathBytes.withUnsafeBytes { src in
            dst.copyMemory(from: src)
        }
    }

    let deadline = DispatchTime.now() + .milliseconds(Int(timeoutMs))
    let connectRC = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    if connectRC != 0 {
        guard errno == EINPROGRESS else { return nil }
        guard waitSocket(fd, events: Int16(POLLOUT), until: deadline) else { return nil }
        var soError: Int32 = 0
        var soLen = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &soLen) == 0, soError == 0 else { return nil }
    }

    if case .failure(let err) = verifyLocalUnixPeer(fd) {
        log("owoMuxRequest rejecting peer: \(err.message)")
        return nil
    }

    let payload = Array((jsonLine + "\n").utf8)
    var sent = 0
    while sent < payload.count {
        let n = payload.withUnsafeBytes { raw -> Int in
            guard let ptr = raw.baseAddress else { return -1 }
            return Darwin.write(fd, ptr.advanced(by: sent), payload.count - sent)
        }
        if n > 0 {
            sent += n
            continue
        }
        if n < 0 && errno == EINTR { continue }
        if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
            guard waitSocket(fd, events: Int16(POLLOUT), until: deadline) else { return nil }
            continue
        }
        return nil
    }

    var response = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while response.count < maxOwoMuxResponseBytes {
        let n = Darwin.read(fd, &buf, min(buf.count, maxOwoMuxResponseBytes - response.count))
        if n > 0 {
            if let newlineIdx = buf[0..<n].firstIndex(of: 0x0A) {
                response.append(contentsOf: buf[0..<newlineIdx])
                return response
            }
            response.append(contentsOf: buf[0..<n])
            continue
        }
        if n == 0 {
            return response.isEmpty ? nil : response
        }
        if errno == EINTR { continue }
        if errno == EAGAIN || errno == EWOULDBLOCK {
            guard waitSocket(fd, events: Int16(POLLIN), until: deadline) else { return nil }
            continue
        }
        return nil
    }
    return nil
}

/// Probes OwO Mux via `owod.sock` (`state.get` -> `command.invoke` `mux.list_sessions`) when connected,
/// falling back transparently to direct `control.sock` within configured `timeoutMs` (`50..2000`, default `500 ms`).
func probeOwoMux(timeoutMs: Int32 = owoMuxTimeoutMs) -> (live: Bool, hasAttention: Bool) {
    let connected = owoCtlClient?.isConnected == true
    let stateTableMux: (live: Bool, hasAttention: Bool)? = {
        guard connected, let ctl = owoCtlClient else { return nil }
        if let stateResult = ctl.getState(serviceId: "mux", timeoutMs: Int(timeoutMs)),
           let parsed = parseOwoCtlMuxStateGetResult(stateResult) {
            return parsed
        }
        if let output = ctl.invokeCommand("mux.list_sessions", timeoutMs: Int(timeoutMs)),
           output["sessions"] is [[String: Any]] {
            return parseOwoCtlMuxSessionsOutput(output)
        }
        return nil
    }()
    if let stateTableMux {
        return stateTableMux
    }
    let request = #"{"jsonrpc":"2.0","id":1,"method":"ctl/call","params":{"name":"list_sessions","arguments":{}}}"#
    guard let reply = owoMuxRequest(request, timeoutMs: timeoutMs) else { return (false, false) }
    return parseOwoMuxSessionsResponse(reply, expectedId: 1)
}

@discardableResult
func dispatchOwoMuxNextAttention(fallbackToCycle: Bool = true, timeoutMs: Int32 = owoMuxTimeoutMs) -> (ok: Bool, route: String, action: String) {
    let route = resolveOwoMuxHopRoute(
        owodConnected: owoCtlClient?.isConnected == true,
        stateTableMux: (live: true, hasAttention: true),
        directMux: (live: true, hasAttention: true),
        key: .cycle
    )
    if case .owodCommand(let primary, let alias, _) = route, let ctl = owoCtlClient {
        if let output = ctl.invokeCommand(primary, timeoutMs: Int(timeoutMs))
            ?? ctl.invokeCommand(alias, timeoutMs: Int(timeoutMs)) {
            if jsonStrictBool(output["focused"]) == true {
                return (true, "owod_mux", "next_attention")
            }
            if fallbackToCycle {
                return dispatchOwoMuxCycleNext(timeoutMs: timeoutMs)
            } else {
                log("owo-mux next_attention via owod.sock found no attention/error session to focus")
                return (false, "owod_mux", "nothing")
            }
        }
    }
    let req = #"{"jsonrpc":"2.0","id":1,"method":"ctl/call","params":{"name":"focus_next_attention","arguments":{}}}"#
    guard let reply = owoMuxRequest(req, timeoutMs: timeoutMs) else {
        log("owo-mux focus_next_attention request did not complete")
        return (false, "direct_mux", "nothing")
    }
    if parseOwoMuxFocusResult(reply, expectedId: 1) {
        return (true, "direct_mux", "next_attention")
    }
    if fallbackToCycle {
        // Attention cleared between probe and dispatch; cycle to the next OwO Mux session.
        return dispatchOwoMuxCycleNext(timeoutMs: timeoutMs)
    } else {
        log("owo-mux focus_next_attention found no attention/error session to focus")
        return (false, "direct_mux", "nothing")
    }
}

@discardableResult
func dispatchOwoMuxCycleNext(timeoutMs: Int32 = owoMuxTimeoutMs) -> (ok: Bool, route: String, action: String) {
    let route = resolveOwoMuxHopRoute(
        owodConnected: owoCtlClient?.isConnected == true,
        stateTableMux: (live: true, hasAttention: false),
        directMux: (live: true, hasAttention: false),
        key: .cycle
    )
    if case .owodCommand(let primary, let alias, let direction) = route, let ctl = owoCtlClient {
        let args: [String: Any] = direction.map { ["direction": $0] } ?? [:]
        if ctl.invokeCommand(primary, arguments: args, timeoutMs: Int(timeoutMs)) != nil
            || ctl.invokeCommand(alias, arguments: args, timeoutMs: Int(timeoutMs)) != nil {
            return (true, "owod_mux", "cycle_sessions")
        }
    }
    let req = #"{"jsonrpc":"2.0","id":1,"method":"ctl/call","params":{"name":"cycle_session","arguments":{"direction":"next"}}}"#
    guard let reply = owoMuxRequest(req, timeoutMs: timeoutMs) else {
        log("owo-mux cycle_session request did not complete")
        return (false, "direct_mux", "nothing")
    }
    if parseOwoMuxResult(reply, expectedId: 1) == nil {
        log("owo-mux cycle_session returned an error response")
        return (false, "direct_mux", "nothing")
    }
    return (true, "direct_mux", "cycle_sessions")
}

// Fallback AppleScripts for Ghostty, iTerm2, and Apple Terminal when OwO Mux is not running.
let scripts: [String: (list: String, focus: (String) -> String)] = [
    "com.googlecode.iterm2": (list: """
        set sep to character id 9
        tell application id "com.googlecode.iterm2"
            set out to ""
            repeat with w in windows
                set flags to ""
                if miniaturized of w then set flags to "minimized"
                if is hotkey window of w then set flags to flags & " dropdown"
                set wid to id of w
                repeat with t in tabs of w
                    set ti to «property Indx» of t
                    set pane to 0
                    repeat with s in sessions of t
                        set pane to pane + 1
                        set out to out & "session" & sep & wid & sep & ti & sep & pane & sep & (id of s) & sep & flags & linefeed
                    end repeat
                end repeat
            end repeat
            try
                set out to out & "current" & sep & (id of current session of current window) & linefeed
            end try
            return out
        end tell
        """,
        focus: { id in """
        tell application id "com.googlecode.iterm2"
            repeat with w in (get windows)
                repeat with t in (get tabs of w)
                    repeat with s in (get sessions of t)
                        if id of s is \(quoted(id)) then
                            select s
                            select t
                            select w
                            activate
                            return
                        end if
                    end repeat
                end repeat
            end repeat
        end tell
        """ }),
    "com.mitchellh.ghostty": (list: """
        set sep to character id 9
        tell application id "com.mitchellh.ghostty"
            set out to ""
            repeat with w in windows
                set wid to id of w
                repeat with t in tabs of w
                    set ti to index of t
                    set pane to 0
                    repeat with s in terminals of t
                        set pane to pane + 1
                        set out to out & "session" & sep & wid & sep & ti & sep & pane & sep & (id of s) & sep & linefeed
                    end repeat
                end repeat
            end repeat
            try
                set out to out & "current" & sep & (id of focused terminal of selected tab of front window) & linefeed
            end try
            return out
        end tell
        """,
        focus: { id in """
        tell application id "com.mitchellh.ghostty"
            focus terminal id \(quoted(id))
            activate
        end tell
        """ }),
    "com.apple.Terminal": (list: """
        set sep to character id 9
        tell application id "com.apple.Terminal"
            set out to ""
            set frontWid to ""
            try
                set frontWid to (id of front window as text)
            end try
            repeat with w in windows
                set flags to ""
                if miniaturized of w then set flags to "minimized"
                set wid to (id of w as text)
                set ti to 0
                repeat with t in tabs of w
                    set ti to ti + 1
                    set sid to wid & ":" & ti
                    set out to out & "session" & sep & wid & sep & ti & sep & 1 & sep & sid & sep & flags & linefeed
                    if wid is frontWid and selected of t then
                        set out to out & "current" & sep & sid & linefeed
                    end if
                end repeat
            end repeat
            return out
        end tell
        """,
        focus: { id in """
        tell application id "com.apple.Terminal"
            repeat with w in (get windows)
                set wid to (id of w as text)
                set ti to 0
                repeat with t in (get tabs of w)
                    set ti to ti + 1
                    if (wid & ":" & ti) is \(quoted(id)) then
                        set selected of t to true
                        set index of w to 1
                        activate
                        return
                    end if
                end repeat
            end repeat
        end tell
        """ }),
]

var lastTerminal: String?
NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
    let app = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
    if let app, allFallbackTerminalBundleIDs.contains(app) { lastTerminal = app }
}

func pressed(_ key: Key) {
    let tomlState = readBoundedFile(at: macrosFile, displayPath: macrosDisplayPath)
    reloadConfigIfChanged(prefetchedToml: tomlState)

    if key != .cycle {
        switch tomlState {
        case .loaded(let toml):
            return act(decide(key, actionWorld(macrosToml: toml)), key)
        case .unusable(let reason):
            return act(.nothing(reason), key)
        case .missing:
            return act(decide(key, actionWorld(macrosToml: nil)), key)
        }
    }

    _ = performHopWithOutcome(prefetchedToml: tomlState)
}

/// Executes the `F13` Hop flow and returns its structured routing outcome (shared by physical `F13` and `owo_macros_hop`).
func performHopWithOutcome(prefetchedToml: ConfigFileRead? = nil) -> MacrosHopOutcome {
    let tomlState = prefetchedToml ?? readBoundedFile(at: macrosFile, displayPath: macrosDisplayPath)
    if prefetchedToml == nil {
        reloadConfigIfChanged(prefetchedToml: tomlState)
    }

    var world = World()
    var effectiveConfig = activeConfig
    if case .loaded(let toml) = tomlState {
        switch parseMacrosToml(toml) {
        case .failure(let error):
            let reason = error.description
            act(.nothing(reason), .cycle)
            return MacrosHopOutcome(status: "noop", route: "none", action: "nothing", targetApp: nil, sessionId: nil, reason: reason)
        case .success(let parsed):
            effectiveConfig = parsed
            if !parsed.enabled {
                let reason = "macros are disabled in macros.toml"
                act(.nothing(reason), .cycle)
                return MacrosHopOutcome(status: "noop", route: "none", action: "nothing", targetApp: nil, sessionId: nil, reason: reason)
            }
        }
    } else if case .unusable(let reason) = tomlState {
        act(.nothing(reason), .cycle)
        return MacrosHopOutcome(status: "noop", route: "none", action: "nothing", targetApp: nil, sessionId: nil, reason: reason)
    } else if !effectiveConfig.enabled {
        let reason = "macros are disabled in macros.toml"
        act(.nothing(reason), .cycle)
        return MacrosHopOutcome(status: "noop", route: "none", action: "nothing", targetApp: nil, sessionId: nil, reason: reason)
    }

    let timeoutMs = Int32(effectiveConfig.muxProbeTimeoutMs)
    let mux = probeOwoMux(timeoutMs: timeoutMs)
    world.owoMuxLive = mux.live
    world.owoMuxHasAttention = mux.hasAttention
    world.fallbackTerminals = effectiveConfig.fallbackTerminals

    if !mux.live {
        world.frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        world.lastTerminal = lastTerminal
        for app in effectiveConfig.fallbackTerminals.map(\.bundleID)
            where !NSRunningApplication.runningApplications(withBundleIdentifier: app).isEmpty {
            if let spec = scripts[app] {
                world.listings[app] = applescript(spec.list)
            }
        }
    }

    let effect = decide(.cycle, world)

    switch effect {
    case .owoMuxNextAttention:
        log("\(Key.cycle): focusing next-attention session in OwO Mux")
        let res = dispatchOwoMuxNextAttention(fallbackToCycle: true, timeoutMs: timeoutMs)
        return MacrosHopOutcome(
            status: res.ok ? "ok" : "noop",
            route: res.ok ? res.route : "none",
            action: res.action,
            targetApp: res.ok ? "dev.constdecimalserrno.owo-mux" : nil,
            sessionId: nil,
            reason: res.ok ? nil : "OwO Mux hop request did not complete"
        )
    case .owoMuxCycleNext:
        log("\(Key.cycle): cycling to next session in OwO Mux")
        let res = dispatchOwoMuxCycleNext(timeoutMs: timeoutMs)
        return MacrosHopOutcome(
            status: res.ok ? "ok" : "noop",
            route: res.ok ? res.route : "none",
            action: res.action,
            targetApp: res.ok ? "dev.constdecimalserrno.owo-mux" : nil,
            sessionId: nil,
            reason: res.ok ? nil : "OwO Mux hop request did not complete"
        )
    case .focus(let app, let session):
        act(effect, .cycle, timeoutMs: timeoutMs)
        return MacrosHopOutcome(
            status: "ok",
            route: "fallback_terminal",
            action: "focus",
            targetApp: app,
            sessionId: session,
            reason: nil
        )
    case .activate(let app):
        act(effect, .cycle, timeoutMs: timeoutMs)
        return MacrosHopOutcome(
            status: "ok",
            route: "fallback_terminal",
            action: "activate",
            targetApp: app,
            sessionId: nil,
            reason: nil
        )
    case .nothing(let why):
        act(effect, .cycle, timeoutMs: timeoutMs)
        return MacrosHopOutcome(
            status: "noop",
            route: "none",
            action: "nothing",
            targetApp: nil,
            sessionId: nil,
            reason: why
        )
    case .type, .run, .script:
        return MacrosHopOutcome(
            status: "noop",
            route: "none",
            action: "nothing",
            targetApp: nil,
            sessionId: nil,
            reason: "unexpected non-hop effect"
        )
    }
}

/// Runs `performHopWithOutcome()` on the main thread for `owo_macros_hop` RPC/IPC calls.
func performHopFromRpc() -> MacrosHopOutcome {
    if Thread.isMainThread {
        return performHopWithOutcome()
    }
    return DispatchQueue.main.sync {
        performHopWithOutcome()
    }
}

/// Forces `reloadConfigIfChanged()` on the main thread and returns the refreshed config/warning/hotkey state.
func reloadConfigFromRpc() -> MacrosReloadOutcome {
    let perform: () -> MacrosReloadOutcome = {
        reloadConfigIfChanged()
        let loaded = loadConfigFromDisk()
        return MacrosReloadOutcome(
            config: loaded.config,
            configWarning: loaded.warning,
            registeredHotkeyCount: currentRegisteredHotkeyCount()
        )
    }
    if Thread.isMainThread {
        return perform()
    }
    return DispatchQueue.main.sync(execute: perform)
}

private func scriptNodeMeta(from st: stat) -> ScriptNodeMeta {
    let fileType = st.st_mode & S_IFMT
    return ScriptNodeMeta(
        isSymlink: fileType == S_IFLNK,
        isDirectory: fileType == S_IFDIR,
        isRegularFile: fileType == S_IFREG,
        uid: st.st_uid,
        mode: UInt16(st.st_mode & 0o7777)
    )
}

/// Inspects a single path with `lstat()` without following symlinks; returns `(nil, nil)` on `ENOENT`.
private func lstatNodeMeta(at path: String, errorLabel: String) -> (meta: ScriptNodeMeta?, error: String?) {
    var st = stat()
    if lstat(path, &st) == 0 {
        return (scriptNodeMeta(from: st), nil)
    }
    if errno == ENOENT {
        return (nil, nil)
    }
    return (nil, "couldn't inspect \(errorLabel)")
}

/// Returns true when `path` resolves to an executable regular file (never a directory).
private func isExecutableRegularFile(_ path: String) -> Bool {
    var st = stat()
    guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
    return access(path, X_OK) == 0
}

/// Inspects a script and its ancestor/parent directories via `lstat()` without following symlinks, delegating policy to `classifyScriptFile`.
/// shortcut: macOS lacks `fexecve`, so `Process.run` executes by path after `lstat` validation; upgrade if Apple adds fd-based exec.
func inspectScriptFile(at path: String) -> File {
    let parent = (path as NSString).deletingLastPathComponent
    var ancestor = (parent as NSString).deletingLastPathComponent
    while !ancestor.isEmpty && ancestor != "/" {
        if isSymlink(ancestor) {
            return .rejected("refusing script under symlink ancestor directory for \(path)")
        }
        let next = (ancestor as NSString).deletingLastPathComponent
        if next == ancestor { break }
        ancestor = next
    }

    let parentProbe = lstatNodeMeta(at: parent, errorLabel: "parent directory for \(path)")
    if let error = parentProbe.error { return .rejected(error) }
    let parentMeta = parentProbe.meta

    let fileMeta: ScriptNodeMeta?
    if let parentMeta, parentMeta.isDirectory, !parentMeta.isSymlink {
        let fileProbe = lstatNodeMeta(at: path, errorLabel: "script at \(path)")
        if let error = fileProbe.error { return .rejected(error) }
        fileMeta = fileProbe.meta
    } else {
        fileMeta = nil
    }

    return classifyScriptFile(path: path, parent: parentMeta, file: fileMeta, expectedUid: getuid())
}

func actionWorld(macrosToml: String?) -> World {
    World(macrosToml: macrosToml, folder: owoFolder, home: NSHomeDirectory(), file: inspectScriptFile(at:))
}

private let macroExecLock = NSLock()
private var activeMacroExecutionCount = 0

private func beginMacroExecution() {
    macroExecLock.lock()
    activeMacroExecutionCount += 1
    macroExecLock.unlock()
}

private func endMacroExecution() {
    macroExecLock.lock()
    activeMacroExecutionCount = max(0, activeMacroExecutionCount - 1)
    macroExecLock.unlock()
}

private func isAnyMacroExecuting() -> Bool {
    macroExecLock.lock()
    defer { macroExecLock.unlock() }
    return activeMacroExecutionCount > 0
}

private func emitTriggerMetadataIfSlot(_ key: Key, fallbackKind: MacroActionKind) {
    guard case .slot(let slot) = key else { return }
    let action = activeConfig.actions[slot] ?? MacroAction(label: nil, kind: fallbackKind)
    owoCtlClient?.emitMacrosTrigger(slot: slot, action: action)
}

/// Executes an already-approved `MacroAction` directly without re-reading `macros.toml` (avoiding TOCTOU).
func executeApprovedMacroAction(slot: MacroSlot, action: MacroAction) {
    switch action.kind {
    case .type(let text):
        act(.type(text), .slot(slot))
    case .run(let argv):
        act(.run(argv), .slot(slot))
    case .script:
        var single = MacrosConfig.default
        single.actions = [slot: action]
        let toml = formatMacrosToml(single)
        act(decide(.slot(slot), actionWorld(macrosToml: toml)), .slot(slot))
    }
}

func act(_ effect: Effect, _ key: Key, timeoutMs: Int32 = Int32(activeConfig.muxProbeTimeoutMs)) {
    switch effect {
    case .type(let text):
        emitTriggerMetadataIfSlot(key, fallbackKind: .type(""))
        beginMacroExecution()
        defer { endMacroExecution() }
        log("\(key): typing \(text.count) characters")
        typeText(text)
    case .run(let argv):
        if let reason = validateRunArgv(argv) {
            log("\(key): refusing invalid run argv: \(reason)")
            return
        }
        guard let program = argv.first,
              let resolved = resolveRunProgram(program, isExecutable: isExecutableRegularFile) else {
            log("\(key): refusing unresolved or non-executable run program")
            return
        }
        emitTriggerMetadataIfSlot(key, fallbackKind: .run([]))
        beginMacroExecution()
        defer { endMacroExecution() }
        log("\(key): running configured argv")
        launch(resolved, Array(argv.dropFirst()))
    case .script(let runner, let path):
        emitTriggerMetadataIfSlot(key, fallbackKind: .script(""))
        beginMacroExecution()
        defer { endMacroExecution() }
        log("\(key): running \(path)" + (runner.map { " with \($0)" } ?? ""))
        if let runner { launch(runner, [path]) } else { launch(path, []) }
    case .owoMuxNextAttention:
        log("\(key): focusing next-attention session in OwO Mux")
        dispatchOwoMuxNextAttention(fallbackToCycle: key == .cycle, timeoutMs: timeoutMs)
    case .owoMuxCycleNext:
        log("\(key): cycling to next session in OwO Mux")
        dispatchOwoMuxCycleNext(timeoutMs: timeoutMs)
    case .focus(let app, let session):
        log("\(key): focusing Session \(session) in \(app)")
        if let spec = scripts[app] {
            applescript(spec.focus(session))
        }
    case .activate(let app):
        log("\(key): activating \(app)")
        applescript("tell application id \(quoted(app)) to activate")
    case .nothing(let why):
        log("\(key): nothing, \(why)")
    }
}

@discardableResult
func applescript(_ source: String, timeout: Int = 2) -> String? {
    var error: NSDictionary?
    guard let script = NSAppleScript(source: "with timeout of \(timeout) seconds\n\(source)\nend timeout") else { return nil }
    let result = script.executeAndReturnError(&error)
    if let error {
        log("AppleScript failed: \(error[NSAppleScript.errorMessage] ?? error)")
        return nil
    }
    return result.stringValue
}

func quoted(_ text: String) -> String {
    "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
}

func typeText(_ text: String) {
    guard AXIsProcessTrusted() else {
        return log("can't type without Accessibility; enable OwO Macros in System Settings")
    }
    let source = CGEventSource(stateID: .privateState)
    for character in text {
        let units = Array(String(character).utf16)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
            event?.flags = []
            event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            event?.post(tap: .cgSessionEventTap)
        }
    }
}

func launch(_ program: String, _ arguments: [String]) {
    do { _ = try Process.run(URL(fileURLWithPath: program), arguments: arguments) }
    catch { log("couldn't run \(program): \(error)") }
}

/// Event-driven kqueue (`EVFILT_VNODE`) watcher on `~/.config/owo` and `macros.toml` for 0% idle CPU hot-reload.
final class ConfigWatcher {
    private let directoryPath: String
    private let filePath: String
    private let queue = DispatchQueue(label: "dev.constdecimalserrno.owo-macros.config-watcher", qos: .utility)
    private let onChange: () -> Void
    private var dirSource: DispatchSourceFileSystemObject?
    private var fileSource: DispatchSourceFileSystemObject?
    private var pendingReload: DispatchWorkItem?
    private var stopped = false

    init(directoryPath: String, filePath: String, onChange: @escaping () -> Void) {
        self.directoryPath = directoryPath
        self.filePath = filePath
        self.onChange = onChange
    }

    /// Starts watching the config directory (atomic rewrites) and file (in-place edits).
    func start() {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.attachDirectoryWatcher()
            self.attachFileWatcher()
        }
    }

    /// Cancels all kqueue sources and closes watched file descriptors cleanly.
    func stop() {
        queue.sync {
            stopped = true
            pendingReload?.cancel()
            pendingReload = nil
            fileSource?.cancel()
            fileSource = nil
            dirSource?.cancel()
            dirSource = nil
        }
    }

    private func attachDirectoryWatcher() {
        dirSource?.cancel()
        dirSource = nil
        let fd = Darwin.open(directoryPath, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            log("kqueue watcher couldn't open \(directoryPath) (errno \(errno)); falling back to SIGHUP/lazy reload")
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .attrib, .revoke],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            guard let self, !self.stopped, let flags = self.dirSource?.data else { return }
            if flags.contains(.delete) || flags.contains(.rename) || flags.contains(.revoke) {
                log("kqueue watched directory \(self.directoryPath) was removed or replaced; stopping config watcher")
                self.fileSource?.cancel()
                self.fileSource = nil
                self.dirSource?.cancel()
                self.dirSource = nil
                self.scheduleReload()
                return
            }
            self.attachFileWatcher()
            self.scheduleReload()
        }
        source.setCancelHandler {
            _ = Darwin.close(fd)
        }
        dirSource = source
        source.resume()
    }

    private func attachFileWatcher() {
        fileSource?.cancel()
        fileSource = nil
        let fd = Darwin.open(filePath, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .delete, .attrib, .revoke],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            guard let self, !self.stopped, let flags = self.fileSource?.data else { return }
            if flags.contains(.delete) || flags.contains(.rename) || flags.contains(.revoke) {
                self.attachFileWatcher()
            }
            self.scheduleReload()
        }
        source.setCancelHandler {
            _ = Darwin.close(fd)
        }
        fileSource = source
        source.resume()
    }

    private func scheduleReload() {
        pendingReload?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            DispatchQueue.main.async { [weak self] in
                self?.onChange()
            }
        }
        pendingReload = work
        queue.asyncAfter(deadline: .now() + .milliseconds(20), execute: work)
    }
}

/// Returns true when macOS launched this process as an `SMAppService` login item (`keyAELaunchedAsLogInItem`).
func isLaunchedAsLoginItem() -> Bool {
    guard let event = NSAppleEventManager.shared().currentAppleEvent,
          event.eventID == AEEventID(kAEOpenApplication),
          let prop = event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData)) else {
        return false
    }
    return prop.enumCodeValue == DescType(keyAELaunchedAsLogInItem)
}

/// Strictly headless application delegate: zero windows, zero status items; first interactive run opens
/// `owo ui macros/setup --detach`, login-item autostart stays silent, and relaunch opens `owo ui macros --detach`.
final class HeadlessAppDelegate: NSObject, NSApplicationDelegate {
    private let isFirstRun: Bool

    init(isFirstRun: Bool) {
        self.isFirstRun = isFirstRun
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let surface = decideLaunchSurface(
            isFirstRun: isFirstRun,
            isLoginItemLaunch: isLaunchedAsLoginItem(),
            isRelaunch: false
        )
        openMacrosConfigUI(surface: surface)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openMacrosConfigUI(surface: decideLaunchSurface(isFirstRun: false, isLoginItemLaunch: false, isRelaunch: true))
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopAllDaemonSubsystems()
    }
}

private var controlSocketServer: ControlSocketServer?
private var configWatcher: ConfigWatcher?
var owoCtlClient: OwoCtlClient?

private func stopAllDaemonSubsystems() {
    owoCtlClient?.stop()
    owoCtlClient = nil
    configWatcher?.stop()
    configWatcher = nil
    controlSocketServer?.stop()
    controlSocketServer = nil
}

// Register Carbon global hotkeys (zero Accessibility required for detection).
var pressedSpec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
let handlerStatus = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
    var id = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &id
    )
    let index = Int(id.id)
    guard status == noErr, id.signature == owoHotKeySignature, registeredKeys.indices.contains(index) else { return noErr }
    pressed(registeredKeys[index].key)
    return noErr
}, 1, &pressedSpec, nil, nil)
if handlerStatus != noErr {
    log("couldn't install Carbon hotkey handler (error \(handlerStatus))")
}

// Reload hotkeys on SIGHUP so `owo ui macros` or MCP can trigger immediate config reload.
_ = signal(SIGHUP, SIG_IGN)
let sighupSource = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .main)
sighupSource.setEventHandler {
    reloadConfigIfChanged()
}
sighupSource.resume()

let initialConfig = loadConfigFromDisk()
lastConfigFileState = initialConfig.fileState
if let warning = initialConfig.warning {
    log("ignoring \(macrosDisplayPath): \(warning); using defaults (\(MacrosConfig.default.hopHotkey) / \(MacrosConfig.default.keypadProfile.rawValue))")
}
registerHotkeys(using: initialConfig.config)

// Clean up config watcher, control.sock, and owod.sock client on SIGINT / SIGTERM before exiting.
_ = signal(SIGINT, SIG_IGN)
let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigintSource.setEventHandler {
    stopAllDaemonSubsystems()
    exit(0)
}
sigintSource.resume()

_ = signal(SIGTERM, SIG_IGN)
let sigtermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
sigtermSource.setEventHandler {
    stopAllDaemonSubsystems()
    exit(0)
}
sigtermSource.resume()

let watcher = ConfigWatcher(directoryPath: owoFolder, filePath: macrosFile) {
    reloadConfigIfChanged()
}
watcher.start()
configWatcher = watcher

pruneExpiredLegacyApprovalCards(nowEpochSecs: UInt64(max(0, Date().timeIntervalSince1970)))

let appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.2.0"
let rpcServer = ControlSocketServer(version: appVersion)
if rpcServer.start() {
    controlSocketServer = rpcServer
} else {
    log("control.sock server failed to start; continuing hotkey daemon without RPC socket")
}

let ctlClient = OwoCtlClient(
    version: appVersion,
    captureSnapshot: { includeConfig, includeAutomation in
        rpcServer.captureSnapshot(includeConfig: includeConfig, includeAutomation: includeAutomation)
    },
    executeRpcSideEffect: { effect, nowEpochSecs in
        rpcServer.executeSideEffect(effect, nowEpochSecs: nowEpochSecs, sourceLabel: "owod.sock")
    },
    isMacroExecuting: isAnyMacroExecuting,
    onConfigChanged: {
        reloadConfigIfChanged()
    },
    onBrokeredConfig: { brokered in
        applyBrokeredConfig(brokered)
    },
    onDrainAndExit: { deadlineMs in
        log("owod.sock update.drain received (deadline_ms=\(deadlineMs)); stopping cleanly")
        stopAllDaemonSubsystems()
        exit(0)
    },
    nextApprovalId: generateApprovalCardId,
    logMessage: log
)
ctlClient.start()
owoCtlClient = ctlClient

if !AXIsProcessTrusted() {
    log("no Accessibility permission yet; enable OwO Macros in System Settings so Macro keys can type")
}
log("up and listening (headless)")
let delegate = HeadlessAppDelegate(isFirstRun: didSeedDefaultConfig)
NSApplication.shared.delegate = delegate
NSApplication.shared.run()
