import CoreBluetooth
import Foundation

/// Connection state of the ring, for the main screen's status display.
enum RingConnectionState: Equatable {
    case bluetoothOff
    case unauthorized
    case searching
    case connecting
    case connected

    var label: String {
        switch self {
        case .bluetoothOff: return "Bluetoothがオフです"
        case .unauthorized: return "Bluetoothの許可が必要です"
        case .searching: return "指輪を探しています…"
        case .connecting: return "指輪に接続中…"
        case .connected: return "指輪と接続中"
        }
    }
}

/// BLE receiver for the ring microphone.
///
/// Protocol (production firmware, verified on hardware 2026-12-13):
/// every notification starts with a 4-byte header
/// [type:UInt8][seq:UInt16 LE][flags:UInt8].
///   type 1 START: payload sampleRate UInt16 LE, format UInt8
///                 (1 = IMA ADPCM 4-bit), channels UInt8. seq is 0.
///   type 2 AUDIO: payload ADPCM bytes, low nibble = earlier sample.
///   type 3 END:   payload reason UInt8 (0 button, 1 silence,
///                 2 max-length, 3 disconnect), totalSamples UInt32 LE.
///
/// Background operation: the app declares the `bluetooth-central` and
/// `audio` background modes. While connected, a START notification wakes
/// the app even with the phone asleep; RingAppState then starts the silent
/// keep-alive so transcription, bridge polling, and reply playback can
/// run to completion. State restoration relaunches the app for BLE
/// events after the system kills it (a manual force-quit still requires
/// opening the app once, which is an iOS rule).
final class RingBLE: NSObject {
    // CBUUID is not Sendable; these are immutable constants created once
    // at class load and never mutated, so the unsafe annotation is sound.
    nonisolated(unsafe) static let serviceUUID = CBUUID(string: "0e80d481-60be-4afc-a86f-68710359f488")
    nonisolated(unsafe) static let characteristicUUID = CBUUID(string: "f002c577-5236-4b2c-bebc-7cdc75d87bfc")

    var onStateChange: ((RingConnectionState) -> Void)?
    var onRecordingStarted: (() -> Void)?
    /// Delivers the decoded utterance as a 16 kHz mono WAV file.
    var onRecordingFinished: ((URL) -> Void)?
    /// Recording ended but was too short to use.
    var onRecordingCancelled: (() -> Void)?

    private(set) var state: RingConnectionState = .searching {
        didSet { if state != oldValue { onStateChange?(state) } }
    }

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var characteristic: CBCharacteristic?

    // Recording assembly
    private var decoder = ImaAdpcmDecoder()
    private var samples: [Int16] = []
    private var expectedSeq: UInt16 = 0
    private var isRecording = false
    private(set) var droppedPackets = 0

    override init() {
        super.init()
        central = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [
                CBCentralManagerOptionRestoreIdentifierKey: "com.yachiyo.ringapp.central",
                CBCentralManagerOptionShowPowerAlertKey: false,
            ]
        )
    }

    private func startScan() {
        guard central.state == .poweredOn, peripheral == nil else { return }
        state = .searching
        // Filtering by service UUID is required for background scanning.
        central.scanForPeripherals(withServices: [Self.serviceUUID], options: nil)
    }

    private func connect(_ p: CBPeripheral) {
        peripheral = p
        p.delegate = self
        state = .connecting
        central.connect(p, options: nil)
    }

    // MARK: - Packet handling

    private func handlePacket(_ data: Data) {
        guard data.count >= 4 else { return }
        let type = data[0]
        let seq = UInt16(data[1]) | (UInt16(data[2]) << 8)
        switch type {
        case 1: // START
            decoder.reset()
            samples.removeAll(keepingCapacity: true)
            droppedPackets = 0
            expectedSeq = 1
            isRecording = true
            onRecordingStarted?()
        case 2: // AUDIO
            guard isRecording else { return }
            if seq != expectedSeq {
                // Gap: audio was dropped on the ring side. Keep decoding;
                // the ADPCM predictor re-converges within a few samples.
                droppedPackets += Int(seq &- expectedSeq)
            }
            expectedSeq = seq &+ 1
            for byte in data.dropFirst(4) {
                samples.append(decoder.decode(byte & 0x0F))
                samples.append(decoder.decode(byte >> 4))
            }
        case 3: // END
            guard isRecording else { return }
            isRecording = false
            var total = samples.count
            if data.count >= 9 {
                let declared = Int(data[5]) | (Int(data[6]) << 8)
                    | (Int(data[7]) << 16) | (Int(data[8]) << 24)
                if declared > 0 { total = min(total, declared) }
            }
            finishRecording(sampleCount: total)
        default:
            break
        }
    }

    private func finishRecording(sampleCount: Int) {
        let trimmed = Array(samples.prefix(sampleCount))
        samples.removeAll(keepingCapacity: true)
        // Ignore accidental taps shorter than ~0.3 s.
        guard trimmed.count >= 4_800,
              let url = Self.writeWAV(samples: trimmed, sampleRate: 16_000)
        else {
            onRecordingCancelled?()
            return
        }
        onRecordingFinished?(url)
    }

    static func writeWAV(samples: [Int16], sampleRate: Int) -> URL? {
        var data = Data()
        let byteCount = samples.count * 2
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        appendLE(UInt32(36 + byteCount))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        appendLE(UInt32(16))                 // fmt chunk size
        appendLE(UInt16(1))                  // PCM
        appendLE(UInt16(1))                  // mono
        appendLE(UInt32(sampleRate))
        appendLE(UInt32(sampleRate * 2))     // byte rate
        appendLE(UInt16(2))                  // block align
        appendLE(UInt16(16))                 // bits per sample
        data.append(contentsOf: Array("data".utf8))
        appendLE(UInt32(byteCount))
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ring-\(UUID().uuidString).wav")
        do {
            try data.write(to: url)
            return url
        } catch {
            return nil
        }
    }
}

