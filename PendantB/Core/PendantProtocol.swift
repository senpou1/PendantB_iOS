import Foundation

struct PendantLine {
    var row: Int
    var text: String
    var enc: String
    var ok: Bool
    var attr: UInt8
    var attrHex: String
    var textHex: String
}

struct PendantBatch {
    var lines: [PendantLine] = []
    var sync: Bool = false
    var rest: [UInt8] = []
}

/// B 型遥控器协议核心（与安卓端 PendantProtocol.java 一一对应）
/// 发送：02 + 48 字符 ASCII（002DKY + 12×0 + 4 位键码 + 000 + B + 22×0）+ 03 + XOR
/// 接收：34 字节行帧 / 29 字节设备号帧 / 5 字节帧头 / 5 字节轮结束
final class PendantProtocol {

    static let cols = 20
    private static let lenDS = 34
    private static let lenDev = 29
    private static let lenEnd = 5
    private static let lenHdr = 5

    private static var preferEnc = "auto"
    private static var lastEnc: String? = nil

    static func setPreferEnc(_ e: String) {
        preferEnc = (e.isEmpty ? "auto" : e)
        lastEnc = nil
    }

    static func getPreferEnc() -> String { return preferEnc }

    static let gbkEncoding: String.Encoding = {
        let cf = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        return String.Encoding(rawValue: cf)
    }()

    // MARK: - 基础

    static func xor(_ b: [UInt8], _ from: Int, _ toInclusive: Int) -> UInt8 {
        guard from >= 0, from <= toInclusive, toInclusive < b.count else { return 0 }
        var v: UInt8 = 0
        var i = from
        while i <= toInclusive { v ^= b[i]; i += 1 }
        return v
    }

    static func buildKey(_ key4: String) -> [UInt8] {
        var chars = Array(key4.uppercased())
        while chars.count < 4 { chars.append("0") }
        if chars.count > 4 { chars = Array(chars[0..<4]) }

        var body = Array("002DKY".utf8)
        body.append(contentsOf: [UInt8](repeating: 0x30, count: 12))
        for c in chars {
            let v = c.unicodeScalars.first!.value
            body.append((v >= 0x20 && v < 0x7F) ? UInt8(v) : 0x30)
        }
        body.append(contentsOf: [0x30, 0x30, 0x30])
        body.append(0x42)
        body.append(contentsOf: [UInt8](repeating: 0x30, count: 22))

        var frame: [UInt8] = [0x02]
        frame.append(contentsOf: body)
        frame.append(0x03)
        frame.append(xor(frame, 1, 49))
        return frame
    }

    private static func indexOf(_ b: [UInt8], _ v: UInt8, _ from: Int) -> Int? {
        var i = from
        while i < b.count {
            if b[i] == v { return i }
            i += 1
        }
        return nil
    }

    // MARK: - 切帧

    static func extract(_ chunk: [UInt8]) -> PendantBatch {
        var out = PendantBatch()
        let n = chunk.count
        var i = 0

        while i < n {
            guard let s = indexOf(chunk, 0x02, i) else {
                out.rest = []
                return out
            }
            if s + 2 > n {
                out.rest = Array(chunk[s..<n])
                return out
            }
            let b1 = chunk[s + 1]

            if b1 == 0xFF {
                if s + lenEnd > n {
                    out.rest = Array(chunk[s..<n])
                    return out
                }
                if chunk[s + 2] == 0xFF {
                    out.sync = true
                    i = s + lenEnd
                    continue
                }
                i = s + 1
                continue
            }

            if b1 == 0x00 && s + lenHdr <= n
                && chunk[s + 2] == 0x1E && chunk[s + 3] == 0x44 && chunk[s + 4] == 0x53 {
                if s + lenHdr + 1 >= n {
                    out.rest = Array(chunk[s..<n])
                    return out
                }
                let row = Int(chunk[s + lenHdr])
                if row >= 0x01 && row <= 0x0B && chunk[s + lenHdr + 1] == 0x01 {
                    if s + lenDS > n {
                        out.rest = Array(chunk[s..<n])
                        return out
                    }
                    let cand = Array(chunk[s..<(s + lenDS)])
                    let sumOk = xor(cand, 1, lenDS - 2) == cand[lenDS - 1]
                    if !sumOk && cand[5] == 0x02 && cand[6] == 0x01 && cand[7] == 0x0F {
                        i = s + lenHdr
                        continue
                    }
                    if let ln = decodeDS(cand, sumOk) {
                        out.lines.append(ln)
                        i = s + lenDS
                    } else {
                        i = s + 1
                    }
                    continue
                }
                i = s + lenHdr
                continue
            }

            if b1 == 0x00 {
                i = s + 1
                continue
            }

            if b1 == 0x01 {
                if s + lenDev > n {
                    out.rest = Array(chunk[s..<n])
                    return out
                }
                if chunk[s + 2] == 0x0F && chunk[s + 3] == 0xFF && chunk[s + 6] == 0x14 {
                    let f = Array(chunk[s..<(s + lenDev)])
                    if let ln = decodeDev(f) {
                        out.lines.append(ln)
                        i = s + lenDev
                    } else {
                        i = s + 1
                    }
                    continue
                }
                i = s + 1
                continue
            }

            i = s + 1
        }

        out.rest = []
        return out
    }

