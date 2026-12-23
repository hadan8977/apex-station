import Foundation

/// One transaction against a single wired controller. A6 commits the *active*
/// working bank including lighting. Never retry it on a lost acknowledgement.
@MainActor public struct MacroTransfer {
    public typealias Request = @MainActor (Data, Duration) async throws -> [UInt8]
    public typealias Read = @MainActor (Int, Flydigi.Command) async throws -> [UInt8]
    private let request: Request
    private let read: Read

    public init(request: @escaping Request, read: @escaping Read) {
        self.request = request
        self.read = read
    }

    private func send(_ frame: Data, timeout: Duration = .seconds(1)) async throws -> [UInt8] {
        try Task.checkCancellation()
        let reply = Flydigi.strip(try await request(frame, timeout))
        guard reply.count >= 5, Flydigi.command(of: reply) == frame[2] else {
            throw MacroError("Missing controller acknowledgement.")
        }
        return reply
    }

    private func identity() async throws -> [UInt8] {
        let reply = try await send(Flydigi.frame(.readUID))
        guard reply.count >= 18, Set(reply[5..<18]).count > 1 else { throw MacroError("Cannot identify this controller.") }
        return Array(reply[5..<18])
    }

    private func check(_ slot: Int, uid: [UInt8], tag: [UInt8]) async throws {
        guard try await identity() == uid else { throw MacroError("Controller changed. Reconnect.") }
        let reply = try await send(Flydigi.readProfileVersions())
        let i = 6 + slot * 2
        guard reply.count >= 14, reply[5] == UInt8(slot), reply[i..<(i + 2)].elementsEqual(tag) else {
            throw MacroError("Active profile or saved version changed. Reload the controller.")
        }
    }

    private func verify(_ profile: Profile, _ lighting: Lighting, uid: [UInt8], tag: [UInt8]) async throws {
        try await check(profile.slot, uid: uid, tag: tag)
        guard try await read(profile.slot, .readProfile) == profile.bytes else {
            throw MacroError("Profile readback mismatch. Reconnect before editing.")
        }
        try await check(profile.slot, uid: uid, tag: tag)
        guard try await read(profile.slot, .readLighting) == lighting.bytes else {
            throw MacroError("Lighting readback mismatch. Reconnect before editing.")
        }
        try await check(profile.slot, uid: uid, tag: tag)
    }

    public func commit(from old: Profile, to edited: Profile, lighting: Lighting,
                       version: UInt16) async throws -> Profile {
        let slot = old.slot
        guard (0..<4).contains(slot), slot == edited.slot, slot == lighting.slot, lighting.bytes.count == 380,
              let info = DeviceInfo(reply: try await send(Flydigi.frame(.getInfo))),
              info.modelName == "Apex 5", info.connection == .wired else {
            throw MacroError("Connect an Apex 5 in PC Wired mode.")
        }
        _ = try old.decodedMacros()
        _ = try edited.decodedMacros()
        let oldTag = Array(old.bytes[225...226])
        let tag = [UInt8(version & 255), UInt8(version >> 8)]
        guard version != .max, tag != oldTag, old != edited else { throw MacroError("No new macro change.") }
        let uid = try await identity()
        var new = edited
        new.bytes.replaceSubrange(225...226, with: tag)
        try await verify(old, lighting, uid: uid, tag: oldTag)
        for frame in Flydigi.writeProfile(from: old, to: new) {
            try await check(slot, uid: uid, tag: oldTag)
            _ = try await send(frame)
        }
        try await check(slot, uid: uid, tag: oldTag)
        _ = try await send(Flydigi.applyProfile(slot))
        try await verify(new, lighting, uid: uid, tag: oldTag)
        do {
            _ = try await send(Flydigi.frame(.saveProfile, tag), timeout: .seconds(10))
            try await verify(new, lighting, uid: uid, tag: tag)
        } catch {
            throw MacroError("Flash save unconfirmed. Reconnect and check the profile before retrying.")
        }
        return new
    }
}
