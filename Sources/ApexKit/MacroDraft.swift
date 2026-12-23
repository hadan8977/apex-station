import Foundation

/// Delays travel with rows during moves. Keep text while typing so a blank
/// or out-of-range value can never silently save the previous number.
public struct MacroDraft: Equatable, Sendable {
    public struct Row: Identifiable, Equatable, Sendable {
        public let id = UUID()
        public var key: FlydigiKey
        public var press: Bool
        public var delay: String
    }

    public var rows: [Row] = []
    public var mode: Macro.Mode
    public var gap: String

    public init(_ macro: Macro?) {
        mode = macro?.mode ?? .once
        gap = String(macro?.interval ?? Macro.defaultInterval)
        var previous = 0
        for step in macro?.steps ?? [] {
            let (delay, overflow) = step.time.subtractingReportingOverflow(previous)
            rows.append(Row(key: step.key, press: step.press, delay: overflow ? "" : String(delay)))
            previous = step.time
        }
    }

    public mutating func append(_ key: FlydigiKey, press: Bool) {
        rows.append(Row(key: key, press: press, delay: rows.isEmpty ? "0" : "50"))
    }

    public mutating func move(_ id: UUID, by direction: Int) {
        guard let i = rows.firstIndex(where: { $0.id == id }), direction == 1 || direction == -1,
              rows.indices.contains(i + direction) else { return }
        rows.swapAt(i, i + direction)
    }

    public func build(for key: FlydigiKey) throws -> Macro {
        var time = 0
        var steps: [Macro.Step] = []
        for (index, row) in rows.enumerated() {
            guard let ms = Int(row.delay), ms >= 0, ms % 10 == 0, ms <= Macro.maxTime - time else {
                throw MacroError("Step \(index + 1) needs a delay in 10 ms increments. Maximum total 655350 ms.")
            }
            time += ms
            steps.append(.init(key: row.key, press: row.press, time: time))
        }
        let macro = Macro(key: key, mode: mode, steps: steps, interval: Int(gap) ?? -1)
        try macro.validate()
        return macro
    }
}
