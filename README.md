# Wha

A bracelet that remembers your conversations. It records, your iPhone collects, your own server transcribes, and you ask questions about what was said.

I designed and built the whole chain: firmware, Bluetooth protocol, iPhone app and server. **20 beta testers** on the project.

    bracelet ──BLE (encrypted)──> iPhone ──HTTPS──> server ──> speech detection ──> Whisper ──> journal ──> Ask

## Hardware

| Part | Choice |
|---|---|
| Board | Seeed Studio XIAO nRF52840 **Sense** (64 MHz Cortex-M4F, 256 KB RAM, 1 MB flash) |
| Microphone | On-board PDM. External I2S (ICS-43434) optional |
| Motion sensor | On-board IMU, used for tap gestures and stillness |
| Offline storage | On-board 2 MB QSPI flash |
| Battery | LiPo 402020, 3.7 V, 120 mAh |
| Strap | Braided nylon wristband. No finished enclosure yet |

**Recommendations**
- Take the Sense version: the firmware needs its microphone, motion sensor and flash.
- Start with the on-board microphone. No wiring, one less thing to fail.
- Use a USB-C data cable, not a charge-only one.
- Check for shorts with a multimeter before connecting the battery.
- Leave pin P0.13 in high impedance, otherwise the charge current goes to 100 mA, too much for a 120 mAh cell.

## How it works

**Bracelet** (C, Zephyr)
- 16 kHz audio, encoded with Opus at 16 kbit/s in 20 ms frames.
- A sound gate on the chip skips silence. It adapts to the background level and keeps the audio just before the trigger.
- Sends in bursts to save radio time. Out of range, audio goes to flash and is sent later. When full, the oldest is overwritten.
- Records by default, restarts by itself after a crash or a flat battery (watchdog).
- 2 taps mark a moment, 3 taps pause for 30 minutes, 10 minutes without movement stops the microphone.
- Pairs with one phone only.

**iPhone app** (SwiftUI): receives, stores and uploads the audio, shows the day, and has a chat ("Ask") over your own journal.

**Server** (Python): voice activity detection (FireRedVAD), transcription (Whisper on Groq, with a local Whisper fallback), daily journal and summaries, search, one isolated journal per account. Optional: "me / not me" speaker recognition, tasks sent to an external agent, MCP access, Mac data export.

## Challenges

| Problem | What happened | What I did |
|---|---|---|
| External microphone silent | 67.8 ohm between two pads that should be open | Replaced the module, then moved to the on-board microphone |
| I2S clock | The nRF52840 I2S master gives 48 clocks per word, the microphone wants 64 | Generated the word clock with a timer and PPI |
| Radio wasting power | A bug sent about 12 isolated packets per second | Real 2-second bursts |
| Tap detection | The sensor's built-in engine missed 31% of taps | Wrote detection in firmware: 77/77 double and 40/40 triple taps on replayed recordings (the same ones used to tune it), no false trigger in 3 minutes of normal use |
| Transcription quota | The free API limit stalls the pipeline | Local Whisper fallback. large-v3 runs at 0.7x real time on my server |
| Music taken for conversation | Speakers get transcribed like people | Filters based on what the phone is playing |
| Recording must never stop silently | Crashes, charging, lost phone | Watchdogs on the board, the Bluetooth link and the server |

## What I would do next
- Measure real battery life (not done yet).
- Design an enclosure.
- End-to-end encryption of the journal. Today the link is encrypted, the server copy is not.

## Repository

    firmware/   nRF52840 firmware and host tests
    ios/        app and BraceletCore Swift package
    server/     ingestion, transcription, journal, Ask, optional modules
    life/       optional Mac export
    tools/      flashing, pairing, tap tuning

## Build

Firmware, with nRF Connect SDK 2.7.0, from the SDK workspace:

    <repo>/scripts/get-opus.sh
    west build --no-sysbuild -p always -b xiao_ble/nrf52840/sense -d <build> <repo>/firmware/bracelet -- -DMIC=pdm
    python <repo>/tools/flash.py <build>/zephyr/zephyr.uf2 "Wha"

App: copy `ios/Config.example.xcconfig` to `ios/Config.xcconfig`, fill it in, run `xcodegen generate` in `ios/`.

Server: dependencies in `server/requirements.txt`, settings in `server/.env.example`.

## Status

This is a showcase of a working prototype, cleaned up from my private setup. It is not a turnkey kit: nobody has installed this copy from scratch, the server tests are not included, and some strings and comments are still in French. The firmware of this copy builds and passes its host tests; the Swift package tests pass.

## Privacy

Audio goes to Groq for transcription and Ask uses Claude. Recording people without their consent is illegal in many countries.

## Licence

MIT. Opus, FireRedVAD and bge-m3 keep their own licences. Figtree font: OFL.
