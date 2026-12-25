import Foundation

/// Wraps Opus packets in an Ogg stream (RFC 3533 and RFC 7845), without re-encoding.
/// Missing packets are NOT replaced with silence: the received audio is joined end to end.
public enum OggOpusWriter {
    /// 6.5 ms at 48 kHz: encoder delay in VOIP mode.
    public static let preSkip: UInt16 = 312
    static let packetsPerPage = 50

    public static func data(packets: [Data], serial: UInt32 = 0x4F4D4931) -> Data {
        var head = Data("OpusHead".utf8)
        head.append(contentsOf: [1, 1])            // version, channels
        head.appendLE(preSkip)
        head.appendLE(UInt32(16000))               // input sample rate (informative)
        head.appendLE(UInt16(0))                   // gain
        head.append(0)                             // mapping family

        let vendor = Data("bracelet".utf8)
        var tags = Data("OpusTags".utf8)
        tags.appendLE(UInt32(vendor.count))
        tags.append(vendor)
        tags.appendLE(UInt32(0))

        // A packet over 320 bytes cannot come from the firmware: unreadable packets are dropped.
        let valid = packets.compactMap { p -> (Data, Int)? in
            guard p.count <= BraceletProtocol.maxFrameBytes, let n = OpusPacket.samples48k(p) else { return nil }
            return (p, n)
        }

        var result = page([head], granule: 0, serial: serial, sequence: 0, flags: 0x02)
        result.append(page([tags], granule: 0, serial: serial, sequence: 1, flags: valid.isEmpty ? 0x04 : 0))
        var granule: UInt64 = 0
        var sequence: UInt32 = 2
        var index = 0
        while index < valid.count {
            let end = min(index + packetsPerPage, valid.count)
            let chunk = valid[index..<end]
            granule += UInt64(chunk.reduce(0) { $0 + $1.1 })
            result.append(page(chunk.map(\.0), granule: granule, serial: serial, sequence: sequence,
                               flags: end == valid.count ? 0x04 : 0))
            sequence += 1
            index = end
        }
        return result
    }

    static func page(_ packets: [Data], granule: UInt64, serial: UInt32, sequence: UInt32, flags: UInt8) -> Data {
        var lacing: [UInt8] = []
        var body = Data()
        for p in packets {
            lacing.append(contentsOf: repeatElement(255, count: p.count / 255))
            lacing.append(UInt8(p.count % 255))
            body.append(p)
        }
        precondition(lacing.count <= 255)
        var page = Data("OggS".utf8)
        page.append(contentsOf: [0, flags])
        page.appendLE(granule)
        page.appendLE(serial)
        page.appendLE(sequence)
        page.appendLE(UInt32(0))                   // CRC, computed afterwards
        page.append(UInt8(lacing.count))
        page.append(contentsOf: lacing)
        page.append(body)
        let crc = checksum(page)
        withUnsafeBytes(of: crc.littleEndian) { page.replaceSubrange(22..<26, with: $0) }
        return page
    }

    private static let table: [UInt32] = (0..<256).map { i in
        var r = UInt32(i) << 24
        for _ in 0..<8 { r = r & 0x8000_0000 != 0 ? (r << 1) ^ 0x04C1_1DB7 : r << 1 }
        return r
    }

    static func checksum(_ data: Data) -> UInt32 {
        data.reduce(0) { ($0 << 8) ^ table[Int(UInt8($0 >> 24) ^ $1)] }
    }
}
