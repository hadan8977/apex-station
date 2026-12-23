import Foundation
import Testing
@testable import ApexKit

private func fixture(_ name: String) -> [UInt8] {
    Array(try! Data(contentsOf: Bundle.module.url(forResource: "Fixtures/apex5-" + name + "0", withExtension: "bin")!))
}
private let base = Profile(slot: 0, bytes: fixture("profile"))!
private let light = Lighting(slot: 0, bytes: fixture("lighting"))!
private let m3 = Macro(key: .m3, mode: .once, steps: [.init(key: .a, press: true, time: 0), .init(key: .a, press: false, time: 80)], interval: 200)
private let m4 = Macro(key: .m4, mode: .whileHeld, steps: [.init(key: .b, press: true, time: 0), .init(key: .b, press: false, time: 80)], interval: 200)

@Suite struct MacroTests {
    @Test func independentPaddles() throws {
        var p = try base.editingMacro(on: .m3, with: m3).editingMacro(on: .m4, with: m4)
        #expect(p.bytes[73] == 32 && p.bytes[76] == 32)
        #expect(Array(p.bytes[230..<260]) == [2,0,3,0,0,0,20,2,0,1,0,0,4,1,8,0,4,0,21,2,0,2,0,0,5,1,8,0,5,0])
        var changed = m3
        changed.mode = .toggle
        changed.interval = 2540
        p = try p.editingMacro(on: .m3, with: changed)
        #expect(p.macros == [changed, m4])
        p = try p.editingMacro(on: .m3, with: nil)
        #expect(p.macros == [m4])
        #expect(p.mapping(for: .m3) == .standard && p.mapping(for: .m4) == .macro)
        #expect(Array(p.bytes[820...821]) == [20,255])
        for i in base.bytes.indices where !(73...78).contains(i) && !(230..<768).contains(i) && !(820..<825).contains(i) {
            #expect(p.bytes[i] == base.bytes[i])
        }
    }

    @Test func draftAndTiming() throws {
        var d = MacroDraft(nil)
        d.append(.a, press: true)
        d.append(.a, press: false)
        d.rows[1].delay = "655350"
        let macro = try d.build(for: .m3)
        #expect(try base.editingMacro(on: .m3, with: macro).macros == [macro])
        for value in ["", "-10", "9", "655360", "9223372036854775807"] {
            d.rows[1].delay = value
            #expect(throws: MacroError.self) { try d.build(for: .m3) }
        }
        d.rows[1].delay = "50"
        d.move(d.rows[0].id, by: 1)
        #expect(throws: MacroError.self) { try d.build(for: .m3) }
        d.rows.removeFirst()
        #expect(throws: MacroError.self) { try d.build(for: .m3) }
    }

    @Test func sharedBudget() throws {
        var p = base
        var large = m3
        large.steps = (0..<126).map { .init(key: .a, press: $0 % 2 == 0, time: $0 * 10) }
        try p.setMacros([large,m4])
        let full = p
        large.steps += [.init(key: .a, press: true, time: 1260), .init(key: .a, press: false, time: 1270)]
        #expect(throws: MacroError.self) { try p.setMacros([large,m4]) }
        #expect(throws: MacroError.self) { try p.setMacros([m3,m3]) }
        #expect(p == full)
    }

    @Test(arguments: [0, 230, 231, 232, 236, 237, 239, 242, 243])
    func malformed(index: Int) throws {
        var p = try base.editingMacro(on: .m3, with: m3).editingMacro(on: .m4, with: m4)
        p.bytes[index] = 253
        #expect(throws: MacroError.self) { try p.setMacros([]) }
    }

    @Test func reservesReleases() {
        var recorder = MacroRecorder(limit: 4)
        var state = GamepadState()
        state.buttons = [.a,.x,.y]
        recorder.add(state, at: 50)
        let steps = recorder.finish(at: 86)
        #expect(steps.map(\.time) == [0,0,40,40])
        #expect(steps.map(\.press) == [true,true,false,false])
    }

    @Test func refusesMixedPackets() {
        var a = ProfileAssembler()
        for slot in [0,1,0] {
            let f: [UInt8] = [90,165,163,2,UInt8(slot),UInt8(slot)] + Array(repeating: 0, count: 20)
            #expect(a.add(f) == nil)
        }
    }

    @MainActor @Test(arguments: ["ok","bank","uid","lighting","stage","ack","flash","readback"])
    func transaction(fault: String) async throws {
        let edited = try base.editingMacro(on: .m3, with: m3)
        var profile = base.bytes
        var tag = Array(profile[225...226])
        var first = 0, saves = 0, writes = 0
        var applied = false
        let transfer = MacroTransfer(request: { frame, _ in
            var r = [UInt8](repeating: 0, count: 31)
            r[0] = 90; r[1] = 165; r[2] = frame[2]
            switch frame[2] {
            case 1: r[5] = 128; r[6] = 1
            case 4: r[5] = fault == "uid" && writes > 0 ? 2 : 1
            case 161:
                r[5] = fault == "bank" ? 1 : 0
                r.replaceSubrange(6...7, with: tag)
            case 164: first = Int(frame[5])
            case 165:
                writes += 1
                let offset = (first + Int(frame[4])) * 20
                profile.replaceSubrange(offset..<(offset + 20), with: frame[5..<25])
                if fault == "ack" { r[2] = 0 }
            case 162: applied = true
            case 166:
                #expect(applied)
                saves += 1
                if fault == "flash" { throw MacroError("timeout") }
                tag = Array(frame[4...5])
            default: Issue.record("Unexpected command")
            }
            return r
        }, read: { _, command in
            if command == .readLighting { return fault == "lighting" ? [] : light.bytes }
            if (fault == "stage" && applied) || (fault == "readback" && saves > 0) { return [] }
            return profile
        })
        do {
            let result = try await transfer.commit(from: base, to: edited, lighting: light, version: 0x6839)
            #expect(fault == "ok")
            #expect(result.macros == [m3])
        } catch { #expect(fault != "ok") }
        #expect(saves == (["ok","flash","readback"].contains(fault) ? 1 : 0))
    }
}
