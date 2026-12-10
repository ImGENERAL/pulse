import Foundation

/// WHOOP strap wire protocol. Gen4 = WHOOP 4.0, Gen5 = WHOOP 5.0 / MG.
/// Frame layouts, UUIDs, command numbers and record offsets follow the protocol notes
/// of the open-source Goose project (github.com/tigercraft4/goose, docs/architecture).
enum Gen: String { case g4, g5 }

struct StrapRecord {
    let ts: UInt32
    let hr: Int?
    let rr: [Int]
    let temp: Double?
    let gravity: (Float, Float, Float)?
    var steps: Int? = nil      // cumulative step counter (WHOOP 5)
    var act: Int? = nil        // 0 still, 1 walk, 2 run (WHOOP 5)
    var dyn: Float? = nil      // gravity-removed acceleration, g (WHOOP 5)
    var band: Int? = nil       // strap's own state: 0 wake, 1 still, 2 sleep, 3 up (WHOOP 5)
}

enum WhoopProtocol {
    static let g4Service = "61080001-8d6d-82b8-614a-1c8cb0f8dcc6"
    static let g5Service = "fd4b0001-cce1-4033-93ce-002d5875f58a"
    static let cmdGetDataRange: UInt8 = 34
    static let cmdSendHistory: UInt8 = 22
    static let cmdHistoryResult: UInt8 = 23
    static let cmdGetHello: UInt8 = 145
    static let cmdHRBroadcast: UInt8 = 14
    static let cmdEnableOptical: UInt8 = 107
    static let cmdToggleOptical: UInt8 = 108

    /// Static hello frame captured from the official app (Gen5).
    static let hello5: [UInt8] = [0xaa, 0x01, 0x08, 0x00, 0x00, 0x01, 0xe6, 0x71, 0x23, 0x01, 0x91, 0x01, 0x36, 0x3e, 0x5c, 0x8d]

    static func charUUID(_ gen: Gen, _ n: Int) -> String {
        gen == .g4 ? "6108000\(n)-8d6d-82b8-614a-1c8cb0f8dcc6" : "fd4b000\(n)-cce1-4033-93ce-002d5875f58a"
    }

    private static let crcTable: [UInt32] = (0..<256).map { n -> UInt32 in
        var c = UInt32(n)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xedb8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func crc32(_ b: [UInt8]) -> UInt32 {
        var c: UInt32 = 0xffff_ffff
        for x in b { c = crcTable[Int((c ^ UInt32(x)) & 0xff)] ^ (c >> 8) }
        return c ^ 0xffff_ffff
    }

    static func crc8(_ b: [UInt8]) -> UInt8 {
        var c: UInt8 = 0
        for x in b {
            c ^= x
            for _ in 0..<8 { c = (c & 0x80) != 0 ? (c << 1) ^ 0x07 : (c << 1) }
        }
        return c
    }

    static func crc16Modbus(_ b: [UInt8]) -> UInt16 {
        var c: UInt16 = 0xffff
        for x in b {
            c ^= UInt16(x)
            for _ in 0..<8 { c = (c & 1) != 0 ? (c >> 1) ^ 0xa001 : (c >> 1) }
        }
        return c
    }

    static func le32(_ v: UInt32) -> [UInt8] {
        [UInt8(v & 0xff), UInt8((v >> 8) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 24) & 0xff)]
    }

    static func frame(_ gen: Gen, payload: [UInt8]) -> [UInt8] {
        if gen == .g4 {
            let p = payload
            let len = p.count + 4
            let lb: [UInt8] = [UInt8(len & 0xff), UInt8((len >> 8) & 0xff)]
            var out: [UInt8] = [0xaa, lb[0], lb[1], crc8(lb)]
            out.append(contentsOf: p)
            out.append(contentsOf: le32(crc32(p)))
            return out
        }
        var p = payload
        while p.count % 4 != 0 { p.append(0) }
        let len = p.count + 4
        let head: [UInt8] = [0xaa, 0x01, UInt8(len & 0xff), UInt8((len >> 8) & 0xff), 0x00, 0x01]
        let hc = crc16Modbus(head)
        var out: [UInt8] = head
        out.append(UInt8(hc & 0xff))
        out.append(UInt8(hc >> 8))
        out.append(contentsOf: p)
        out.append(contentsOf: le32(crc32(p)))
        return out
    }

    static func command(_ gen: Gen, seq: UInt8, cmd: UInt8, data: [UInt8] = []) -> [UInt8] {
        frame(gen, payload: [UInt8]([0x23, seq, cmd]) + data)
    }

    static func hello(_ gen: Gen) -> [UInt8] {
        gen == .g5 ? hello5 : command(.g4, seq: 0x23, cmd: cmdGetHello, data: [0x01])
    }

    static func pagePayload(_ seq: UInt32) -> [UInt8] {
        var out: [UInt8] = [0x01]
        out.append(contentsOf: le32(seq))
        out.append(contentsOf: [0x10, 0, 0, 0])
        return out
    }

