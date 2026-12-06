import AppKit
import IOKit

/// What the main thread knows about a connected monitor.
struct MonitorInfo: Equatable {
    let key: String
    let name: String
    let edid: EDID?

    /// White at 100 % assumed before the monitor is calibrated: the EDID's full-frame figure if it has one.
    var uncalibratedMaxNits: Double { edid?.estimatedFullWhiteNits ?? Calibration.defaultMaxNits }
}

/// Serialises DDC traffic: one write at a time, at most one every 60 ms (DDC/CI asks for 50),
/// and only the newest
/// requested value per monitor is sent when requests pile up.
final class DDCWriter {
    private let queue = DispatchQueue(label: "nitsync.ddc")
    private var monitors: [DDC.Monitor] = []
    /// Newest requested value (0–100 %) per monitor key.
    private var pending: [String: Double] = [:]
    private var busy = false
    private var lastWrite = DispatchTime(uptimeNanoseconds: 0)
    var onFailure: (() -> Void)?

    func rediscover(_ done: @escaping ([MonitorInfo]) -> Void) {
        queue.async {
            self.monitors = DDC.discover()
            let infos = self.monitors.map { MonitorInfo(key: $0.key, name: $0.name, edid: $0.edid) }
            DispatchQueue.main.async { done(infos) }
        }
    }

    func set(_ percents: [String: Double]) {
        queue.async {
            self.pending.merge(percents) { $1 }
            self.drain()
        }
    }

    private func drain() {
        guard !busy, !pending.isEmpty else { return }
        busy = true
        queue.asyncAfter(deadline: max(.now(), lastWrite + .milliseconds(60))) {
            defer {
                self.lastWrite = .now()
                self.busy = false
                self.drain()
            }
            let batch = self.pending
            self.pending = [:]
            var ok = !self.monitors.isEmpty
            for m in self.monitors {
                guard let percent = batch[m.key] else { continue }
                let value = Int((percent / 100 * Double(m.maxValue)).rounded())
                self.pace()
                if !DDC.write(m.service, vcp: DDC.brightnessVCP, value: value) { ok = false }
            }
            if !ok, let onFailure = self.onFailure { DispatchQueue.main.async(execute: onFailure) }
        }
    }

    /// Waits out the 60 ms since the last command; input reads and writes run on the same
    /// queue between brightness writes.
    private func pace() {
        let ready = lastWrite.uptimeNanoseconds + 60_000_000
        let now = DispatchTime.now().uptimeNanoseconds
        if ready > now { usleep(UInt32((ready - now) / 1000)) }
        lastWrite = .now()
    }

    /// Input values each monitor's capabilities string lists, for the given keys (a few
    /// seconds per monitor). A monitor whose string can't be read is left out, to try again
    /// on the next discovery; one that lists no inputs comes back empty.
    func readInputLists(for keys: Set<String>, _ done: @escaping ([String: [Int]]) -> Void) {
        queue.async {
            var lists: [String: [Int]] = [:]
            for m in self.monitors where keys.contains(m.key) {
                self.pace()
                if let caps = DDC.capabilities(m.service) { lists[m.key] = DDC.inputs(inCapabilities: caps) }
                self.lastWrite = .now()
            }
            DispatchQueue.main.async { done(lists) }
        }
    }

    /// Current input per monitor key, for the given keys; a monitor that doesn't answer is left out.
    func readInputs(for keys: Set<String>, _ done: @escaping ([String: (shown: Int, link: Int?)]) -> Void) {
        queue.async {
            var found: [String: (shown: Int, link: Int?)] = [:]
            for m in self.monitors where keys.contains(m.key) {
                self.pace()
                found[m.key] = DDC.readInput(m.service)
                self.lastWrite = .now()
            }
            DispatchQueue.main.async { done(found) }
        }
    }

    func setInput(_ value: Int, for key: String, _ done: @escaping (Bool) -> Void) {
        queue.async {
            var ok = false
            if let m = self.monitors.first(where: { $0.key == key }) {
                self.pace()
                ok = DDC.write(m.service, vcp: DDC.inputVCP, value: value)
                self.lastWrite = .now()
            }
            DispatchQueue.main.async { done(ok) }
        }
    }
}