    private static func decodeDS(_ f: [UInt8], _ sumOk: Bool) -> PendantLine? {
        guard f.count == lenDS, f[0] == 0x02, f[6] == 0x01, f[11] == 0x14, f[32] == 0x03 else { return nil }
        let row = Int(f[5])
        guard row >= 1, row <= 0x0B else { return nil }
        let attrHex = String(format: "%02X %02X %02X %02X", Int(f[7]), Int(f[8]), Int(f[9]), Int(f[10]))
        let dec = decodeField(Array(f[12..<32]))
        return PendantLine(row: row,
                           text: padByCols(stripControls(dec.0), cols),
                           enc: dec.1,
                           ok: sumOk,
                           attr: f[7],
                           attrHex: attrHex,
                           textHex: hexOf(Array(f[12..<32])))
    }

    private static func decodeDev(_ f: [UInt8]) -> PendantLine? {
        guard f.count == lenDev, f[0] == 0x02, f[6] == 0x14, f[27] == 0x03 else { return nil }
        let attrHex = String(format: "%02X %02X %02X %02X", Int(f[2]), Int(f[3]), Int(f[4]), Int(f[5]))
        let dec = decodeField(Array(f[7..<27]))
        return PendantLine(row: 0,
                           text: padByCols(stripControls(dec.0), cols),
                           enc: dec.1,
                           ok: true,
                           attr: f[2],
                           attrHex: attrHex,
                           textHex: hexOf(Array(f[7..<27])))
    }

    /// 字节数组 → "0F FF FF 00" 形式的 HEX，反底诊断用
    static func hexOf(_ b: [UInt8]) -> String {
        guard !b.isEmpty else { return "" }
        return b.map { String(format: "%02X", Int($0)) }.joined(separator: " ")
    }

    // MARK: - 文本

    private static func stripControls(_ s: String) -> String {
        var out = ""
        for sc in s.unicodeScalars {
            if sc.value < 0x20 || sc.value == 0x7F {
                out.append(" ")
            } else {
                out.unicodeScalars.append(sc)
            }
        }
        return out
    }

    private static func wideChar(_ c: Character) -> Bool {
        guard let sc = c.unicodeScalars.first, c.unicodeScalars.count == 1 else { return false }
        let v = sc.value
        if v >= 0x1100 && v <= 0x115F { return true }
        if v >= 0x25A0 && v <= 0x25FF { return true }
        if v >= 0x2E80 && v <= 0xA4CF { return true }
        if v >= 0xAC00 && v <= 0xD7A3 { return true }
        if v >= 0xF900 && v <= 0xFAFF { return true }
        if v >= 0xFE10 && v <= 0xFE19 { return true }
        if v >= 0xFE30 && v <= 0xFE6F { return true }
        if v >= 0xFF01 && v <= 0xFF60 { return true }
        if v >= 0xFFE0 && v <= 0xFFE6 { return true }
        if v == 0x00D7 || v == 0x00F7 || v == 0x00B0 || v == 0x00B1 || v == 0x00A7 || v == 0x00A5 { return true }
        return false
    }

