import Foundation

/// Protocol of the `firmware/bracelet` firmware (our own). Everything is little-endian.
public enum BraceletProtocol {
    public static let advertisedName = "Wha"
    public static let serviceUUID = "73AF9C72-93FD-4C1D-9084-67E9297D4CE6"
    public static let audioUUID = "2C7A5E10-6B1F-4F0E-9A43-5D1C8E7B2A01"
    /// Standard Bluetooth "Battery" service.
    public static let batteryServiceUUID = "180F"
    public static let batteryLevelUUID = "2A19"
    /// Radio settings actually in place: interval (x 1.25 ms), skippable events, supervision timeout (x 10 ms).
    public static let linkUUID = "2C7A5E10-6B1F-4F0E-9A43-5D1C8E7B2A03"
    public static let controlUUID = "2C7A5E10-6B1F-4F0E-9A43-5D1C8E7B2A02"
    /// State, microphone-off time and markers (absent on older bands). See `BoardEvents`.
    public static let eventsUUID = "2C7A5E10-6B1F-4F0E-9A43-5D1C8E7B2A04"
    /// session u32, seq u32, index u32, flags u8, count u8, encode_us u16, drops u16,
    /// misaligned u16, backlog u32; then count × [length u8, Opus packet].
    public static let headerSize = 24
    public static let maxFrameBytes = 150
    public static let codecID: UInt8 = 21
    /// 320 samples at 32 MHz / 31 / 64 = 16129 Hz (declared to Opus as 16 kHz).
    public static let frameDurationSeconds = 320.0 / (32_000_000.0 / 31.0 / 64.0)
    public static let samplesPerFrame16k = 320
    public static let samplesPerFrame48k = 960

    /// setGate: the session field is 0 (send everything) or 1 (skip silences).
    /// acknowledgeMarker: the session field is the marker's identifier.
    /// pause: the session field is the duration in seconds from now; 0 resumes listening.
    public enum Command: UInt8 { case start = 1, stop = 2, acknowledge = 3, setGate = 4, viewLevel = 5, sensitivity = 6, minimumDuration = 7, fixedThreshold = 8, acknowledgeMarker = 9, pause = 10, time = 11 }

    public static func command(_ command: Command, session: UInt32 = 0, sequence: UInt32 = 0) -> Data {
        var d = Data([command.rawValue])
        d.appendLE(session)
        d.appendLE(sequence)
        return d
    }

    /// A band that has just rebooted does not know the time: its session carries this bit until the `time` command.
    public static func isProvisional(session: UInt32) -> Bool { session & 0x8000_0000 != 0 }

    /// A session carries its start time (Unix seconds): every frame is therefore dated,
    /// even when received long afterwards.
    public static func date(session: UInt32, index: UInt32) -> Date {
        Date(timeIntervalSince1970: Double(session) + Double(index) * frameDurationSeconds)
    }
}

public struct SoundLevel: Equatable {
    /// Offset to approximate sound-level "dB": ICS-43434 datasheet (-26 dBFS at 94 dB SPL)
    /// and +18 dB of capture gain. Not calibrated.
    public static let approximateOffset = 102.0
    public var level: Double
    public var floor: Double
    public var threshold: Double
}

public struct AudioPacket: Equatable {
    public var session: UInt32
    /// Number of the first frame (continuous since the board booted).
    public var sequence: UInt32
    /// Position of the first frame within the session.
    public var index: UInt32
    public var recording: Bool
    public var full: Bool
    public var flashError: Bool
    /// Powered over USB: the battery level cannot be measured then.
    public var usbPowered: Bool
    /// Plugged into a charger (USB with no computer): the band does not record.
    public var charging: Bool
    /// The sound threshold is currently letting sound through.
    public var gateOpen: Bool
    /// The band skips silences.
    public var gating: Bool
    /// Present only while the "Sound level" screen is open (decibels full scale).
    public var sound: SoundLevel?
    public var encodeMicroseconds: UInt16
    public var boardDropped: UInt16
    public var misaligned: UInt16
    /// Frames still on the band, not yet acknowledged.
    public var backlog: UInt32
    /// Empty: a plain status message.
    public var frames: [Data]

    public init?(_ data: Data) {
        let b = [UInt8](data)
        guard b.count >= BraceletProtocol.headerSize else { return nil }
        func le(_ i: Int, _ n: Int) -> UInt32 { (0..<n).reduce(0) { $0 | UInt32(b[i + $1]) << UInt32(8 * $1) } }
        session = le(0, 4)
        sequence = le(4, 4)
        index = le(8, 4)
        recording = b[12] & 1 != 0
        full = b[12] & 2 != 0
        flashError = b[12] & 4 != 0
        usbPowered = b[12] & 8 != 0
        charging = b[12] & 16 != 0
        gateOpen = b[12] & 32 != 0
        gating = b[12] & 64 != 0
        encodeMicroseconds = UInt16(le(14, 2))
        boardDropped = UInt16(le(16, 2))
        misaligned = UInt16(le(18, 2))
        backlog = le(20, 4)
        var list: [Data] = []
        var i = BraceletProtocol.headerSize
        if b[12] & 128 != 0 {
            guard b.count >= i + 3 else { return nil }
            sound = SoundLevel(level: -Double(b[i]), floor: -Double(b[i + 1]), threshold: -Double(b[i + 2]))
            i += 3
        }
        for _ in 0..<Int(b[13]) {
            guard i < b.count else { return nil }
            let n = Int(b[i])
            guard n > 0, n <= BraceletProtocol.maxFrameBytes, i + 1 + n <= b.count else { return nil }
            list.append(Data(b[(i + 1)..<(i + 1 + n)]))
            i += 1 + n
        }
        guard i == b.count else { return nil }
        frames = list
    }
}