/// A monitor's input select: what it offers, what it shows, and which input is this Mac.
struct InputState: Equatable {
    /// From the capabilities string; empty when it lists none.
    var available: [Int]
    /// Input on screen, from the last read (or the last switch, until the next read).
    var shown: Int?
    /// Input this Mac is plugged into: the high byte of the input reply (`DDC.readInput`),
    /// once the monitor has been seen showing that input. Nil for monitors that don't report it.
    var link: Int?
}

/// How a monitor's brightness is driven, decided from what macOS is sending it.
enum DriveMode: Equatable {
    /// SDR: the signal is relative, so the monitor's backlight sets the brightness (DDC).
    case sdr
    /// HDR: the signal is absolute (PQ) and the monitor ignores DDC; macOS places SDR white.
    case hdr(CGDirectDisplayID)
}

/// Follows the built-in panel's luminance and drives each external monitor to match:
/// its backlight over DDC in SDR, or the SDR white level macOS renders in HDR.
/// Runs on the main thread. It never touches brightness keys, event taps or on-screen HUDs.
final class SyncEngine {
    /// Sampling while anything moves: fast enough to trace the system's ~250 ms brightness
    /// fade frame by frame, so external monitors follow the same curve.
    /// 120 Hz: measured against 60 and 240 Hz, it gives the external ~40 % more steps per fade
    /// than 60 Hz, and 240 Hz adds nothing (the external takes ~21 updates per fade either way).
    /// Hidden setting `activeRate` (Hz) overrides it, for measuring other rates.
    private let activeInterval = 1.0 / max(10, min(480, UserDefaults.standard.object(forKey: "activeRate") as? Double ?? 120))
    /// Sampling when nothing moves. With DisplayServices' change notification waking the loop
    /// before a fade starts, this is only a fallback for changes that don't announce
    /// themselves, so it can be slow; without the notification it also sets how late a
    /// change is noticed (a late start shows as a catch-up jump on the external).
    private var idleInterval = 0.05
    /// Set by a brightness change notification: stay quick until then.
    private var wakeUntil = Date.distantPast
    /// Each wake starts a new sampling chain; older chains stop at their next step.
    private var tickGeneration = 0
    /// Time constant of the easing toward the built-in level. The system's fade already arrives
    /// as a smooth curve, so this only rounds off the end and adds ~20 ms of lag.
    private static let followTime = 0.02
    /// Fastest change allowed, in log luminance per second. A key-press fade (peaking near 15)
    /// passes untouched; a change that arrives as one jump becomes a ~0.2 s fade.
    private static let maxRate = 20.0

    private let writer = DDCWriter()
    private let defaults = UserDefaults.standard
    private var framebuffer: io_service_t = 0

    /// Connected monitors that answer DDC, one entry per calibration key.
    private(set) var monitors: [MonitorInfo] = []
    var monitorCount: Int { monitors.count }
    private(set) var searching = true
    /// Last luminance read from the built-in panel; kept while it is off or asleep.
    private(set) var nits: Double?
    private(set) var builtinAvailable = false
    /// Last DDC value (0–100 %) sent to each SDR monitor, by key.
    private(set) var sentPercent: [String: Double] = [:]
    /// Current mode per monitor key, refreshed every tick.
    private(set) var modes: [String: DriveMode] = [:]
    /// SDR white each HDR monitor is showing (nits), read back from its framebuffer.
    private(set) var hdrNits: [String: Double] = [:]
    private var hdrFramebuffers: [CGDirectDisplayID: io_service_t] = [:]
    private var lastHDRWrite = Date.distantPast

    /// Luminance each monitor is being driven to (nits), easing toward the built-in panel's.
    private var shownNits: [String: Double] = [:]
    /// Per HDR monitor, how far its level sits from the table's estimate, learned from its
    /// framebuffer once it has settled. Lets each frame be set open-loop during a fade.
    private var hdrOffset: [String: Double] = [:]
    /// Last level written per HDR monitor, to skip identical writes.
    private var hdrLevel: [String: Double] = [:]

    func isHDR(_ key: String) -> Bool {
        if case .hdr = modes[key] { return true }
        return false
    }

    private var lastNitsChange = Date.distantPast
    private var lastTick = SyncEngine.clock()
    private var lastModeCheck = Date.distantPast
    private var lastUpdate = Date.distantPast
    private var wasActive = false
    private var lastDiscovery = Date.distantPast
    private var forceNextWrite = true
    private var rediscoverScheduled = false

