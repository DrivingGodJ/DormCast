import COpus
import Foundation
import Testing
@testable import DormCastCore

@Suite("OpusCodec Tests")
struct OpusCodecTests {
    @Test("48kHz stereo 20ms 960-sample encode/decode round-trip and PLC on nil packet")
    func encodeDecodeRoundTrip48kStereo20msAndPLC() throws {
        let encoder = try OpusEncoder(
            sampleRate: 48_000,
            channels: 2,
            application: OPUS_APPLICATION_AUDIO,
            bitrate: 256_000,
            complexity: 8,
            signal: OPUS_SIGNAL_MUSIC,
            vbr: true,
            constrainedVBR: true,
            dtx: false,
            inbandFEC: true,
            packetLossPercent: 5
        )
        let decoder = try OpusDecoder(sampleRate: 48_000, channels: 2)

        let frameSize = 960
        var totalDecoded = 0
        var decodedEnergy = 0.0
        var outPcm = [Float](repeating: 0, count: frameSize * 2)

        for frameIndex in 0..<12 {
            var inputPcm = [Float](repeating: 0, count: frameSize * 2)
            for i in 0..<frameSize {
                let sampleIdx = frameIndex * frameSize + i
                inputPcm[i * 2] = Float(0.25 * sin(2.0 * Double.pi * 997.0 * Double(sampleIdx) / 48_000.0))
                inputPcm[i * 2 + 1] = Float(0.25 * sin(2.0 * Double.pi * 1499.0 * Double(sampleIdx) / 48_000.0))
            }

            let packet = try encoder.encode(pcm: inputPcm, frameSize: frameSize, maxDataBytes: 1200)
            #expect(packet.count > 2 && packet.count <= 1200)

            let decodedCount = try decoder.decode(packet: packet, frameSize: frameSize, into: &outPcm, decodeFEC: false)
            #expect(decodedCount == frameSize)
            totalDecoded += decodedCount
            if frameIndex >= 2 {
                for s in outPcm { decodedEnergy += Double(s * s) }
            }
        }

        #expect(totalDecoded == 12 * 960)
        #expect(decodedEnergy > 1.0)

        var plcPcm = [Float](repeating: 0, count: frameSize * 2)
        let plcSamples = try decoder.decode(packet: nil, frameSize: frameSize, into: &plcPcm, decodeFEC: false)
        #expect(plcSamples == frameSize)
        let plcEnergy = plcPcm.reduce(0.0) { $0 + Double($1 * $1) }
        #expect(plcEnergy > 0.001)
    }

    @Test("48kHz stereo 10ms 480-sample round-trip")
    func encodeDecode10msFrameRoundTrip() throws {
        let encoder = try OpusEncoder(sampleRate: 48_000, channels: 2)
        let decoder = try OpusDecoder(sampleRate: 48_000, channels: 2)
        let frameSize = 480
        var pcm = [Float](repeating: 0, count: frameSize * 2)
        for i in 0..<frameSize {
            pcm[i * 2] = Float(0.2 * sin(2.0 * Double.pi * 440.0 * Double(i) / 48_000.0))
            pcm[i * 2 + 1] = Float(0.2 * cos(2.0 * Double.pi * 660.0 * Double(i) / 48_000.0))
        }
        let packet = try encoder.encode(pcm: pcm, frameSize: frameSize)
        var out = [Float](repeating: 0, count: frameSize * 2)
        let decoded = try decoder.decode(packet: packet, frameSize: frameSize, into: &out)
        #expect(decoded == frameSize)
    }
}
