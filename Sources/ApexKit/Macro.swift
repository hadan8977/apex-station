import Foundation

/// A macro stored on the controller: pressing `key` plays back `steps`.
public struct Macro: Sendable, Equatable, Codable {
    public enum Mode: UInt8, Sendable, CaseIterable, Codable { case once = 1, whileHeld = 2, toggle = 3 }

    public struct Step: Sendable, Equatable, Codable {
        public var key: FlydigiKey
        public var press: Bool
        /// Milliseconds from the start of the macro.
        public var time: Int
        public init(key: FlydigiKey, press: Bool, time: Int) {
            self.key = key
            self.press = press
            self.time = time
        }
    }

    public var key: FlydigiKey
    public var mode: Mode
    public var steps: [Step]
    /// Pause between repeats when it loops (while held or toggled), in ms, 0-2540 in 10 ms steps.
    public var interval: Int

    /// Space Station's default pause between repeats.
    public static let defaultInterval = 50

    public init(key: FlydigiKey, mode: Mode, steps: [Step], interval: Int = Macro.defaultInterval) {
        self.key = key
        self.mode = mode
        self.steps = steps
        self.interval = interval
    }
}

public struct MacroError: LocalizedError, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

extension Macro {
    public static let maxTime = 655_350
    public static let maxInterval = 2540

    public func validate() throws {
        guard FlydigiKey.apex5.contains(key), !steps.isEmpty else { throw MacroError("Add a button press and release.") }
        guard (0...Self.maxInterval).contains(interval), interval % 10 == 0 else {
            throw MacroError("Repeat gap must be 0–2540 ms in 10 ms increments.")
        }
        var held = Set<FlydigiKey>()
        var last = 0
        for (i, step) in steps.enumerated() {
            guard (last...Self.maxTime).contains(step.time), step.time % 10 == 0 else {
                throw MacroError("Step \(i + 1) needs ordered 10 ms timing within 655350 ms.")
            }
            guard FlydigiKey.macroTargets.contains(step.key) else { throw MacroError("Unsupported output at step \(i + 1).") }
            guard held.contains(step.key) != step.press else {
                throw MacroError("Step \(i + 1) needs a \(step.press ? "release" : "press") of \(step.key.name) first.")
            }
            if step.press { held.insert(step.key) } else { held.remove(step.key) }
            last = step.time
        }
        if let key = held.first { throw MacroError("Add a release for \(key.name).") }
    }
}

extension Profile {
    public static let maxMacros = 5
    public static let maxMacroSteps = 128
    private static let page = 230..<768
    private static let intervals = 820..<825

    public var macros: [Macro] { (try? decodedMacros()) ?? [] }

    /// Editing needs the entire page to be understood. Never repack a partial decode.
    public func decodedMacros() throws -> [Macro] {
        guard bytes.count == Self.size, bytes.starts(with: [1, 3]) else {
            throw MacroError("Onboard editing requires an Apex 5 format 3.1 profile.")
        }
        let d = Array(bytes[Self.page])
        let count = Int(d[0])
        let invalid = MacroError("Unknown or damaged macro page. Editing is disabled.")
        if count == 255 && d.allSatisfy({ $0 == 255 }) { return [] }
        guard count <= Self.maxMacros else { throw invalid }
        var result: [Macro] = []
        var cursor = 6
        var total = 0
        for i in 0..<count {
            let start = 6 + Int(d[1 + i]) * 4
            guard start == cursor, start + 4 <= d.count,
                  let key = FlydigiKey(rawValue: d[start]), FlydigiKey.apex5.contains(key),
                  !result.contains(where: { $0.key == key }),
                  let mode = Macro.Mode(rawValue: d[start + 3]) else { throw invalid }
            let n = Int(d[start + 1]) | Int(d[start + 2]) << 8
            total += n
            cursor = start + 4 + n * 4
            guard n > 0, cursor <= d.count, total <= Self.maxMacroSteps else { throw invalid }
            var steps: [Macro.Step] = []
            for offset in stride(from: start + 4, to: cursor, by: 4) {
                guard let target = FlydigiKey(rawValue: d[offset + 2]), FlydigiKey.macroTargets.contains(target),
                      d[offset + 3] <= 1 else { throw invalid }
                let time = (Int(d[offset]) | Int(d[offset + 1]) << 8) * 10
                guard time >= (steps.last?.time ?? 0) else { throw invalid }
                steps.append(.init(key: target, press: d[offset + 3] == 1, time: time))
            }
            let gap = bytes[Self.intervals.lowerBound + i]
            result.append(Macro(key: key, mode: mode, steps: steps,
                                interval: gap == 255 ? Macro.defaultInterval : Int(gap) * 10))
        }
        return result
    }

    /// Replace in place so the other triggers retain their order and interval.
    public func editingMacro(on key: FlydigiKey, with macro: Macro?) throws -> Profile {
        var list = try decodedMacros()
        if let macro {
            guard macro.key == key else { throw MacroError("Trigger changed.") }
            try macro.validate()
            if let index = list.firstIndex(where: { $0.key == key }) { list[index] = macro }
            else { list.append(macro) }
        } else {
            list.removeAll { $0.key == key }
        }
        var copy = self
        try copy.setMacros(list)
        if macro != nil { copy.setMapping(.macro, for: key) }
        return copy
    }

