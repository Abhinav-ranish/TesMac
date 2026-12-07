import Foundation

/// Minimal fragmented-MP4 writer for one H.264 track, enough for Media Source Extensions.
/// Each encoded frame becomes one `moof` + `mdat` fragment, so the car can play it immediately.
enum FMP4 {
    static let timescale: UInt32 = 90_000

    /// `avc1.PPCCLL` codec string read from the avcC record.
    static func codecString(avcC: Data) -> String {
        let b = [UInt8](avcC)
        guard b.count >= 4 else { return "avc1.42E01F" }
        return String(format: "avc1.%02x%02x%02x", b[1], b[2], b[3])
    }

    static func initSegment(width: Int, height: Int, avcC: Data) -> Data {
        var out = Data()
        out.append(box("ftyp", fourcc("isom") + u32(0x200) + fourcc("isom") + fourcc("iso5") + fourcc("avc1") + fourcc("mp41")))
        out.append(box("moov", mvhd() + trak(width: width, height: height, avcC: avcC) + box("mvex", trex())))
        return out
    }

    /// `avccSample` is the VideoToolbox output as-is (length-prefixed NAL units).
    static func mediaSegment(sequence: UInt32, decodeTime: UInt64, duration: UInt32, isKey: Bool, avccSample: Data) -> Data {
        let sampleFlags: UInt32 = isKey ? 0x0200_0000 : 0x0101_0000
        let mfhd = fullBox("mfhd", version: 0, flags: 0, u32(sequence))
        let tfhd = fullBox("tfhd", version: 0, flags: 0x020000, u32(1))  // default-base-is-moof
        let tfdt = fullBox("tfdt", version: 1, flags: 0, u64(decodeTime))
        // trun: data-offset, sample-duration, sample-size, sample-flags present.
        func trun(dataOffset: UInt32) -> Data {
            fullBox("trun", version: 0, flags: 0x000701,
                    u32(1) + u32(dataOffset) + u32(duration) + u32(UInt32(avccSample.count)) + u32(sampleFlags))
        }
        // Box sizes do not depend on the offset value, so measure once with 0.
        let moofSize = box("moof", mfhd + box("traf", tfhd + tfdt + trun(dataOffset: 0))).count
        let moof = box("moof", mfhd + box("traf", tfhd + tfdt + trun(dataOffset: UInt32(moofSize + 8))))
        var out = moof
        out.append(u32(UInt32(avccSample.count + 8)))
        out.append(fourcc("mdat"))
        out.append(avccSample)
        return out
    }

    // MARK: moov pieces

    private static let matrix: Data = {
        var d = Data()
        for v: UInt32 in [0x0001_0000, 0, 0, 0, 0x0001_0000, 0, 0, 0, 0x4000_0000] { d.append(u32(v)) }
        return d
    }()

    private static func mvhd() -> Data {
        var p = u32(0) + u32(0) + u32(timescale) + u32(0)  // creation, modification, timescale, duration
        p += u32(0x0001_0000) + u16(0x0100) + Data(count: 10)  // rate, volume, reserved
        p += matrix + Data(count: 24) + u32(2)  // matrix, pre_defined, next_track_ID
        return fullBox("mvhd", version: 0, flags: 0, p)
    }

    private static func trak(width: Int, height: Int, avcC: Data) -> Data {
        var tk = u32(0) + u32(0) + u32(1) + u32(0) + u32(0)  // creation, modification, track_ID, reserved, duration
        tk += Data(count: 8) + u16(0) + u16(0) + u16(0) + u16(0)  // reserved, layer, alt group, volume, reserved
        tk += matrix + u32(UInt32(width) << 16) + u32(UInt32(height) << 16)
        let tkhd = fullBox("tkhd", version: 0, flags: 0x000003, tk)

        let mdhd = fullBox("mdhd", version: 0, flags: 0,
                           u32(0) + u32(0) + u32(timescale) + u32(0) + u16(0x55C4) + u16(0))
        let hdlr = fullBox("hdlr", version: 0, flags: 0,
                           u32(0) + fourcc("vide") + Data(count: 12) + Data("TesMac\0".utf8))
        let vmhd = fullBox("vmhd", version: 0, flags: 1, u16(0) + u16(0) + u16(0) + u16(0))
        let dref = fullBox("dref", version: 0, flags: 0, u32(1) + fullBox("url ", version: 0, flags: 1, Data()))
        let dinf = box("dinf", dref)

        var avc1 = Data(count: 6) + u16(1)  // reserved, data_reference_index
        avc1 += u16(0) + u16(0) + Data(count: 12)  // pre_defined, reserved, pre_defined
        avc1 += u16(UInt16(width)) + u16(UInt16(height))
        avc1 += u32(0x0048_0000) + u32(0x0048_0000) + u32(0) + u16(1)  // 72 dpi, reserved, frame_count
        avc1 += Data(count: 32) + u16(0x0018) + u16(0xFFFF)  // compressorname, depth, pre_defined
        avc1 += box("avcC", avcC)
        let stsd = fullBox("stsd", version: 0, flags: 0, u32(1) + box("avc1", avc1))
        let stts = fullBox("stts", version: 0, flags: 0, u32(0))
        let stsc = fullBox("stsc", version: 0, flags: 0, u32(0))
        let stsz = fullBox("stsz", version: 0, flags: 0, u32(0) + u32(0))
        let stco = fullBox("stco", version: 0, flags: 0, u32(0))
        let stbl = box("stbl", stsd + stts + stsc + stsz + stco)
        let minf = box("minf", vmhd + dinf + stbl)
        let mdia = box("mdia", mdhd + hdlr + minf)
        return box("trak", tkhd + mdia)
    }

    private static func trex() -> Data {
        fullBox("trex", version: 0, flags: 0, u32(1) + u32(1) + u32(0) + u32(0) + u32(0))
    }

    // MARK: bytes

    private static func box(_ type: String, _ payload: Data) -> Data {
        var d = u32(UInt32(payload.count + 8))
        d.append(fourcc(type))
        d.append(payload)
        return d
    }

    private static func fullBox(_ type: String, version: UInt8, flags: UInt32, _ payload: Data) -> Data {
        var p = Data([version, UInt8((flags >> 16) & 0xFF), UInt8((flags >> 8) & 0xFF), UInt8(flags & 0xFF)])
        p.append(payload)
        return box(type, p)
    }

    private static func fourcc(_ s: String) -> Data { Data(s.utf8.prefix(4)) }
    private static func u16(_ v: UInt16) -> Data { Data([UInt8(v >> 8), UInt8(v & 0xFF)]) }
    private static func u32(_ v: UInt32) -> Data {
        Data([UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
    }
    private static func u64(_ v: UInt64) -> Data { u32(UInt32(v >> 32)) + u32(UInt32(v & 0xFFFF_FFFF)) }
}
