import Foundation

/// Unknown audio outputs are sent to the server, which classifies them every night (speaker or headphones).
public enum OutputNames {
    public static let maximumPerRequest = 50

    /// Lowercase, spaces simplified: the key of the verdicts.
    public static func key(_ name: String) -> String {
        name.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Server values: bluetooth, bluetooth_call, airplay, car, usb, hdmi, wired, other.
    public static func kind(portType: String) -> String {
        switch portType {
        case "BluetoothHFP": return "bluetooth_call"
        case "BluetoothA2DPOutput", "BluetoothLE": return "bluetooth"
        case "AirPlay": return "airplay"
        case "CarAudio": return "car"
        case "USBAudio": return "usb"
        case "HDMIOutput": return "hdmi"
        case "Headphones": return "wired"
        default: return "other"
        }
    }

    /// To send: neither the iPhone itself, nor AirPods, nor a name already classified, chosen or sent.
    public static func unknown(_ ports: [(type: String, name: String)], verdicts: [String: AudioOutput.Mark],
                               marked: Set<String>, sent: Set<String>) -> [[String: String]] {
        var seen = Set<String>(), out: [[String: String]] = []
        for port in ports where !["", "Speaker", "Receiver"].contains(port.type) {
            let name = port.name.trimmingCharacters(in: .whitespacesAndNewlines), k = key(name)
            guard !name.isEmpty, !k.contains("airpods"), verdicts[k] == nil, !marked.contains(k), !sent.contains(k),
                  seen.insert(k).inserted else { continue }
            out.append(["name": String(name.prefix(80)), "type": kind(portType: port.type)])
        }
        return Array(out.prefix(maximumPerRequest))
    }

    /// Reply of GET /bracelet/api/outputs.
    public static func verdicts(from data: Data) -> [String: AudioOutput.Mark]? {
        struct Reply: Decodable { let classes: [String: String] }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { return nil }
        return reply.classes.reduce(into: [:]) { map, pair in
            if let mark = AudioOutput.Mark(rawValue: pair.value) { map[key(pair.key)] = mark }
        }
    }
}