    private static func padByCols(_ s: String, _ cols: Int) -> String {
        var out = ""
        var col = 0
        for c in s {
            let w = wideChar(c) ? 2 : 1
            if col + w > cols { break }
            out.append(c)
            col += w
        }
        while col < cols {
            out.append(" ")
            col += 1
        }
        return out
    }

    private static func decodeField(_ f: [UInt8]) -> (String, String) {
        var pureAscii = true
        for b in f {
            if b < 0x20 || b > 0x7E {
                pureAscii = false
                break
            }
        }
        if pureAscii {
            lastEnc = "ascii"
            return (String(bytes: f, encoding: .ascii) ?? "", "ascii")
        }

        if preferEnc != "auto" {
            let cs: String.Encoding
            switch preferEnc {
            case "gbk": cs = gbkEncoding
            case "utf-8": cs = .utf8
            default: cs = .shiftJIS
            }
            return (textOf(f, cs), preferEnc)
        }

        let nonAscii = countNonAscii(f)
        var sSjis = scoreSjis(f)
        var sGbk = scoreGbk(f)
        let sUtf = scoreUtf8(f)
        let gbkLvl1 = countGbkLevel1(f)
        let sjisKan = countSjisKanji(f)
        let halfKana = countHalfKana((String(bytes: f, encoding: .shiftJIS) ?? ""))
        if gbkLvl1 >= 2 && sjisKan >= 1 && halfKana < 3 {
            sGbk += 2.5 * Double(min(sjisKan, 4))
        }
        if lastEnc == "shift_jis" {
            sSjis += 0.6 * Double(nonAscii)
        } else if lastEnc == "gbk" {
            sGbk += 0.6 * Double(nonAscii)
        }

        var enc = "shift_jis"
        var best = sSjis
        if sGbk > best { best = sGbk; enc = "gbk" }
        if sUtf > best { enc = "utf-8" }

        let cs: String.Encoding = (enc == "gbk") ? gbkEncoding : (enc == "utf-8" ? .utf8 : .shiftJIS)
        lastEnc = enc
        return (textOf(f, cs), enc)
    }

    private static func textOf(_ f: [UInt8], _ cs: String.Encoding) -> String {
        if cs == .utf8 { return String(bytes: f, encoding: .utf8) ?? "" }
        let sjisLine = (cs == .shiftJIS)
        var out = ""
        var i = 0
        while i < f.count {
            let b = f[i]
            if b < 0x80 {
                var j = i
                while j < f.count && f[j] < 0x80 { j += 1 }
                out += (String(bytes: Array(f[i..<j]), encoding: .ascii) ?? "")
                i = j
                continue
            }
            if i + 1 < f.count {
                let t = f[i + 1]
                if sjisPairAt(f, i) {
                    out += (String(bytes: Array(f[i..<(i + 2)]), encoding: .shiftJIS) ?? "")
                    i += 2
                    continue
                }
                if b >= 0xB0 && b <= 0xD7 && t >= 0xA1 && t <= 0xFE {
                    out += (String(bytes: Array(f[i..<(i + 2)]), encoding: gbkEncoding) ?? "")
                    i += 2
                    continue
                }
                if b >= 0xA1 && b <= 0xAF && t >= 0xA1 && t <= 0xFE {
                    out += (String(bytes: Array(f[i..<(i + 2)]), encoding: gbkEncoding) ?? "")
                    i += 2
                    continue
                }
                if sjisKanjiAt(f, i) {
                    out += (String(bytes: Array(f[i..<(i + 2)]), encoding: .shiftJIS) ?? "")
                    i += 2
                    continue
                }
                if b >= 0xD8 && b <= 0xF7 && t >= 0xA1 && t <= 0xFE {
                    out += (String(bytes: Array(f[i..<(i + 2)]), encoding: gbkEncoding) ?? "")
                    i += 2
                    continue
                }
                if isSjisLead(b) && t >= 0x40 && t <= 0xFC && t != 0x7F {
                    out += (String(bytes: Array(f[i..<(i + 2)]), encoding: .shiftJIS) ?? "")
                    i += 2
                    continue
                }
            }
            let single: String.Encoding = sjisLine ? .shiftJIS : (cs == gbkEncoding ? gbkEncoding : .shiftJIS)
            out += (String(bytes: [f[i]], encoding: single) ?? "")
            i += 1
        }
        return out
    }