extension RingBLE: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if let peripheral, peripheral.state == .connected {
                state = .connected
            } else {
                peripheral = nil
                startScan()
            }
        case .unauthorized:
            state = .unauthorized
        case .poweredOff, .unsupported, .resetting, .unknown:
            state = .bluetoothOff
        @unknown default:
            state = .bluetoothOff
        }
    }

    func centralManager(_ central: CBCentralManager,
                        willRestoreState dict: [String: Any]) {
        if let restored = dict[CBCentralManagerRestoredStatePeripheralsKey]
            as? [CBPeripheral], let p = restored.first {
            peripheral = p
            p.delegate = self
            if p.state == .connected {
                p.discoverServices([Self.serviceUUID])
            } else {
                central.connect(p, options: nil)
            }
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        central.stopScan()
        connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager,
                        didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        self.peripheral = nil
        startScan()
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        characteristic = nil
        self.peripheral = nil
        if isRecording {
            // END packet was lost with the connection; use what arrived.
            isRecording = false
            finishRecording(sampleCount: samples.count)
        }
        startScan()
    }
}

extension RingBLE: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverServices error: Error?) {
        guard error == nil,
              let service = peripheral.services?.first(where: {
                  $0.uuid == Self.serviceUUID
              }) else { return }
        peripheral.discoverCharacteristics([Self.characteristicUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        guard error == nil,
              let chr = service.characteristics?.first(where: {
                  $0.uuid == Self.characteristicUUID
              }) else { return }
        characteristic = chr
        peripheral.setNotifyValue(true, for: chr)
        state = .connected
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard error == nil, let data = characteristic.value else { return }
        handlePacket(data)
    }
}

/// Standard IMA ADPCM decoder; mirrors the firmware encoder exactly
/// (predictor and step index both start at zero per recording).
struct ImaAdpcmDecoder {
    private static let stepTable: [Int32] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31,
        34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143,
        157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544,
        598, 658, 724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707,
        1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871,
        5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635,
        13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767,
    ]
    private static let indexTable: [Int32] = [
        -1, -1, -1, -1, 2, 4, 6, 8,
        -1, -1, -1, -1, 2, 4, 6, 8,
    ]

    private var predictor: Int32 = 0
    private var stepIndex: Int32 = 0

    mutating func reset() {
        predictor = 0
        stepIndex = 0
    }

    mutating func decode(_ code: UInt8) -> Int16 {
        let step = Self.stepTable[Int(stepIndex)]
        var delta = step >> 3
        if code & 4 != 0 { delta += step }
        if code & 2 != 0 { delta += step >> 1 }
        if code & 1 != 0 { delta += step >> 2 }
        predictor += (code & 8 != 0) ? -delta : delta
        predictor = min(32_767, max(-32_768, predictor))
        stepIndex = min(88, max(0, stepIndex + Self.indexTable[Int(code & 0x0F)]))
        return Int16(predictor)
    }
}
