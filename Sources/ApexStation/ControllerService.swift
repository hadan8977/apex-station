import ApexKit
import AppKit
import Foundation
import Observation

/// Everything the app knows about the connected Apex 5, and the actions it can take.
///
/// Games don't need this app: with "Full controller" on, SDL (Steam and most Mac games) drives
/// the Apex 5 itself. The app configures the controller and shows it live. While the live view is
/// open the app holds the controller and reads its own input stream (paddles, gyro); the
/// controller hands itself back ~15 s after we stop refreshing, so nothing stays stuck.
///
/// In PC Bluetooth mode the controller is a plain Xbox pad with no settings interface, so the
/// app can only show it live and rumble it; changing anything needs the cable.
@MainActor @Observable
final class ControllerService {
    private(set) var connected = false
    private(set) var info: DeviceInfo?
    /// The controller's "allow third-party apps" switch. Needed for SDL games and the live view.
    private(set) var fullControllerEnabled: Bool?
    private(set) var state = GamepadState()
    /// True while the live view holds the controller.
    /// The app has taken the controller over on the cable and gets its raw stream (paddles, gyro).
    private(set) var held = false
    /// The cable's standard Xbox interface is open (what games get, without a takeover).
    private(set) var xinputOpen = false
    /// Input is coming in: taken over, the cable's Xbox interface, or Bluetooth.
    var live: Bool { held || (connected ? xinputOpen : bluetooth) }
    /// Whether the report rate means something (the 2.4 GHz receiver has no Xbox interface here).
    var measuresRate: Bool { held || (connected ? xinputOpen : bluetooth) }
    /// Input reports per second while live.
    private(set) var reportRate = 0
    /// Buttons going down and up, newest first, for the input test.
    private(set) var inputLog = InputLog()

    func clearInputLog() { inputLog.clear() }

    /// How the input log shows a key: a button remapped to another shows as that button (what a
    /// game gets); a macro or keyboard key shows as the key with what it does.
    func logName(_ key: FlydigiKey) -> (name: String, actsAs: String?) {
        if keyboardMouseOn, let out = keyboardMouseMap[key] { return (key.shortName, out.label) }
        return switch editingProfile?.mapping(for: key) {
        case .button(let k)?: (k.shortName, nil)
        case .macro?: (key.shortName, "macro")
        case .keyboardOrMouse?: (key.shortName, "keyboard/mouse")
        default: (key.shortName, nil)
        }
    }

    /// Average and longest gap between reports over the last second, in ms.
    private(set) var reportTiming: (average: Double, longest: Double)?
    /// Settings stored on the controller.
    private(set) var settings: DeviceSettings?
    /// The controller's four on-board profiles, and which one is active.
    private(set) var profiles: [Profile] = []
    /// Each profile's lighting, by slot.
    private(set) var lighting: [Int: Lighting] = [:]
    private(set) var activeProfile: Int?
    /// The controller is connected over Bluetooth (live view only).
    private(set) var bluetooth = false
    private(set) var bluetoothBattery: Int?

    @ObservationIgnored var started = false
    @ObservationIgnored private let channel = SettingsChannel()
    @ObservationIgnored private let pad = BluetoothPad()
    @ObservationIgnored private let xinput = XInputPipe()
    @ObservationIgnored private let virtualPad = VirtualPad()
    @ObservationIgnored private var windowShown = false
    /// The app switched the third-party flag off for the Xbox controller, and owes it back.
    @ObservationIgnored private var flagOffForPad = false
    @ObservationIgnored private var liveViewers = 0
    @ObservationIgnored private var keepAlive: Task<Void, Never>?
    @ObservationIgnored private var profileWatch: Task<Void, Never>?
    /// The keep-alive stays quiet while a screen upload has the channel.
    @ObservationIgnored private var uploadingScreen = false

    func start() {
        if UserDefaults.standard.bool(forKey: "keyboardMouse") { setKeyboardMouse(true, prompt: false) }
        channel.start()
        pad.start()
        Task { await watchChannel() }
        Task { await watchPad() }
        Task { await watchXInput() }
        Task { await refreshUI() }
        Task { await watchScreenChip() }
        startVirtualPad()
    }

    // MARK: - Xbox controller for games

    /// Whether games get a standard Xbox controller fed by the Apex 5 on the cable (the ApexPad
    /// helper). It carries what the cable's Xbox interface carries, the same as games get on
    /// Windows: the controller's own remaps, gyro-to-stick, macros and turbo, at ~1000 Hz.
    private(set) var xboxForGames = UserDefaults.standard.object(forKey: "xboxForGames") as? Bool ?? true
    private(set) var padStatus: VirtualPad.Status = .off
    var padActive: Bool { padStatus == .on }