    static func u16(_ b: [UInt8], _ o: Int) -> Int { Int(b[o]) | (Int(b[o + 1]) << 8) }
    static func u32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
    }
    static func f32(_ b: [UInt8], _ o: Int) -> Float { Float(bitPattern: u32(b, o)) }

    /// Split a byte stream into frames. Returns payloads (with CRC check) and leftover bytes.
    static func splitFrames(_ gen: Gen, _ buf: [UInt8]) -> (frames: [(payload: [UInt8], ok: Bool)], rest: [UInt8]) {
        var out: [(payload: [UInt8], ok: Bool)] = []
        var i = 0
        let hl = gen == .g4 ? 4 : 8
        let n = buf.count
        while true {
            while i < n && buf[i] != 0xaa { i += 1 }
            if i + hl > n { break }
            let len = gen == .g4 ? u16(buf, i + 1) : u16(buf, i + 2)
            if len < 4 || len > 4096 { i += 1; continue }
            let total = len + hl
            if i + total > n { break }
            let payload = Array(buf[(i + hl)..<(i + total - 4)])
            let ok = crc32(payload) == u32(buf, i + total - 4)
            out.append((payload, ok))
            i += total
        }
        return (out, Array(buf[min(i, n)..<n]))
    }

    /// Decode a historical data packet (type 0x2F).
    static func decodeRecord(_ p: [UInt8], gen: Gen = .g4, now: TimeInterval = Date().timeIntervalSince1970) -> StrapRecord? {
        guard p.count >= 18, p[0] == 0x2f else { return nil }
        let k = p[1]
        let ts = u32(p, 7)
        guard Double(ts) > 1_500_000_000, Double(ts) < now + 2 * 86400 else { return nil }
        if gen == .g5 {
            // WHOOP 5.0 / MG layout 18 (offsets from the payload start, frame offset minus 8).
            // Verified on a real strap: HR 14, R-R count 15, R-R ticks (1/1024 s) from 16,
            // gravity floats 37/41/45, skin temperature u16 at 65 in 0.01 °C.
            guard k == 18, p.count >= 67 else { return nil }
            var h: Int? = Int(p[14])
            let c = min(4, Int(p[15]))
            var r5 = (0..<c).map { (u16(p, 16 + 2 * $0) * 1000 + 512) / 1024 }.filter { $0 > 300 && $0 < 2000 }
            if let x = h, !(25...230).contains(x) { h = nil; r5 = [] }
            var g5: (Float, Float, Float)? = (f32(p, 37), f32(p, 41), f32(p, 45))
            if let g = g5, !(g.0.isFinite && g.1.isFinite && g.2.isFinite) || abs(g.0) > 4 || abs(g.1) > 4 || abs(g.2) > 4 { g5 = nil }
            let t = Double(u16(p, 65)) / 100
            let t5: Double? = (25...42).contains(t) ? t : nil
            if h == nil && g5 == nil { return nil }
            var rec = StrapRecord(ts: ts, hr: h, rr: r5, temp: t5, gravity: g5)
            if p.count > 56 { rec.steps = u16(p, 49); rec.act = p[55] <= 2 ? Int(p[55]) : nil }
            let dy = f32(p, 33); if dy.isFinite && dy >= 0 && dy < 16 { rec.dyn = dy }
            if p.count > 73 { rec.band = Int((p[73] >> 4) & 3) }
            return rec
        }
        let d = Array(p[3...])
        var hr: Int?
        var rr: [Int] = []
        var temp: Double?
        var grav: (Float, Float, Float)?

        func rrs(_ countOff: Int, _ base: Int) -> [Int] {
            let c = min(4, Int(d[countOff]))
            return (0..<c).map { u16(d, base + 2 * $0) }.filter { $0 > 0 }
        }

        switch k {
        case 24 where d.count >= 24:
            hr = Int(d[14]); rr = rrs(15, 16)
            if d.count >= 45 { grav = (f32(d, 33), f32(d, 37), f32(d, 41)) }
            if d.count >= 67 && d[48] != 0 { temp = Double(u16(d, 65) - 930) / 30 + 33 }
        case 18 where d.count >= 32:
            hr = Int(d[27]); rr = rrs(23, 24)
            if d.count >= 57 { grav = (f32(d, 45), f32(d, 49), f32(d, 53)) }
            if d.count >= 64 { temp = Double(u16(d, 62) - 930) / 30 + 33 }
        case 9, 12:
            guard p.count > 17 else { return nil }
            hr = Int(p[17])
        case 7:
            guard p.count > 27 else { return nil }
            hr = Int(p[27])
        default:
            return nil
        }
        if let h = hr, !(25...230).contains(h) { hr = nil }
        if let t = temp, !(25...40).contains(t) { temp = nil }
        if let g = grav, !(g.0.isFinite && g.1.isFinite && g.2.isFinite) || abs(g.0) > 40 || abs(g.1) > 40 || abs(g.2) > 40 { grav = nil }
        rr = rr.filter { $0 > 300 && $0 < 2000 }
        if hr == nil && rr.isEmpty && grav == nil { return nil }
        return StrapRecord(ts: ts, hr: hr, rr: rr, temp: temp, gravity: grav)
    }
}