    private static func isSjisLead(_ b: UInt8) -> Bool {
        return (b >= 0x81 && b <= 0x9F) || (b >= 0xE0 && b <= 0xFC)
    }

    private static func sjisPairAt(_ f: [UInt8], _ i: Int) -> Bool {
        if i + 1 >= f.count { return false }
        let b = f[i], t = f[i + 1]
        if b < 0x81 || b > 0x83 { return false }
        return t >= 0x40 && t <= 0xFC && t != 0x7F
    }

    private static func sjisKanjiAt(_ f: [UInt8], _ i: Int) -> Bool {
        if i + 1 >= f.count { return false }
        let b = f[i], t = f[i + 1]
        if b < 0x88 || b > 0xEA { return false }
        if b > 0x9F && b < 0xE0 { return false }
        if !(t >= 0x40 && t <= 0xFC && t != 0x7F) { return false }
        let sj = (b <= 0x9F) ? 2.0 : 1.6
        let gb: Double
        if b >= 0xB0 && b <= 0xD7 && t >= 0xA1 {
            gb = 3.0
        } else if b >= 0xD8 && b <= 0xF7 && t >= 0xA1 {
            gb = 1.5
        } else {
            gb = 0.5
        }
        return sj > gb + 0.4
    }

    private static func countNonAscii(_ f: [UInt8]) -> Int {
        var n = 0
        for b in f where b >= 0x80 { n += 1 }
        return n
    }

    private static func countGbkLevel1(_ f: [UInt8]) -> Int {
        var n = 0
        var i = 0
        while i + 1 < f.count {
            let b = f[i], t = f[i + 1]
            if b >= 0xB0 && b <= 0xD7 && t >= 0xA1 && t <= 0xFE {
                n += 1
                i += 2
                continue
            }
            i += 1
        }
        return n
    }

    private static func countSjisKanji(_ f: [UInt8]) -> Int {
        var n = 0
        var i = 0
        while i < f.count {
            if sjisKanjiAt(f, i) {
                n += 1
                i += 2
            } else {
                i += 1
            }
        }
        return n
    }

    private static func countHalfKana(_ s: String) -> Int {
        var n = 0
        for sc in s.unicodeScalars where sc.value >= 0xFF61 && sc.value <= 0xFF9F { n += 1 }
        return n
    }

    private static func scoreSjis(_ f: [UInt8]) -> Double {
        var s = 0.0
        var i = 0
        while i < f.count {
            let b = f[i]
            if b < 0x80 { i += 1; continue }
            if b >= 0xA1 && b <= 0xDF { s += 1; i += 1; continue }
            if (b >= 0x81 && b <= 0x9F) || (b >= 0xE0 && b <= 0xEF) {
                let t: Int = (i + 1 < f.count) ? Int(f[i + 1]) : -1
                if !(t >= 0x40 && t <= 0xFC && t != 0x7F) {
                    s -= 2
                    i += 1
                    continue
                }
                if b == 0x82 || b == 0x83 {
                    s += 4
                } else if b >= 0x88 && b <= 0x9F {
                    s += 2
                } else if b >= 0xE0 {
                    s += 2
                } else {
                    s += 1
                }
                i += 2
                continue
            }
            i += 1
        }
        return s
    }

    private static func scoreGbk(_ f: [UInt8]) -> Double {
        var s = 0.0
        var i = 0
        while i < f.count {
            let b = f[i]
            if b < 0x80 { i += 1; continue }
            if b >= 0x81 && b <= 0xFE && i + 1 < f.count {
                let t = f[i + 1]
                if t >= 0x40 && t <= 0xFE && t != 0x7F {
                    if b >= 0xB0 && b <= 0xD7 && t >= 0xA1 {
                        s += 3
                    } else if b >= 0xD8 && b <= 0xF7 && t >= 0xA1 {
                        s += 1.5
                    } else {
                        s += 0.5
                    }
                    i += 2
                    continue
                }
            }
            i += 1
        }
        return s
    }

    private static func scoreUtf8(_ f: [UInt8]) -> Double {
        guard let t = String(bytes: f, encoding: .utf8), !t.contains("\u{FFFD}") else { return 0 }
        var s = 0.0
        for sc in t.unicodeScalars where sc.value > 0x7F { s += 3 }
        return s
    }
}
