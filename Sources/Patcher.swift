import Foundation

typealias Bytes = [UInt8]

func hex(_ s: String) -> Bytes {
    let c = Array(s)
    return stride(from: 0, to: c.count, by: 2).map { UInt8(String(c[$0...$0+1]), radix: 16)! }
}
func u32(_ b: Bytes, _ o: Int) -> Int { (0..<4).reduce(0) { $0 << 8 | Int(b[o + $1]) } }
func u64(_ b: Bytes, _ o: Int) -> Int { u32(b, o) << 32 | u32(b, o + 4) }
func be(_ v: Int, _ n: Int = 4) -> Bytes { (0..<n).map { UInt8(truncatingIfNeeded: v >> (8 * (n - 1 - $0))) } }
func put(_ b: inout Bytes, _ o: Int, _ v: Int) { b.replaceSubrange(o..<o+4, with: be(v)) }

final class Box {
    let kind: String
    var body: Bytes = []
    var kids: [Box] = []
    var pos = 0, size = 0
    static let containers: Set<String> = ["moov", "trak", "mdia", "minf", "stbl", "edts"]
    init(_ kind: String) { self.kind = kind }

    static func parse(_ d: Bytes) throws -> [Box] {
        var pos = 0, out: [Box] = []
        while pos + 8 <= d.count {
            var size = u32(d, pos), head = 8
            let box = Box(String(bytes: d[pos+4..<pos+8], encoding: .isoLatin1)!)
            if size == 1 { size = u64(d, pos + 8); head = 16 }
            else if size == 0 { size = d.count - pos }
            if size < head || pos + size > d.count { throw ToolError("Damaged file") }
            let body = Bytes(d[pos+head..<pos+size])
            if containers.contains(box.kind) { box.kids = try parse(body) } else { box.body = body }
            box.pos = pos; box.size = size
            out.append(box)
            pos += size
        }
        return out
    }
    func build() -> Bytes {
        let b = Box.containers.contains(kind) ? kids.flatMap { $0.build() } : body
        return be(b.count + 8) + Array(kind.utf8) + b
    }
    func find(_ path: String...) -> Box? {
        var box: Box? = self
        for name in path { box = box?.kids.first { $0.kind == name } }
        return box
    }
    func need(_ path: String...) throws -> Box {
        var box = self
        for name in path {
            guard let next = box.find(name) else { throw ToolError("ناقص: \(name)") }
            box = next
        }
        return box
    }
}

func table(_ b: Bytes, _ start: Int, _ width: Int) -> [[Int]] {
    (0..<u32(b, start - 4)).map { i in (0..<width).map { u32(b, start + 4 * (width * i + $0)) } }
}
func packTable(_ head: Bytes, _ rows: [[Int]]) -> Bytes {
    head + be(rows.count) + rows.flatMap { $0.flatMap { be($0) } }
}

enum Patcher {
    static let altEntry = hex("000000716d703461000000000000000100000000000000000002001000000000bb8000000000003965736473000000000380808028000200048080801a401500000000029374000293740580808008118004c0400020000680808001020000001462747274000000000002937400029374")
    static let silence = hex("211004608c1c")
    static let extra = 17, lastDelta = 992