    /// While true (calibration slider in use) the engine reads but does not write.
    var manualOverride = false

    var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: "enabled")
            if enabled { forceNextWrite = true }
        }
    }

    /// Calibration per monitor key. A monitor without an entry uses its EDID-based estimate.
    private var calibrations: [String: Calibration] {
        didSet {
            if let data = try? JSONEncoder().encode(calibrations) { defaults.set(data, forKey: "calibrations") }
            forceNextWrite = true
        }
    }

    func calibration(for key: String) -> Calibration { calibrations[key] ?? Calibration() }

    func setCalibration(_ calibration: Calibration, for key: String) { calibrations[key] = calibration }

    // MARK: - Colour

    private let colors = ColorCorrector()
    /// Monitors whose NitSync profile is the one in use (checked with the modes, every 0.5 s).
    private var profileActive: Set<String> = []
    private var lastBlackReload = Date.distantPast
    private var lastProfileCheck = Date.distantPast
    private var lastBlackCheck = Date.distantPast
    private var blackSeen = Set<CGDirectDisplayID>()
    private var observingBrightness = false

    /// The loop's clock: monotonic (uptime), so a wall-clock change can't produce a negative or
    /// huge time step, or freeze the throttles.
    private static func clock() -> Date { Date(timeIntervalSinceReferenceDate: ProcessInfo.processInfo.systemUptime) }

    /// Colour correction per monitor key, matched by eye against the built-in panel.
    /// Saved corrections live in each display's ICC profile (`DisplayProfiles`).
    private var colorCalibrations: [String: ColorCalibration] {
        didSet {
            if let data = try? JSONEncoder().encode(colorCalibrations) { defaults.set(data, forKey: "colorCalibrations") }
            applyColor()
        }
    }

    func colorCalibration(for key: String) -> ColorCalibration { colorCalibrations[key] ?? ColorCalibration() }

    func setColorCalibration(_ calibration: ColorCalibration, for key: String) {
        colorCalibrations[key] = calibration
        installProfile(for: key)
    }

    /// Writes the monitor's correction into its profile, or puts its original profile back
    /// when there is nothing left to correct.
    private func installProfile(for key: String) {
        guard let (id, _) = Screens.monitorKeys(monitors).first(where: { $0.value == key }),
              let monitor = monitors.first(where: { $0.key == key }) else { return }
        let calibration = colorCalibration(for: key)
        let table = colors.table(calibration.points, on: id).map { ($0.r, $0.g, $0.b) }
        let colourants = calibration.primaries.flatMap { shifts in
            DisplayProfiles.factoryProfileData(id).flatMap(PrimaryMath.colourants(ofICC:)).map { PrimaryMath.colourants($0, shifts: shifts) }
        }
        guard table != nil || colourants != nil else {
            DisplayProfiles.remove(key: key, on: id)
            refreshProfileActive()
            return
        }
        // Building can fail when the display's device info isn't ready yet; then keep whatever
        // is installed (the next reconnect or save tries again) rather than remove it.
        if let profile = DisplayProfiles.makeProfile(for: id, name: "\(monitor.name) (NitSync)", table: table, colourants: colourants),
           !DisplayProfiles.install(profile, key: key, on: id) {
            NSLog("NitSync: could not install the color profile for %@", key)
        }
        refreshProfileActive()
    }

    /// Removes every colour calibration and puts the displays' original profiles back
    /// (`--reset-color`, e.g. before deleting NitSync).
    /// Returns the keys left alone because their display isn't connected (their profile entry
    /// can only be put back while it is).
    func resetAllColor() -> [String] {
        let keys = Screens.monitorKeys(monitors)
        let installed = Set((defaults.dictionary(forKey: "originalDisplayProfiles") ?? [:]).keys)
        var skipped: [String] = []
        for key in Set(colorCalibrations.keys).union(installed).sorted() {
            if DisplayProfiles.remove(key: key, on: keys.first { $0.value == key }?.key) || !installed.contains(key) {
                colorCalibrations[key] = nil
            } else {
                skipped.append(key)
            }
        }
        return skipped
    }

    /// At launch and after reconnecting: install profiles for corrections saved before they
    /// were kept in profiles. A monitor whose NitSync profile was installed once and is no
    /// longer in use was switched in System Settings; that choice is left alone.
    private func installMissingProfiles() {
        let installedBefore = defaults.dictionary(forKey: "originalDisplayProfiles") ?? [:]
        for (id, key) in Screens.monitorKeys(monitors)
        where !colorCalibration(for: key).isEmpty && installedBefore[key] == nil && !DisplayProfiles.isInstalled(id) {
            installProfile(for: key)
        }
    }

    /// While colour calibration runs: the shift to show at one grey level of one monitor,
    /// in place of its saved one.
    var colorPreview: (key: String, level: Double, shift: WhiteShift)? {
        didSet { applyColor() }
    }

    /// Updates the HDR compensation and, while calibration previews a change, shows it.
    private func applyColor() {
        let keys = Screens.monitorKeys(monitors)
        var curves = colorCalibrations.mapValues(\.points)
        if let p = colorPreview {
            var points = curves[p.key] ?? []
            points.removeAll { $0.level == p.level }
            points.append(ColorPoint(level: p.level, shift: p.shift))
            curves[p.key] = points
            if let id = keys.first(where: { $0.value == p.key })?.key { colors.preview(points, on: id) }
        } else {
            colors.endPreview()
        }
        colors.update(curves, keys: keys)
    }

    /// How much brighter the HDR level must be to make up for the colour correction: only
    /// while that correction is on screen (its profile in use, or a calibration preview).
    private func colorCompensation(_ key: String) -> Double {
        guard profileActive.contains(key) || colorPreview?.key == key else { return 1 }
        return 1 / (colors.luminanceFactor[key] ?? 1)
    }

    /// True when an HDR monitor cannot get as bright as the built-in panel once its colour
    /// correction is applied (its level is at the top of the range).
    func colorCompensationFallsShort(_ key: String) -> Bool {
        guard isHDR(key), let target = nits, let shown = effectiveHDRNits(key) else { return false }
        return shown < target * 0.95
    }

    /// SDR white an HDR monitor shows, as seen through its colour correction.
    func effectiveHDRNits(_ key: String) -> Double? {
        hdrNits[key].map { $0 / colorCompensation(key) }
    }

    var onUpdate: (() -> Void)?

    init() {
        enabled = defaults.object(forKey: "enabled") as? Bool ?? true
        if let data = defaults.data(forKey: "calibrations"),
           let saved = try? JSONDecoder().decode([String: Calibration].self, from: data) {
            calibrations = saved
        } else {
            calibrations = [:]
        }
        if let data = defaults.data(forKey: "colorCalibrations"),
           let saved = try? JSONDecoder().decode([String: ColorCalibration].self, from: data) {
            colorCalibrations = saved
        } else {
            colorCalibrations = [:]
        }
        inputLists = defaults.dictionary(forKey: "inputSources") as? [String: [Int]] ?? [:]
        writer.onFailure = { [weak self] in self?.scheduleRediscover(after: 3) }
    }

    func start() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.scheduleRediscover(after: 2)
            }
        }
        CGDisplayRegisterReconfigurationCallback({ _, flags, context in
            guard !flags.contains(.beginConfigurationFlag), let context else { return }
            let engine = Unmanaged<SyncEngine>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async { engine.scheduleRediscover(after: 2) }
        }, Unmanaged.passUnretained(self).toOpaque())

        // Keys, Control Center and auto-brightness all announce changes (measured), so the idle
        // loop only has the slow checks left: HDR on/off, profile switches, black tables.
        observeBrightnessChanges()
        refreshHardware()
        tick()
    }

    /// Registers for the built-in's brightness announcements; needs the built-in online, so
    /// after launching in clamshell mode it's retried on every rediscovery.
    private func observeBrightnessChanges() {
        guard !observingBrightness else { return }
        if BuiltinDisplay.observeBrightnessChanges({ [weak self] in self?.wake() }) {
            observingBrightness = true
            idleInterval = 1
        }
    }

    /// The built-in panel is about to change: sample fast from now on. Auto-brightness sends
    /// one of these about every 10 ms while it ramps, so only an idle loop is restarted (to
    /// start right away); a fast one just stays fast for longer.
    private func wake() {
        wakeUntil = Self.clock().addingTimeInterval(0.6)
        guard !wasActive else { return }
        tickGeneration += 1
        tick()
    }

    /// The DDC value the mapping currently asks for on this monitor.
    func predictedPercent(for monitor: MonitorInfo) -> Double? {
        nits.map { calibration(for: monitor.key).value(forNits: $0, uncalibratedMaxNits: monitor.uncalibratedMaxNits) }
    }

    func setManual(percent: Double, for key: String) {
        let v = percent.rounded()
        sentPercent[key] = v
        writer.set([key: v])
    }

    func resync() {
        manualOverride = false
        forceNextWrite = true
        tick(reschedule: false)
    }

    // MARK: - Input select

    /// Input select per monitor key, for monitors whose capabilities string lists inputs.
    private(set) var inputs: [String: InputState] = [:]
    /// Input lists from capabilities strings, by key; cached because reading one takes
    /// seconds. Only non-empty lists are kept, so a bad first read is retried next launch.
    private var inputLists: [String: [Int]] {
        didSet { defaults.set(inputLists, forKey: "inputSources") }
    }
    /// Keys whose capabilities string was tried this session: not retried until relaunch.
    private var inputListTried: Set<String> = []
    private var inputCheckRunning = false
    private var lastInputCheck = Date.distantPast

    /// The input this Mac is plugged into, when the monitor reports it (`InputState.link`).
    func ownInput(_ key: String) -> Int? { inputs[key]?.link }

    /// True when the monitor shows another input than this Mac's. macOS keeps the display
    /// connected meanwhile (measured), so this is the only way to tell. Monitors that don't
    /// report their link are never taken as away: their brightness keeps following.
    func showsOtherInput(_ key: String) -> Bool {
        guard let shown = inputs[key]?.shown, let own = ownInput(key) else { return false }
        return shown != own
    }

    func switchInput(_ key: String, to value: Int) {
        guard inputs[key] != nil else { return }
        writer.setInput(value, for: key) { [weak self] ok in
            guard let self else { return }
            if ok { self.updatingInputs { self.inputs[key]?.shown = value } }
            self.onUpdate?()
            // Read back what the monitor actually shows once it has switched.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.checkInputs() }
        }
    }

    /// Reads which input the monitors show: `keys`, or every monitor with input select (at
    /// launch, when the menu opens, after a switch). A monitor that doesn't answer keeps its
    /// last state; one that is away keeps being polled, so a switch back is still noticed.
    func checkInputs(_ keys: Set<String>? = nil) {
        let targets = keys ?? Set(inputs.keys)
        guard !targets.isEmpty, !inputCheckRunning else { return }
        inputCheckRunning = true
        lastInputCheck = Self.clock()
        writer.readInputs(for: targets) { [weak self] found in
            guard let self else { return }
            self.inputCheckRunning = false
            self.updatingInputs {
                for (key, reply) in found where self.inputs[key] != nil {
                    self.inputs[key]!.shown = reply.shown
                    // The high byte is taken as this Mac's input only once the monitor has
                    // been seen showing it, so a monitor that puts something else there
                    // (a constant, a default input) isn't taken as away for good.
                    guard let link = reply.link, self.inputs[key]!.available.contains(link) else { continue }
                    if reply.shown == link || self.inputs[key]!.link == link { self.inputs[key]!.link = link }
                }
            }
            self.onUpdate?()
        }
    }

    /// Applies a change to `inputs`; a monitor coming back to this Mac's input gets its
    /// brightness sent again.
    private func updatingInputs(_ change: () -> Void) {
        let before = Set(monitors.map(\.key).filter(showsOtherInput))
        change()
        let after = Set(monitors.map(\.key).filter(showsOtherInput))
        if !before.isSubset(of: after) { forceNextWrite = true }
    }

    /// After discovery: input select for the monitors found, reading capabilities strings
    /// not cached yet (once per session per monitor), then what they show.
    private func refreshInputs() {
        var next: [String: InputState] = [:]
        for m in monitors {
            guard let list = inputLists[m.key], !list.isEmpty else { continue }
            next[m.key] = inputs[m.key] ?? InputState(available: list)
            next[m.key]!.available = list
        }
        inputs = next
        let missing = Set(monitors.map(\.key).filter { inputLists[$0]?.isEmpty ?? true }).subtracting(inputListTried)
        guard !missing.isEmpty else { return checkInputs() }
        inputListTried.formUnion(missing)
        writer.readInputLists(for: missing) { [weak self] lists in
            guard let self else { return }
            let lists = lists.filter { !$0.value.isEmpty }
            self.inputLists.merge(lists) { $1 }
            for (key, list) in lists where self.monitors.contains(where: { $0.key == key }) {
                self.inputs[key] = InputState(available: list)
            }
            self.checkInputs()
        }
    }

    // MARK: - Hardware discovery

    private func refreshHardware() {
        observeBrightnessChanges()
        if framebuffer != 0 { IOObjectRelease(framebuffer) }
        framebuffer = BuiltinDisplay.framebuffer() ?? 0
        hdrFramebuffers.values.forEach { IOObjectRelease($0) }
        hdrFramebuffers = [:]
        lastDiscovery = Self.clock()
        searching = true
        writer.rediscover { [weak self] found in
            guard let self else { return }
            var seen = Set<String>()
            self.monitors = found.filter { seen.insert($0.key).inserted }
            self.noteDiscovery(found: self.monitors.count)
            self.migrateLegacyCalibration()
            self.searching = false
            self.forceNextWrite = true
            self.colors.reset()
            self.applyColor()
            self.installMissingProfiles()
            self.refreshInputs()
            self.onUpdate?()
        }
    }

    /// Versions before per-monitor calibration kept one shared calibration; it goes to the
    /// first monitor seen, since that is the one it was made with.
    private func migrateLegacyCalibration() {
        guard let first = monitors.first, let data = defaults.data(forKey: "calibration") else { return }
        if calibrations[first.key] == nil, let legacy = try? JSONDecoder().decode(Calibration.self, from: data), !legacy.points.isEmpty {
            calibrations[first.key] = legacy
        }
        defaults.removeObject(forKey: "calibration")
    }

    /// Waits between discoveries that found nothing while macOS shows an external display.
    /// A monitor waking from standby with the Mac takes a few seconds to answer DDC: the
    /// discovery 2 s after a wake missed the AW2725Q, and the old flat 60 s retry left it
    /// "not found" for a minute or two.
    private static let missRetryDelays: [Double] = [2, 5, 10, 30, 60]
    /// Discoveries in a row that found nothing although an external display was online.
    private var discoveryMisses = 0
    /// Seconds after the last discovery before the loop tries again while nothing is found.
    private var discoveryRetryDelay = 60.0

    private func noteDiscovery(found count: Int) {
        guard count == 0 else {
            if discoveryMisses > 0 { NSLog("NitSync: found %ld DDC monitor(s) after %ld empty discoveries", count, discoveryMisses) }
            discoveryMisses = 0
            discoveryRetryDelay = 60
            return
        }
        // No external display at all (lid open, nothing plugged in): the slow fallback is enough.
        guard Self.externalDisplayOnline() else {
            discoveryRetryDelay = 60
            return
        }
        discoveryRetryDelay = Self.missRetryDelays[min(discoveryMisses, Self.missRetryDelays.count - 1)]
        discoveryMisses += 1
        NSLog("NitSync: an external display is online but no DDC monitor answered (try %ld); retrying in %.0f s", discoveryMisses, discoveryRetryDelay)
    }

    private static func externalDisplayOnline() -> Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return false }
        return ids.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) == 0 }
    }

    /// Opening the menu with no monitor found looks again right away.
    func rediscoverIfMissing() {
        guard monitorCount == 0, !searching else { return }
        refreshHardware()
    }

    private func scheduleRediscover(after seconds: Double) {
        // A wake, reconfiguration or DDC failure is a fresh start for the quick retries.
        discoveryMisses = 0
        guard !rediscoverScheduled else { return }
        rediscoverScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self else { return }
            self.rediscoverScheduled = false
            self.refreshHardware()
        }
    }

    // MARK: - Sync loop

    private func readNits() -> Double? {
        guard framebuffer != 0, let id = BuiltinDisplay.displayID(), CGDisplayIsAsleep(id) == 0 else { return nil }
        return BuiltinDisplay.sdrNits(framebuffer, display: id)
    }

    /// Works out which monitors macOS is driving in HDR and reads back their SDR white.
    private func updateModes() {
        var next: [String: DriveMode] = [:]
        for m in monitors { next[m.key] = .sdr }
        if HDRBrightness.isAvailable {
            let keys = Screens.monitorKeys(monitors)
            for screen in NSScreen.screens {
                guard let id = screen.displayID, let key = keys[id],
                      screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.01 else { continue }
                next[key] = .hdr(id)
            }
        }
        if next != modes {
            // A monitor coming back to SDR needs its DDC value sent again, one entering HDR its level.
            forceNextWrite = true
            hdrLevel = [:]
            modes = next
        }

        var nits: [String: Double] = [:]
        var live = Set<CGDirectDisplayID>()
        for (key, mode) in next {
            guard case let .hdr(id) = mode else { continue }
            live.insert(id)
            if hdrFramebuffers[id] == nil, let fb = HDRBrightness.framebuffer(for: id) { hdrFramebuffers[id] = fb }
            if let fb = hdrFramebuffers[id], let n = HDRBrightness.nits(fb) { nits[key] = n }
        }
        for (id, fb) in hdrFramebuffers where !live.contains(id) {
            IOObjectRelease(fb)
            hdrFramebuffers[id] = nil
        }
        hdrNits = nits
        // Both checks ask other processes (ColorSync) or read whole tables, so they run less
        // often than the mode check: profiles change rarely (and NitSync's own installs
        // refresh this at once), and a black table is caught within a second.
        let now = Self.clock()
        if now.timeIntervalSince(lastProfileCheck) >= 5 { refreshProfileActive() }
        if now.timeIntervalSince(lastBlackCheck) >= 1 {
            lastBlackCheck = now
            rescueBlackTables()
        }
    }

    private func refreshProfileActive() {
        lastProfileCheck = Self.clock()
        profileActive = Set(Screens.monitorKeys(monitors).filter { DisplayProfiles.isInstalled($0.key) }.map(\.value))
    }

    /// Safety net: a gamma table that has collapsed to (nearly) all zeros shows a black screen.
    /// It happened once after a test tool changed the HDR level and the table together and
    /// quit; reloading the display's profile fixed it. Never acts during a preview, and at
    /// most once every 10 s.
    /// A table black for two checks in a row (1 s apart) counts, so a system fade (sleep,
    /// lock, reconfiguration) passing through isn't mistaken for it; asleep displays are skipped.
    private func rescueBlackTables() {
        guard colorPreview == nil, Self.clock().timeIntervalSince(lastBlackReload) > 10 else { blackSeen = []; return }
        var black = Set<CGDirectDisplayID>()
        defer { blackSeen = black }
        for id in Screens.monitorKeys(monitors).keys where CGDisplayIsAsleep(id) == 0 {
            let capacity = CGDisplayGammaTableCapacity(id)
            var r = [CGGammaValue](repeating: 1, count: Int(capacity)), g = r, b = r
            var count: UInt32 = 0
            guard CGGetDisplayTransferByTable(id, capacity, &r, &g, &b, &count) == .success, count > 1 else { continue }
            let top = Int(count) - 1
            guard max(r[top], g[top], b[top]) < 0.05 else { continue }
            black.insert(id)
            if blackSeen.contains(id) {
                lastBlackReload = Self.clock()
                DisplayProfiles.reload(id)
            }
        }
    }

    private func tick(reschedule: Bool = true) {
        let now = Self.clock()
        // Capped so the first frame after an idle wait doesn't count as a long step.
        let dt = max(0, min(1.0 / 30, now.timeIntervalSince(lastTick)))
        lastTick = now
        // Modes and HDR read-back change slowly; no need to check them every frame.
        if now.timeIntervalSince(lastModeCheck) >= 0.5 {
            lastModeCheck = now
            updateModes()
            // Only while there is a reading to follow: with the built-in off or the lid closed
            // the external keeps its brightness, and changes made in System Settings stay.
            if enabled, !manualOverride, builtinAvailable { correctHDR(now: now) }
            // SDR monitors share one backlight between inputs: while one shows another input,
            // its following pauses and its input is polled, to resume once it's back.
            let away = Set(monitors.map(\.key).filter { !isHDR($0) && showsOtherInput($0) })
            if !wasActive, !away.isEmpty, now.timeIntervalSince(lastInputCheck) >= 2 { checkInputs(away) }
        }

        var easing = false
        let reading = readNits()
        builtinAvailable = reading != nil
        if let reading {
            if let old = nits {
                if abs(reading - old) > max(0.05, old * 0.005) { lastNitsChange = now }
            } else {
                lastNitsChange = now
            }
            nits = reading
            if enabled, !manualOverride, !monitors.isEmpty {
                easing = drive(toward: reading, dt: dt, now: now)
            }
        }
        // With no reading (lid closed, panel asleep) the monitor keeps its last value.

        // Wake and reconfiguration already trigger discovery; this is only a slow fallback.
        if monitorCount == 0, !searching, now.timeIntervalSince(lastDiscovery) > discoveryRetryDelay {
            refreshHardware()
        }

        let active = easing || now.timeIntervalSince(lastNitsChange) < 0.5 || now < wakeUntil
        // The menu and calibration screen don't need every frame.
        if now.timeIntervalSince(lastUpdate) >= (active ? 0.1 : 1) || active != wasActive || !reschedule {
            lastUpdate = now
            onUpdate?()
        }
        // Only the rescheduling chain's own state: a one-off tick (`resync`) must not make
        // `wake()` think a fast chain is running.
        if reschedule { wasActive = active }

        guard reschedule else { return }
        let generation = tickGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + (active ? activeInterval : idleInterval)) { [weak self] in
            guard let self, self.tickGeneration == generation else { return }
            self.tick()
        }
    }

    /// Eases every monitor toward `target` (in log luminance) and sends the result.
    /// Returns whether any monitor is still on its way.
    private func drive(toward target: Double, dt: Double, now: Date) -> Bool {
        let fraction = 1 - exp(-dt / Self.followTime)
        let limit = Self.maxRate * dt
        var easing = false
        var ddc: [String: Double] = [:]
        for m in monitors {
            var shown = shownNits[m.key] ?? target
            let gap = log(target / shown)
            // Arriving counts as a change, so the final DDC value is not held back by hysteresis.
            var arrived = false
            if abs(gap) < 0.003 {
                arrived = shown != target
                shown = target
            } else {
                shown *= exp(max(-limit, min(limit, gap * fraction)))
                easing = true
            }
            shownNits[m.key] = shown

            if case let .hdr(id) = modes[m.key] {
                setHDR(nits: shown * colorCompensation(m.key), key: m.key, display: id, now: now)
                continue
            }
            // The backlight would change another computer's picture too.
            if showsOtherInput(m.key) { continue }
            let value = calibration(for: m.key).value(forNits: shown, uncalibratedMaxNits: m.uncalibratedMaxNits)
            let v = value.rounded()
            let changed = sentPercent[m.key].map { v != $0 && (arrived || abs(value - $0) >= 0.75) } ?? true
            if forceNextWrite || changed {
                sentPercent[m.key] = v
                ddc[m.key] = v
            }
        }
        forceNextWrite = false
        if !ddc.isEmpty { writer.set(ddc) }
        return easing
    }

    /// HDR: put the monitor's SDR white at `nits`. PQ is absolute, so matching nits matches
    /// brightness without calibration. Writes are open-loop (table plus learned offset) so a
    /// fade can be sent frame by frame; `correctHDR` fixes the offset once things settle.
    private func setHDR(nits: Double, key: String, display id: CGDirectDisplayID, now: Date) {
        let level = min(1, max(0, HDRBrightness.estimatedLevel(forNits: nits) + (hdrOffset[key] ?? 0)))
        if let last = hdrLevel[key], abs(last - level) < 0.0005 { return }
        HDRBrightness.setLevel(level, for: id)
        hdrLevel[key] = level
        lastHDRWrite = now
    }

    /// Compares each settled HDR monitor's framebuffer reading with its target and, if they
    /// differ, relearns the offset from the level actually in effect (so a change made in
    /// System Settings is corrected too).
    private func correctHDR(now: Date) {
        guard now.timeIntervalSince(lastHDRWrite) > 0.3 else { return }
        for m in monitors {
            guard case let .hdr(id) = modes[m.key], let shown = shownNits[m.key], shown == nits,
                  let actual = hdrNits[m.key] else { continue }
            let target = shown * colorCompensation(m.key)
            guard abs(actual - target) > max(0.5, target * 0.015),
                  let level = HDRBrightness.level(id) else { continue }
            hdrOffset[m.key] = min(0.3, max(-0.3, level - HDRBrightness.estimatedLevel(forNits: actual)))
            let next = min(1, max(0, HDRBrightness.estimatedLevel(forNits: target) + hdrOffset[m.key]!))
            // At either end of the range the gap cannot be closed; don't keep rewriting.
            guard abs(next - level) > 0.0005 else { continue }
            HDRBrightness.setLevel(next, for: id)
            hdrLevel[m.key] = next
            lastHDRWrite = now
        }
    }
}
