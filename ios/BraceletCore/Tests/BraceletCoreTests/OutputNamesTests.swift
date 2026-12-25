import XCTest
@testable import BraceletCore

final class OutputNamesTests: XCTestCase {
    func testVerdictsDecideUnlessTheUserChose() {
        let verdicts = OutputNames.verdicts(from: Data(#"{"classes":{"jbl  flip 6":"speaker","my buds":"headphones","x":"other"}}"#.utf8))!
        XCTAssertEqual(verdicts, ["jbl flip 6": .speaker, "my buds": .headphones])
        func kind(_ name: String, marks: [String: AudioOutput.Mark] = [:]) -> AudioOutput {
            AudioOutput.classify(portType: "BluetoothA2DPOutput", name: name, marks: marks, verdicts: verdicts)
        }
        XCTAssertEqual(kind("My  Buds"), .headphones)
        XCTAssertEqual(kind("JBL Flip 6"), .externalSpeaker)
        XCTAssertEqual(kind("Unknown thing"), .externalSpeaker)             // no verdict: as before
        XCTAssertEqual(kind("My Buds", marks: ["My Buds": .speaker]), .externalSpeaker)   // Advanced comes first
        XCTAssertFalse(PhoneAudio.discards(otherAudio: true, outputs: [.init(type: "BluetoothA2DPOutput", name: "my buds")], verdicts: verdicts))
        XCTAssertTrue(PhoneAudio.discards(otherAudio: true, outputs: [.init(type: "BluetoothA2DPOutput", name: "jbl flip 6")], verdicts: verdicts))
    }

    func testOnlyUnknownExternalOutputsAreSent() {
        let ports: [(type: String, name: String)] = [("Speaker", "iPhone Speaker"), ("BluetoothA2DPOutput", "Alex's AirPods Pro"),
            ("BluetoothA2DPOutput", "JBL Flip 6"), ("BluetoothA2DPOutput", "jbl  flip 6"), ("CarAudio", "Golf"),
            ("BluetoothHFP", "Old"), ("BluetoothA2DPOutput", "Known")]
        let list = OutputNames.unknown(ports, verdicts: ["known": .speaker], marked: [], sent: ["old"])
        XCTAssertEqual(list, [["name": "JBL Flip 6", "type": "bluetooth"], ["name": "Golf", "type": "car"]])
    }
}
