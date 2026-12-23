import ApexKit
import Foundation

extension SettingsChannel {
    @MainActor var macroTransfer: MacroTransfer {
        MacroTransfer(request: { frame, timeout in
            try await self.request(frame, timeout: timeout)
        }, read: { slot, command in
            let box = AssemblerBox(command: command)
            let frame = command == .readProfile ? Flydigi.readProfile(slot) : Flydigi.readLighting(slot)
            try await self.collect(frame) { box.add($0) }
            guard let result = box.result, result.slot == slot else { throw MacroError("Unexpected profile slot.") }
            return result.bytes
        })
    }
}
/// Collects a profile's chunks as they arrive on the channel's thread.
final class AssemblerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var assembler: ProfileAssembler
    init(command: Flydigi.Command = .readProfile) { assembler = ProfileAssembler(command: command) }
    private(set) var result: (slot: Int, bytes: [UInt8])?

    /// Returns true once the whole profile has arrived.
    func add(_ reply: [UInt8]) -> Bool {
        lock.withLock {
            if let r = assembler.add(reply) { result = r }
            return result != nil
        }
    }
}
