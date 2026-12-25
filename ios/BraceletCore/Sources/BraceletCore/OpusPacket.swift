import Foundation

public enum OpusPacket {
    /// Duration of a packet in samples at 48 kHz, from the TOC byte (RFC 6716, section 3.1).
    public static func samples48k(_ packet: Data) -> Int? {
        guard let toc = packet.first else { return nil }
        let config = Int(toc >> 3)
        let perFrame: Int
        switch config {
        case 0..<12: perFrame = [480, 960, 1920, 2880][config % 4]   // SILK
        case 12..<16: perFrame = [480, 960][config % 2]              // Hybrid
        default: perFrame = [120, 240, 480, 960][config % 4]         // CELT
        }
        switch toc & 3 {
        case 0: return perFrame
        case 1, 2: return perFrame * 2
        default:
            guard packet.count > 1 else { return nil }
            let count = Int(packet[packet.index(after: packet.startIndex)] & 0x3F)
            return count > 0 && count * perFrame <= 5760 ? count * perFrame : nil
        }
    }
}