    func setXboxForGames(_ on: Bool) {
        xboxForGames = on
        UserDefaults.standard.set(on, forKey: "xboxForGames")
        updatePad()
    }

    private func startVirtualPad() {
        let pad = virtualPad, xinput = xinput
        // Every report, as it arrives: the Xbox interface normally, the raw stream while the
        // app has taken the controller over (the Xbox interface is quiet then).
        xinput.live.forward { pad.send($0) }
        channel.live.forward { pad.send($0) }
        pad.onRumble = { xinput.rumble($0) }
        pad.onStatus = { [weak self] status in Task { @MainActor in self?.padStatusChanged(status) } }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [channel] _ in
            pad.stop()
            // Steam and SDL games read the controller directly again once the app is gone.
            if UserDefaults.standard.bool(forKey: "flagOffForPad") { channel.sendAndWait(Flydigi.setDataStreams(thirdPartyControl: true)) }
        }
    }

    /// The helper runs while the Apex 5 is on the cable and the setting is on.
    private func updatePad() {
        let want = xboxForGames && connected && info != nil && info?.connection != .wireless
        if want { virtualPad.start() } else { virtualPad.stop() }
        xinput.setWanted(windowShown || want)
    }

    private func padStatusChanged(_ status: VirtualPad.Status) {
        padStatus = status
        Log.usb.notice("xbox controller for games: \(String(describing: status), privacy: .public)")
        Task {
            // So games don't see the Apex 5 twice, Steam and SDL stop seeing it directly while
            // the Xbox controller is up (unless the app is holding it right now).
            if status == .on, !held { await setThirdParty(false) }
            if status != .on, status != .starting { await setThirdParty(true) }
        }
    }

    /// Sets the controller's third-party flag on the Xbox controller's behalf, remembering to put
    /// it back.
    private func setThirdParty(_ on: Bool) async {
        guard connected else { return }
        if on, !flagOffForPad { return }
        if !on, fullControllerEnabled == false { return }
        _ = try? await channel.request(Flydigi.setDataStreams(thirdPartyControl: on))
        flagOffForPad = !on
        UserDefaults.standard.set(flagOffForPad, forKey: "flagOffForPad")
        await loadStatus()
    }

    /// What to tell the user when something can't be changed right now.
    func cableNote(_ what: String) -> String {
        if screenChipWaiting { return "The controller is waiting for a screen upload to finish. Upload to the screen again to bring it back." }
        return bluetooth
            ? "Over Bluetooth the controller can't be changed. Connect it with the USB-C cable to change \(what); it keeps your changes when you go back to Bluetooth."
            : "Connect your Apex 5 with the USB-C cable to change \(what)."
    }

    // MARK: - Settings

    func setFullController(_ on: Bool) async {
        _ = try? await channel.request(Flydigi.setDataStreams(thirdPartyControl: on))
        await loadStatus()
        if on, liveViewers > 0 { beginLive() }
        if !on { endLive() }
    }

    func set(_ s: DeviceSettings.Switch, _ on: Bool) async { await apply(Flydigi.set(s, on)) }
    func setSleep(minutes: Int) async { await apply(Flydigi.setSleep(minutes: minutes)) }
    func setPrecision(_ p: DeviceSettings.Precision) async { await apply(Flydigi.setPrecision(p)) }
    func setSensitivity(_ s: DeviceSettings.Sensitivity) async { await apply(Flydigi.setSensitivity(s)) }
    func setReportRate(_ r: DeviceSettings.ReportRate) async { await apply(Flydigi.setReportRate(r)) }

    /// Writes a setting, then reads everything back so the UI shows what the controller actually stored.
    private func apply(_ frame: Data) async {
        _ = try? await channel.request(frame)
        await loadSettings()
    }

    private func loadSettings() async {
        if let reply = try? await channel.request(Flydigi.readSettings()) {
            settings = DeviceSettings(reply: reply)
        }
    }

    /// The profile button changes go to: the one the controller is using.
    var editingProfile: Profile? { profiles.first { $0.slot == (activeProfile ?? 0) } }
    var editingLighting: Lighting? { lighting[activeProfile ?? 0] }
    /// True while a profile write is in flight.
    private(set) var saving = false

    func remap(_ key: FlydigiKey, to mapping: KeyMapping) async {
        await edit { $0.setMapping(mapping, for: key) }
    }

    func setTrigger(_ t: TriggerConfig, left: Bool) async { await edit { $0.setTrigger(t, left: left) } }
    func setVibration(_ v: VibrationConfig) async { await edit { $0.setVibration(v) } }
    func setGyro(_ g: GyroConfig) async { await edit { $0.setGyro(g) } }

    func rename(slot: Int, to name: String) async {
        await edit(slot: slot) { $0.setName(name) }
    }

    /// Puts profile `slot` back to Flydigi's factory settings (backed up first like any change).
    func resetProfile(_ slot: Int) async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        _ = try? await channel.request(Flydigi.resetProfile(slot), timeout: .seconds(2))
        await reloadProfile(slot)
        await reloadLighting(slot)
    }

    /// Profile `slot` as a file to share or keep.
    func exportProfile(_ slot: Int) -> ProfileFile? {
        guard let p = profiles.first(where: { $0.slot == slot }) else { return nil }
        return ProfileFile(profile: p, lighting: lighting[slot], name: displayName(p))
    }

    /// Writes a profile file into `slot` (only the bytes that differ, backed up first like any change).
    func importProfile(_ file: ProfileFile, into slot: Int) async {
        guard let new = file.profile(for: slot) else { return }
        await edit(slot: slot) { $0 = new }
        if let light = file.lighting(for: slot) { await editLighting(slot: slot) { $0 = light } }
    }

    /// Applies `change` to a profile's lighting (the active one by default) and writes only what changed.
    func editLighting(slot: Int? = nil, _ change: (inout Lighting) -> Void) async {
        guard let old = slot.map({ lighting[$0] }) ?? editingLighting, !saving else { return }
        var new = old
        change(&new)
        let frames = Flydigi.writeLighting(from: old, to: new)
        guard !frames.isEmpty else { return }
        saving = true
        defer { saving = false }
        for frame in frames {
            do { _ = try await channel.request(frame, timeout: .seconds(1)) } catch { break }
        }
        await reloadLighting(old.slot)
    }

    private func reloadLighting(_ slot: Int) async {
        let active = activeProfile

        let box = AssemblerBox(command: .readLighting)
        guard (try? await channel.collect(Flydigi.readLighting(slot)) { box.add($0) }) != nil,
              let r = box.result, let l = Lighting(slot: r.slot, bytes: r.bytes) else { await switchBack(to: active); return }
        await switchBack(to: active)
        lighting[slot] = l
        ProfileBackup.save(profiles, lighting: Array(lighting.values))
    }

    func setStick(_ config: StickConfig, left: Bool) async {
        await edit { $0.setStick(config, left: left) }
    }

    /// A macro transaction is the only operation here that commits the whole bank.
    /// Pin the editor's snapshot and reject stale work, even if both slots have identical macros.
    func writeMacro(_ macro: Macro?, on key: FlydigiKey, in profile: Profile) async throws {
        guard !saving, recordedSteps == nil, activeProfile == profile.slot, editingProfile == profile,
              let light = lighting[profile.slot], connected else {
            throw MacroError("Profile unavailable or changed. Reopen the editor.")
        }
        let edited = try profile.editingMacro(on: key, with: macro)
        var version = UInt16.random(in: 0..<UInt16.max)
        while version == UInt16(profile.bytes[225]) | UInt16(profile.bytes[226]) << 8 {
            version = UInt16.random(in: 0..<UInt16.max)
        }
        saving = true
        defer { saving = false }
        try ProfileBackup.beforeMacro(profile, light)
        let verified = try await channel.macroTransfer.commit(from: profile, to: edited, lighting: light, version: version)
        profiles = profiles.map { $0.slot == profile.slot ? verified : $0 }
        ProfileBackup.save(profiles, lighting: Array(lighting.values))
    }

    /// Steps recorded so far, while recording a macro from the controller.
    private(set) var recordedSteps: [Macro.Step]?
    private var recordingTask: Task<Void, Never>?

    /// Whether the app can read the controller's input when it needs to: over the cable with
    /// Full controller on, or over Bluetooth.
    var canRead: Bool { connected ? fullControllerEnabled == true || padActive : bluetooth }

    /// Where input comes from: the cable's stream, or Bluetooth.
    private var inputSource: LiveInput { connected || !bluetooth ? channel.live : pad.live }

    func startRecording(limit: Int) {
        guard limit >= 2, canRead, recordingTask == nil else { return }
        recordedSteps = []
        hold()
        let source = inputSource
        recordingTask = Task {
            await waitUntilLive()
            guard !Task.isCancelled, held || (!connected && bluetooth) else { return }
            var recorder = MacroRecorder(limit: limit)
            let start = ContinuousClock.now
            func elapsed() -> Int { Int((ContinuousClock.now - start) / .milliseconds(1)) }
            while !Task.isCancelled, !recorder.isFull, held || (!connected && bluetooth) {
                recorder.add(source.snapshot().state, at: elapsed())
                if recorder.steps.count != recordedSteps?.count { recordedSteps = recorder.steps }
                try? await Task.sleep(for: .milliseconds(2))
            }
            recordedSteps = recorder.finish(at: elapsed())
        }
    }

    /// Stops recording and returns what was recorded.
    func stopRecording() async -> [Macro.Step] {
        recordingTask?.cancel()
        await recordingTask?.value
        if recordingTask != nil { release() }
        recordingTask = nil
        defer { recordedSteps = nil }
        return recordedSteps ?? []
    }

    /// True while waiting for the user to press a button on the controller.
    private(set) var listening = false
    private var listenTask: Task<FlydigiKey?, Never>?

    /// Waits for the next press of one of `targets` on the controller (up to 15 s) and returns
    /// it, or nil if cancelled or nothing was pressed. Buttons already held when it starts don't count.
    func nextPress(among targets: [FlydigiKey] = FlydigiKey.remapTargets) async -> FlydigiKey? {
        guard canRead else { return nil }
        listenTask?.cancel()
        hold()
        defer { release() }
        await waitUntilLive()
        let source = inputSource
        let task = Task { () -> FlydigiKey? in
            var held = FlydigiKey.pressed(in: source.snapshot().state, among: targets)
            let deadline = ContinuousClock.now + .seconds(15)
            while !Task.isCancelled, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(4))
                let down = FlydigiKey.pressed(in: source.snapshot().state, among: targets)
                if let key = targets.first(where: { down.contains($0) && !held.contains($0) }) { return key }
                held = down
            }
            return nil
        }
        listenTask = task
        listening = true
        let key = await task.value
        if listenTask == task { listening = false; listenTask = nil }
        return key
    }

    func cancelListening() { listenTask?.cancel() }

    func setTurbo(_ key: FlydigiKey, _ turbo: (mode: TurboMode, speed: UInt8)?) async {
        await edit { $0.setTurbo(turbo, for: key) }
    }

    /// Applies `change` to the active profile, writes only what changed, then reads the profile
    /// back so the app shows what the controller actually stored.
    private func edit(slot: Int? = nil, _ change: (inout Profile) -> Void) async {
        let target = slot ?? activeProfile ?? 0
        guard let old = profiles.first(where: { $0.slot == target }), !saving else { return }
        var new = old
        change(&new)
        let frames = Flydigi.writeProfile(from: old, to: new)
        guard !frames.isEmpty else { return }
        saving = true
        defer { saving = false }
        for frame in frames {
            do { _ = try await channel.request(frame, timeout: .seconds(1)) } catch {
                Log.settings.error("profile write failed at command \(frame[frame.startIndex + 2])")
                break
            }
        }
        await reloadProfile(old.slot)
    }

    private func reloadProfile(_ slot: Int) async {
        let active = activeProfile

        let box = AssemblerBox()
        guard (try? await channel.collect(Flydigi.readProfile(slot)) { box.add($0) }) != nil,
              let r = box.result, let p = Profile(slot: r.slot, bytes: r.bytes) else { await switchBack(to: active); return }
        await switchBack(to: active)
        profiles = profiles.map { $0.slot == slot ? p : $0 }
        ProfileBackup.save(profiles, lighting: Array(lighting.values))
    }

    /// Makes `slot` the active profile, like the controller's Fast Swap.
    func useProfile(_ slot: Int) async {
        guard !saving else { return }
        _ = try? await channel.request(Flydigi.applyProfile(slot))
        await loadActiveProfile()
    }

    private func loadActiveProfile() async {
        if let reply = try? await channel.request(Flydigi.readProfileVersions()) {
            activeProfile = Flydigi.activeProfile(reply)
        }
    }

    /// Reading a profile makes it the controller's active one (Space Station switches back after
    /// reading too), so after reads this puts the profile the user was on back.
    private func switchBack(to slot: Int?) async {
        guard let slot else { return }
        await loadActiveProfile()
        if activeProfile != slot {
            _ = try? await channel.request(Flydigi.applyProfile(slot))
            await loadActiveProfile()
        }
    }

    private func loadProfiles() async {
        await loadActiveProfile()
        let active = activeProfile

        var loaded: [Profile] = []
        for slot in 0..<4 {
            let box = AssemblerBox()
            do {
                try await channel.collect(Flydigi.readProfile(slot)) { reply in box.add(reply) }
            } catch {
                Log.settings.error("reading profile \(slot) failed")
                continue
            }
            if let r = box.result, let p = Profile(slot: r.slot, bytes: r.bytes) { loaded.append(p) }
            let lightBox = AssemblerBox(command: .readLighting)
            if (try? await channel.collect(Flydigi.readLighting(slot)) { lightBox.add($0) }) != nil,
               let r = lightBox.result, let l = Lighting(slot: r.slot, bytes: r.bytes) {
                lighting[slot] = l
            }
        }
        await switchBack(to: active)
        profiles = loaded
        ProfileBackup.save(loaded, lighting: Array(lighting.values))
    }

    /// Runs the grip motors (0-255 each) for a moment, for the input test.
    func rumble(left: UInt8, right: UInt8) async {
        if !connected, bluetooth {
            pad.rumble(strong: UInt8(Int(left) * 100 / 255), weak: UInt8(Int(right) * 100 / 255), duration: .milliseconds(400))
            return
        }
        try? await channel.send(Flydigi.frame(.rumble, [left, right, 0, 0]))
        try? await Task.sleep(for: .milliseconds(400))
        try? await channel.send(Flydigi.frame(.rumble, [0, 0, 0, 0]))
    }

    func testRumble() async {
        if !connected, bluetooth {
            pad.rumble(strong: 75, weak: 75, duration: .milliseconds(350))
            return
        }
        try? await channel.send(Flydigi.frame(.rumble, [0xC0, 0xC0, 0, 0]))
        try? await Task.sleep(for: .milliseconds(350))
        try? await channel.send(Flydigi.frame(.rumble, [0, 0, 0, 0]))
    }

    // MARK: - Keyboard & mouse

    /// Whether buttons, sticks and gyro type and move the pointer (as mapped per profile).
    private(set) var keyboardMouseOn = false
    /// Mappings by profile slot, kept on this Mac like Space Station keeps them on the PC.
    private(set) var keyboardMouseMaps: [Int: KeyboardMouseMap] = KeyboardMouseStore.load()
    @ObservationIgnored private var keyboardMouseTask: Task<Void, Never>?

    var keyboardMouseMap: KeyboardMouseMap { keyboardMouseMaps[activeProfile ?? 0] ?? KeyboardMouseMap() }

    func editKeyboardMouse(_ change: (inout KeyboardMouseMap) -> Void) {
        var map = keyboardMouseMap
        change(&map)
        keyboardMouseMaps[activeProfile ?? 0] = map
        KeyboardMouseStore.save(keyboardMouseMaps)
    }

    /// `prompt` shows macOS's Accessibility prompt when permission is missing; it's off when
    /// the app restores the setting at launch.
    func setKeyboardMouse(_ on: Bool, prompt: Bool = true) {
        guard on != keyboardMouseOn else { return }
        keyboardMouseOn = on
        UserDefaults.standard.set(on, forKey: "keyboardMouse")
        if on {
            if prompt { KeyboardMouseOutput.requestTrust() }
            // Holding the controller keeps its input coming while the window is closed.
            hold()
            keyboardMouseTask = Task { await runKeyboardMouse() }
        } else {
            keyboardMouseTask?.cancel()
            keyboardMouseTask = nil
            release()
        }
    }

    private func runKeyboardMouse() async {
        let output = KeyboardMouseOutput()
        var engine = KeyboardMouseEngine(map: keyboardMouseMap)
        var last = ContinuousClock.now
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(2))
            let now = ContinuousClock.now
            let dt = Double((now - last) / .microseconds(1)) / 1_000_000
            last = now
            guard live else {
                output.post(engine.releaseAll())
                continue
            }
            engine.map = keyboardMouseMap
            let source = connected || !bluetooth ? channel.live : pad.live
            var gyro: KeyboardMouseEngine.GyroMouse?
            if let g = editingProfile?.gyro, g.target == .mouse {
                gyro = .init(sensitivity: g.sensitivity, key: g.key, hold: g.activation == .hold)
            }
            output.post(engine.step(source.snapshot().state, dt: dt, gyro: gyro))
        }
        output.post(engine.releaseAll())
    }

    // MARK: - Screen

    enum ScreenUpload: Equatable {
        case sending(Double)
        case done
        case failed(String)
    }

    /// Progress of the last screen upload.
    private(set) var screenUpload: ScreenUpload?

    /// The controller is offline on purpose while its screen chip takes an upload.
    var updatingScreen: Bool {
        if case .sending = screenUpload { true } else { false }
    }

    /// The controller is still on its screen chip's port after an upload that didn't finish, and
    /// comes back once one does.
    private(set) var screenChipWaiting = false

    private func watchScreenChip() async {
        while !Task.isCancelled {
            let waiting = !connected && !updatingScreen && ScreenChipPort.find() != nil
            if waiting != screenChipWaiting { screenChipWaiting = waiting }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private static let lastDeviceIDKey = "lastDeviceID"

    /// Flydigi's own animation for this controller, if it has been copied out of Space Station's
    /// installer (scripts/screen-default.ts). It's their artwork, so the app doesn't ship it.
    var defaultScreenFile: URL? {
        // While the screen chip waits there's no controller to ask, so the last one seen.
        guard let id = info.map({ Int($0.deviceID) }) ?? UserDefaults.standard.object(forKey: Self.lastDeviceIDKey) as? Int else { return nil }
        let url = ProfileBackup.folder.deletingLastPathComponent()
            .appendingPathComponent("Screen/default_screen_image_\(id).bin")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Whether a screen upload can start: it needs the cable (the controller switches to its
    /// screen chip's USB port), or the chip already waiting after an upload that stopped.
    var canUploadScreen: Bool {
        (connected && info?.connection != .wireless) || screenChipWaiting
    }

    /// Sends an animation (encoded frames) to the controller's screen, as Space Station does
    /// (see `Screen`): the controller drops off USB while its screen chip takes the frames, then
    /// restarts with them. `frameTime` is per frame in 10 ms steps.
    func uploadScreen(_ frames: [[UInt8]], frameTime: Int, restoreDefault: Bool = false) async {
        let frames = Array(frames.prefix(Screen.maxFrames))
        guard !frames.isEmpty, !saving, canUploadScreen else { return }
        saving = true
        uploadingScreen = true
        defer { saving = false; uploadingScreen = false }
        screenUpload = .sending(0)
        Log.settings.notice("screen upload: \(frames.count) frames")
        var port = ScreenChipPort.find()
        if port == nil {
            try? await channel.send(ScreenChip.switchCommand)
            for _ in 0..<60 where port == nil {
                try? await Task.sleep(for: .milliseconds(500))
                port = ScreenChipPort.find()
            }
        }
        guard let port else {
            screenUpload = .failed("The controller didn't switch to updating its screen. Unplug the cable, plug it back in and try again.")
            return
        }
        do {
            try await Task.detached { [weak self] in
                var shown = 0.0
                try ScreenChipPort.upload(frames, frameTime: frameTime, restoreDefault: restoreDefault, port: port) { p in
                    guard p - shown >= 0.01 || p >= 1 else { return }
                    shown = p
                    Task { @MainActor in self?.screenUpload = .sending(p) }
                }
            }.value
            screenUpload = .done
        } catch {
            let message = (error as? ScreenChipPort.Failed)?.message ?? error.localizedDescription
            Log.settings.error("screen upload failed: \(message, privacy: .public)")
            screenUpload = .failed(message + " Try again; the controller waits in update mode until an upload finishes.")
        }
    }

    func restoreDefaultScreen() async {
        guard let url = defaultScreenFile, let data = try? Data(contentsOf: url) else { return }
        // Space Station restores with no frame time and the restore flag set.
        await uploadScreen(Screen.frames(in: [UInt8](data)), frameTime: 0, restoreDefault: true)
    }

    // MARK: - Live view

    /// Views showing live input call this on appear/disappear; the controller is held while any are visible.
    /// Holds the controller so its own input stream comes in. On the cable this is a takeover:
    /// while held, the controller skips its own remaps, gyro, macros and turbo (as with Steam or
    /// any SDL game), so the app only holds it while something needs live input: the input test,
    /// the stick panel, recording, waiting for a press, keyboard & mouse. Over Bluetooth nothing
    /// is taken over and input is always live.
    func hold() {
        liveViewers += 1
        if liveViewers == 1 { beginLive() }
    }

    func release() {
        liveViewers = max(0, liveViewers - 1)
        if liveViewers == 0 { endLive() }
    }

    private func waitUntilLive() async {
        for _ in 0..<50 where connected && !held { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// The main window shows the controller: read the cable's Xbox interface so the drawing is
    /// live without a takeover. Closed, it's let go so Steam can use it.
    func showingController(_ on: Bool) {
        windowShown = on
        updatePad()
    }

    private func watchXInput() async {
        for await open in xinput.eventStream {
            xinputOpen = open
            if !live { state = GamepadState() }
        }
    }

    private func beginLive() {
        if !connected, bluetooth { return }
        guard keepAlive == nil, connected, fullControllerEnabled == true || padActive else { return }
        keepAlive = Task {
            // Taking over needs the third-party flag, which is off while the Xbox controller is up.
            if fullControllerEnabled != true {
                _ = try? await channel.request(Flydigi.setDataStreams(thirdPartyControl: true))
                await loadStatus()
            }
            while !Task.isCancelled {
                if uploadingScreen {
                    try? await Task.sleep(for: .seconds(1))
                    continue
                }
                if let reply = try? await channel.request(Flydigi.acquire(true)) {
                    held = Flydigi.acquireGranted(reply) ?? false
                }
                // Well inside the controller's ~15 s release timeout.
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func endLive() {
        keepAlive?.cancel()
        keepAlive = nil
        guard connected, held else { return }
        held = false
        if !live { state = GamepadState() }
        Task {
            try? await channel.send(Flydigi.acquire(false))
            if padActive {
                _ = try? await channel.request(Flydigi.setDataStreams(thirdPartyControl: false))
                await loadStatus()
            }
        }
    }

    /// The controller can switch profiles itself (Fn + a face button), so keep up. Reading the
    /// active profile doesn't take the controller over.
    private func watchActiveProfile() async {
        while connected, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(5))
            if connected, !uploadingScreen, !saving { await loadActiveProfile() }
        }
    }

    // MARK: - Channel

    private func watchChannel() async {
        for await event in channel.eventStream {
            switch event {
            case .connected:
                connected = true
                held = false
                state = GamepadState()
                await loadInfo()
                await loadStatus()
                await loadSettings()
                await loadProfiles()
                if UserDefaults.standard.bool(forKey: "flagOffForPad") { flagOffForPad = true }
                updatePad()
                if liveViewers > 0 { beginLive() }
                profileWatch?.cancel()
                profileWatch = Task { await watchActiveProfile() }
            case .disconnected:
                connected = false
                info = nil
                settings = nil
                profiles = []
                lighting = [:]
                activeProfile = nil
                fullControllerEnabled = nil
                keepAlive?.cancel()
                keepAlive = nil
                held = false
                state = GamepadState()
                updatePad()
            }
        }
    }

    private func watchPad() async {
        for await event in pad.eventStream {
            switch event {
            case .connected:
                bluetooth = true
            case .disconnected:
                bluetooth = false
                bluetoothBattery = nil
                if !connected { state = GamepadState() }
            }
        }
    }

    private func loadInfo() async {
        for _ in 0..<3 {
            if let reply = try? await channel.request(Flydigi.frame(.getInfo)), let info = DeviceInfo(reply: reply) {
                self.info = info
                UserDefaults.standard.set(Int(info.deviceID), forKey: Self.lastDeviceIDKey)
                return
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
    }

    private func loadStatus() async {
        if let reply = try? await channel.request(Flydigi.frame(.getStatus)) {
            fullControllerEnabled = Flydigi.thirdPartyAllowed(reply)
        }
    }

    /// Redraw at display rate, not at the controller's ~1000 Hz.
    private func refreshUI() async {
        // Input comes from the cable's stream when there is one, otherwise from Bluetooth.
        var source = channel.live
        var lastCount = source.snapshot().count
        var lastRateAt = ContinuousClock.now
        // Turbo and Fn are combo keys: the controller only reports them as a brief pulse when
        // they're released on their own, so their highlight is held long enough to see.
        var pulseUntil: [UInt32: ContinuousClock.Instant] = [:]
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(16))
            let current = held ? channel.live
                : connected ? (xinputOpen ? xinput.live : channel.live)
                : bluetooth ? pad.live : channel.live
            if current !== source {
                source = current
                lastCount = source.snapshot().count
            }
            let snap = source.snapshot()
            let changes = source.takeChanges()
            if live, !changes.isEmpty { inputLog.add(changes, shown: logName) }
            var shown = snap.state
            // Over the cable the stream has the physical buttons; light what remapped ones act as too.
            if held, let profile = editingProfile { shown = shown.applyingRemaps(of: profile) }
            let now = ContinuousClock.now
            for key in [GamepadButtons.turbo, .fn] {
                if snap.state.buttons.contains(key) { pulseUntil[key.rawValue] = now + .milliseconds(500) }
                if let until = pulseUntil[key.rawValue], until > now { shown.buttons.insert(key) }
            }
            if live, shown != state { state = shown }
            if ContinuousClock.now - lastRateAt >= .seconds(1) {
                reportRate = live ? snap.count - lastCount : 0
                let timing = source.takeTiming()
                reportTiming = live ? timing : nil
                if bluetoothBattery != pad.battery { bluetoothBattery = pad.battery }
                lastCount = snap.count
                lastRateAt = .now
            }
        }
    }
}


/// Keeps a copy of every profile read from the controller, so nothing written later can be lost.
/// Backups live in ~/Library/Application Support/Apex Station/Backups/<date>/profile-<slot>.bin;
/// a new folder is only made when something changed since the last one.
enum ProfileBackup {
    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Apex Station/Backups", isDirectory: true)
    }

    static func beforeMacro(_ profile: Profile, _ light: Lighting) throws {
        let dir = folder.deletingLastPathComponent().appendingPathComponent("Macro Backups/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(profile.bytes).write(to: dir.appendingPathComponent("profile-\(profile.slot).bin"), options: .atomic)
        try Data(light.bytes).write(to: dir.appendingPathComponent("lighting-\(profile.slot).bin"), options: .atomic)
    }

    static func save(_ profiles: [Profile], lighting: [Lighting] = []) {
        guard !profiles.isEmpty else { return }
        let fm = FileManager.default
        let latest = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?
            .filter(\.hasDirectoryPath).sorted { $0.lastPathComponent < $1.lastPathComponent }.last
        if let latest,
           profiles.allSatisfy({ (try? Data(contentsOf: latest.appendingPathComponent("profile-\($0.slot).bin"))) == Data($0.bytes) }),
           lighting.allSatisfy({ (try? Data(contentsOf: latest.appendingPathComponent("lighting-\($0.slot).bin"))) == Data($0.bytes) }) {
            return
        }
        let stamp = ISO8601DateFormatter.string(from: .now, timeZone: .current, formatOptions: [.withFullDate, .withTime, .withDashSeparatorInDate])
        let dir = folder.appendingPathComponent(stamp, isDirectory: true)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for p in profiles { try Data(p.bytes).write(to: dir.appendingPathComponent("profile-\(p.slot).bin")) }
            for l in lighting { try Data(l.bytes).write(to: dir.appendingPathComponent("lighting-\(l.slot).bin")) }
            Log.settings.notice("backed up \(profiles.count) profiles to \(dir.path, privacy: .public)")
        } catch {
            Log.settings.error("profile backup failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

extension Lighting {
    /// Flydigi's default animation (12 LEDs × 10 frames), recorded from a factory profile, used
    /// to switch a profile back to "Default" after a custom colour overwrote its frames.
    static let factoryFrames = [UInt8](Data(base64Encoded: "AICAAICAAICAAHGOAGCfAEm2ACvUAAD/KgDVSQC2YACfcQCOALZJALZJALZJAJ9gAI5xAICAAHGOAGCfAEm2ACvUAAD/KgDVK9QAK9QAK9QAAP8AANUqALZJAJ9gAI5xAICAAHGOAGCfAEm2cY4AcY4AcY4AYJ8ASbYAK9QAAP8AANUqALZJAJ9gAI5xAICAn2AAn2AAn2AAjnEAgIAAcY4AYJ8ASbYAK9QAAP8AANUqALZJ/wAA/wAA/wAA1CoAtkkAn2AAjnEAgIAAcY4AYJ8ASbYAK9QAnwBgnwBgnwBgtgBJ1AAr/wAA1CoAtkkAn2AAjnEAgIAAcY4AcQCOcQCOcQCOgACAjgBxnwBgtgBJ1AAr/wAA1CoAtkkAn2AAKgDVKgDVKgDVSQC2YACfcQCOgACAjgBxnwBgtgBJ1AAr/wAAAEm2AEm2AEm2ACvUAAD/KgDVSQC2YACfcQCOgACAjgBxnwBg")!)
}

/// Keyboard & mouse mappings, saved in Application Support as JSON.
enum KeyboardMouseStore {
    private static var file: URL {
        ProfileBackup.folder.deletingLastPathComponent().appendingPathComponent("keyboard-mouse.json")
    }

    static func load() -> [Int: KeyboardMouseMap] {
        guard let data = try? Data(contentsOf: file) else { return [:] }
        return (try? JSONDecoder().decode([Int: KeyboardMouseMap].self, from: data)) ?? [:]
    }

    static func save(_ maps: [Int: KeyboardMouseMap]) {
        guard let data = try? JSONEncoder().encode(maps) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file)
    }
}