    public mutating func setMacros(_ list: [Macro]) throws {
        let old = try decodedMacros()
        guard list.count <= Self.maxMacros, Set(list.map(\.key)).count == list.count else {
            throw MacroError("Use up to five different triggers.")
        }
        guard list.reduce(0, { $0 + $1.steps.count }) <= Self.maxMacroSteps else {
            throw MacroError("All five macros share 128 steps.")
        }
        var page = [UInt8](repeating: 0, count: 6)
        page[0] = UInt8(list.count)
        var gaps = [UInt8](repeating: 255, count: Self.maxMacros)
        var copy = self
        for removed in old where !list.contains(where: { $0.key == removed.key }) && mapping(for: removed.key) == .macro {
            copy.setMapping(.standard, for: removed.key)
        }
        for (i, macro) in list.enumerated() {
            if let previous = old.firstIndex(of: macro) {
                gaps[i] = bytes[Self.intervals.lowerBound + previous]
            } else {
                try macro.validate()
                copy.setMapping(.macro, for: macro.key)
                gaps[i] = UInt8(macro.interval / 10)
            }
            page[1 + i] = UInt8((page.count - 6) / 4)
            page += [macro.key.rawValue, UInt8(macro.steps.count), 0, macro.mode.rawValue]
            for step in macro.steps {
                let ticks = step.time / 10
                page += [UInt8(ticks & 255), UInt8(ticks >> 8), step.key.rawValue, step.press ? 1 : 0]
            }
        }
        page += [UInt8](repeating: 255, count: Self.page.count - page.count)
        copy.bytes.replaceSubrange(Self.page, with: page)
        copy.bytes.replaceSubrange(Self.intervals, with: gaps)
        self = copy
    }
}

extension FlydigiKey {
    /// Buttons a macro can press: the ones a game sees.
    public static let macroTargets: [FlydigiKey] = [
        .a, .b, .x, .y, .lb, .rb, .lt, .rt, .up, .down, .left, .right, .l3, .r3, .view, .menu,
    ]

    /// Buttons another button can be made to act as.
    public static let remapTargets: [FlydigiKey] = macroTargets + [.home]

    /// Which of `keys` are down in a live input sample (triggers count past half travel).
    public static func pressed(in state: GamepadState, among keys: [FlydigiKey]) -> Set<FlydigiKey> {
        Set(keys.filter { key in
            switch key {
            case .lt: state.leftTrigger >= 128
            case .rt: state.rightTrigger >= 128
            default: key.liveButton.map { state.buttons.contains($0) } ?? false
            }
        })
    }

    /// The live-input bit for this key; triggers are read from their analog value instead.
    var liveButton: GamepadButtons? {
        switch self {
        case .a: .a
        case .b: .b
        case .x: .x
        case .y: .y
        case .lb: .leftBumper
        case .rb: .rightBumper
        case .up: .dpadUp
        case .down: .dpadDown
        case .left: .dpadLeft
        case .right: .dpadRight
        case .l3: .leftStick
        case .r3: .rightStick
        case .view: .back
        case .menu: .start
        case .home: .guide
        case .m1: .m1
        case .m2: .m2
        case .m3: .m3
        case .m4: .m4
        case .lm: .leftMacro
        case .rm: .rightMacro
        case .c: .c
        case .z: .z
        case .turbo: .turbo
        case .fn: .fn
        default: nil
        }
    }
}

extension GamepadState {
    /// The state with every remapped button also pressing the button it acts as, the way a game
    /// sees it (the controller's input stream only reports the buttons physically pressed).
    public func applyingRemaps(of profile: Profile) -> GamepadState {
        var s = self
        for key in FlydigiKey.allCases where FlydigiKey.pressed(in: self, among: [key]).contains(key) {
            guard case .button(let target) = profile.mapping(for: key) else { continue }
            switch target {
            case .lt: s.leftTrigger = 255
            case .rt: s.rightTrigger = 255
            default: if let b = target.liveButton { s.buttons.insert(b) }
            }
        }
        return s
    }
}

/// Turns live controller input into macro steps: every press and release of a button a macro can
/// send, timed from the first press.
public struct MacroRecorder: Sendable {
    public private(set) var steps: [Macro.Step] = []
    private var held: Set<FlydigiKey> = []
    private var startedAt: Int?

    private let limit: Int
    public init(limit: Int = Profile.maxMacroSteps) { self.limit = min(Profile.maxMacroSteps, max(0, limit)) }

    public var isFull: Bool { steps.count >= limit || (held.isEmpty && steps.count + 2 > limit) }

    private func timestamp(_ ms: Int) -> Int {
        let elapsed = min(Macro.maxTime, max(0, ms - (startedAt ?? ms)))
        return max(steps.last?.time ?? 0, (elapsed + 5) / 10 * 10)
    }

    /// Feeds one input sample taken `ms` milliseconds into the recording.
    public mutating func add(_ state: GamepadState, at ms: Int) {
        let down = FlydigiKey.pressed(in: state, among: FlydigiKey.macroTargets)
        for key in FlydigiKey.macroTargets where down.contains(key) != held.contains(key) {
            guard !isFull else { return }
            // Reserve room for the matching releases, even on simultaneous presses.
            if down.contains(key), steps.count + held.count + 2 > limit { continue }
            if startedAt == nil { startedAt = ms }
            steps.append(.init(key: key, press: down.contains(key), time: timestamp(ms)))
            if down.contains(key) { held.insert(key) } else { held.remove(key) }
        }
    }

    /// Ends the recording, releasing anything still held so the macro never leaves a button down.
    public mutating func finish(at ms: Int) -> [Macro.Step] {
        for key in FlydigiKey.macroTargets where held.contains(key) {
            steps.append(.init(key: key, press: false, time: timestamp(ms)))
        }
        held = []
        return steps
    }
}