    static func patch(_ src: URL, to dst: URL) throws {
        let data = Bytes(try Data(contentsOf: src))
        let top = try Box.parse(data)
        guard let moov = top.first(where: { $0.kind == "moov" }), !top.contains(where: { $0.kind == "moof" })
        else { throw ToolError("Need a normal (not fragmented) MP4") }
        let traks = moov.kids.filter { $0.kind == "trak" }
        let kinds = try traks.map { String(bytes: try $0.need("mdia", "hdlr").body[8..<12], encoding: .isoLatin1)! }
        guard kinds.sorted() == ["soun", "vide"] else { throw ToolError("Need exactly one video and one audio track") }
        let audio = traks[kinds.firstIndex(of: "soun")!]
        let video = traks[kinds.firstIndex(of: "vide")!]
        let stbl = try audio.need("mdia", "minf", "stbl")
        let mvhd = try moov.need("mvhd"), tkhd = try audio.need("tkhd")
        let mdhd = try audio.need("mdia", "mdhd"), stsd = try stbl.need("stsd")
        guard mvhd.body[0] == 0, tkhd.body[0] == 0, mdhd.body[0] == 0, u32(mdhd.body, 12) == 48000,
              Bytes(stsd.body[12..<16]) == Array("mp4a".utf8),
              stsd.body.indices.dropLast().contains(where: { stsd.body[$0] == 0x11 && stsd.body[$0+1] == 0x90 })
        else { throw ToolError("Audio must be AAC 48kHz stereo") }
        // Apple's writer may omit the edit list or use a different shape; normalise it
        var mediaTime = 2112
        if let e = audio.find("edts", "elst"), e.body[0] == 0 {
            if let row = table(e.body, 8, 3).first(where: { $0[1] != 0xFFFFFFFF }) { mediaTime = row[1] }
        }
        let elst = Box("elst")
        elst.body = be(0) + be(1) + be(0) + be(mediaTime) + be(0x10000)
        let edts = Box("edts")
        edts.kids = [elst]
        audio.kids.removeAll { $0.kind == "edts" }
        audio.kids.insert(edts, at: 1)

        var headPart: Bytes = []
        var moved: [(Int, Int, Int)] = []
        for b in top where b.kind != "moov" {
            moved.append((b.pos, b.pos + b.size, headPart.count - b.pos))
            headPart += data[b.pos..<b.pos+b.size]
        }
        let firstNew = headPart.count + 8
        headPart += be(8 + extra * silence.count) + Array("mdat".utf8)
        for _ in 0..<extra { headPart += silence }

        for t in traks {
            for box in try t.need("mdia", "minf", "stbl").kids where box.kind == "stco" || box.kind == "co64" {
                let step = box.kind == "stco" ? 4 : 8
                for i in 0..<u32(box.body, 4) {
                    let o = 8 + i * step
                    let old = step == 4 ? u32(box.body, o) : u64(box.body, o)
                    guard let m = moved.first(where: { $0.0 <= old && old < $0.1 }) else { throw ToolError("Bad offset") }
                    box.body.replaceSubrange(o..<o+step, with: be(old + m.2, step))
                }
            }
        }

        let stsz = try stbl.need("stsz")
        let count = u32(stsz.body, 8), fixed = u32(stsz.body, 4)
        var sizes = (0..<count).map { fixed != 0 ? fixed : u32(stsz.body, 12 + 4 * $0) }
        sizes += Array(repeating: silence.count, count: extra)
        stsz.body = be(0) + be(0) + be(sizes.count) + sizes.flatMap { be($0) }

        let sttsBox = try stbl.need("stts")
        var stts = table(sttsBox.body, 8, 2)
        let oldLast = stts[stts.count - 1][1]
        stts[stts.count - 1][0] -= 1
        stts = stts.filter { $0[0] != 0 } + [[1, lastDelta], [extra, 1024]]
        sttsBox.body = packTable(be(0), stts)
        let duration = u32(mdhd.body, 16) - oldLast + lastDelta + extra * 1024
        put(&mdhd.body, 16, duration)

        guard let chunks = stbl.find("stco") ?? stbl.find("co64") else { throw ToolError("No chunk table") }
        let width = chunks.kind == "stco" ? 4 : 8
        let n = u32(chunks.body, 4)
        chunks.body += be(firstNew, width) + be(firstNew + 9 * silence.count, width)
        put(&chunks.body, 4, n + 2)
        let stscBox = try stbl.need("stsc")
        let stsc = table(stscBox.body, 8, 3)

        if let sbgp = stbl.find("sbgp"), sbgp.body[0] == 0 {
            sbgp.body = packTable(Bytes(sbgp.body[0..<8]), table(sbgp.body, 12, 2) + [[extra, 0]])
        }

        let movie = Int((Double(duration - mediaTime) * Double(u32(mvhd.body, 12)) / 48000).rounded())
        put(&mvhd.body, 16, max(movie, u32(mvhd.body, 16)))
        put(&tkhd.body, 20, movie)
        put(&elst.body, 8, movie)

        let clone = try Box.parse(audio.build())[0]
        let cloneHeader = try clone.need("tkhd")
        put(&cloneHeader.body, 12, 3)
        try clone.need("mdia", "minf", "stbl", "stsc").body = packTable(be(0), stsc + [[n+1, 9, 1], [n+2, 8, 1]])
        put(&tkhd.body, 12, 2)
        let videoHeader = try video.need("tkhd")
        put(&videoHeader.body, 12, 1)

        stscBox.body = packTable(be(0), stsc + [[n+1, 9, 1], [n+2, 8, 2]])
        stsd.body = be(0) + be(2) + Bytes(stsd.body[8...]) + altEntry
        put(&mvhd.body, mvhd.body.count - 4, 4)

        var others = moov.kids.filter { $0.kind != "trak" }
        others.insert(contentsOf: [video, audio, clone], at: min(1, others.count))
        moov.kids = others
        try Data(headPart + moov.build()).write(to: dst)
    }
}
