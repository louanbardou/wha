import AVFoundation

public enum AudioExportError: Error { case converterUnavailable, decodingFailed(String), noAudio }

/// Decoding through AudioToolbox (the Opus decoder built into iOS and macOS), with no third-party dependency.
public enum OpusDecoder {
    public static func decodePCM16(packets: [Data]) throws -> [Int16] {
        let usable = packets.filter { !$0.isEmpty && OpusPacket.samples48k($0) == BraceletProtocol.samplesPerFrame48k }
        guard !usable.isEmpty else { throw AudioExportError.noAudio }
        var description = AudioStreamBasicDescription(
            mSampleRate: 16000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(BraceletProtocol.samplesPerFrame16k), mBytesPerFrame: 0,
            mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        guard let input = AVAudioFormat(streamDescription: &description),
              let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: input, to: output)
        else { throw AudioExportError.converterUnavailable }

        var samples: [Int16] = []
        samples.reserveCapacity(usable.count * BraceletProtocol.samplesPerFrame16k)
        var next = 0
        while true {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: 4096) else {
                throw AudioExportError.converterUnavailable
            }
            var error: NSError?
            let status = converter.convert(to: buffer, error: &error) { _, inputStatus in
                guard next < usable.count else { inputStatus.pointee = .endOfStream; return nil }
                let packet = usable[next]
                next += 1
                let compressed = AVAudioCompressedBuffer(format: input, packetCapacity: 1, maximumPacketSize: packet.count)
                packet.withUnsafeBytes { compressed.data.copyMemory(from: $0.baseAddress!, byteCount: packet.count) }
                compressed.byteLength = UInt32(packet.count)
                compressed.packetCount = 1
                compressed.packetDescriptions?.pointee = AudioStreamPacketDescription(
                    mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
                inputStatus.pointee = .haveData
                return compressed
            }
            if status == .error { throw AudioExportError.decodingFailed(error?.localizedDescription ?? "unknown") }
            if buffer.frameLength > 0, let channel = buffer.int16ChannelData {
                samples.append(contentsOf: UnsafeBufferPointer(start: channel[0], count: Int(buffer.frameLength)))
            }
            if status == .endOfStream || buffer.frameLength == 0 { break }
        }
        guard !samples.isEmpty else { throw AudioExportError.noAudio }
        return samples
    }
}

public enum WAVWriter {
    public static func data(samples: [Int16], sampleRate: UInt32 = 16000) -> Data {
        let bytes = UInt32(samples.count * 2)
        var d = Data("RIFF".utf8)
        d.appendLE(36 + bytes)
        d.append(Data("WAVEfmt ".utf8))
        d.appendLE(UInt32(16))
        d.appendLE(UInt16(1))
        d.appendLE(UInt16(1))
        d.appendLE(sampleRate)
        d.appendLE(sampleRate * 2)
        d.appendLE(UInt16(2))
        d.appendLE(UInt16(16))
        d.append(Data("data".utf8))
        d.appendLE(bytes)
        samples.map(\.littleEndian).withUnsafeBufferPointer { d.append(Data(buffer: $0)) }
        return d
    }
}
