import COpus
import Foundation

public enum OpusCodecError: LocalizedError, Sendable {
    case createEncoderFailed(Int32)
    case createDecoderFailed(Int32)
    case controlFailed(request: Int32, code: Int32)
    case encodeFailed(Int32)
    case decodeFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case .createEncoderFailed(let code):
            return "创建 Opus 编码器失败 (code=\(code))"
        case .createDecoderFailed(let code):
            return "创建 Opus 解码器失败 (code=\(code))"
        case .controlFailed(let request, let code):
            return "配置 Opus 参数失败 (request=\(request), code=\(code))"
        case .encodeFailed(let code):
            return "Opus 编码失败 (code=\(code))"
        case .decodeFailed(let code):
            return "Opus 解码失败 (code=\(code))"
        }
    }
}

public final class OpusEncoder: @unchecked Sendable {
    public let sampleRate: Int32
    public let channels: Int32
    private var encoder: OpaquePointer?

    public init(
        sampleRate: Int32 = 48_000,
        channels: Int32 = 2,
        application: Int32 = OPUS_APPLICATION_AUDIO,
        bitrate: Int32 = 256_000,
        complexity: Int32 = 8,
        signal: Int32 = OPUS_SIGNAL_MUSIC,
        vbr: Bool = true,
        constrainedVBR: Bool = true,
        dtx: Bool = false,
        inbandFEC: Bool = true,
        packetLossPercent: Int32 = 5
    ) throws {
        self.sampleRate = sampleRate
        self.channels = channels

        var error: Int32 = OPUS_OK
        guard let raw = opus_encoder_create(sampleRate, channels, application, &error), error == OPUS_OK else {
            throw OpusCodecError.createEncoderFailed(error)
        }
        self.encoder = raw

        do {
            try setControl(OPUS_SET_BITRATE_REQUEST, value: bitrate)
            try setControl(OPUS_SET_COMPLEXITY_REQUEST, value: complexity)
            try setControl(OPUS_SET_SIGNAL_REQUEST, value: signal)
            try setControl(OPUS_SET_VBR_REQUEST, value: vbr ? 1 : 0)
            try setControl(OPUS_SET_VBR_CONSTRAINT_REQUEST, value: constrainedVBR ? 1 : 0)
            try setControl(OPUS_SET_DTX_REQUEST, value: dtx ? 1 : 0)
            try setControl(OPUS_SET_INBAND_FEC_REQUEST, value: inbandFEC ? 1 : 0)
            try setControl(OPUS_SET_PACKET_LOSS_PERC_REQUEST, value: packetLossPercent)
        } catch {
            opus_encoder_destroy(raw)
            self.encoder = nil
            throw error
        }
    }

    deinit {
        if let encoder {
            opus_encoder_destroy(encoder)
        }
    }

    public func setControl(_ request: Int32, value: Int32) throws {
        guard let encoder else { return }
        let status = dormcast_opus_encoder_ctl_int(encoder, request, value)
        if status != OPUS_OK {
            throw OpusCodecError.controlFailed(request: request, code: status)
        }
    }

    public func encode(
        pcm: UnsafePointer<Float>,
        frameSize: Int,
        output: UnsafeMutablePointer<UInt8>,
        maxDataBytes: Int
    ) throws -> Int {
        guard let encoder else {
            throw OpusCodecError.encodeFailed(OPUS_INVALID_STATE)
        }
        let written = opus_encode_float(
            encoder,
            pcm,
            Int32(frameSize),
            output,
            Int32(maxDataBytes)
        )
        if written < 0 {
            throw OpusCodecError.encodeFailed(written)
        }
        return Int(written)
    }

    public func encode(pcm: [Float], frameSize: Int, maxDataBytes: Int = 1200) throws -> Data {
        precondition(pcm.count >= frameSize * Int(channels))
        var out = [UInt8](repeating: 0, count: maxDataBytes)
        let count = try pcm.withUnsafeBufferPointer { pcmPtr in
            try out.withUnsafeMutableBufferPointer { outPtr in
                try encode(
                    pcm: pcmPtr.baseAddress!,
                    frameSize: frameSize,
                    output: outPtr.baseAddress!,
                    maxDataBytes: maxDataBytes
                )
            }
        }
        return Data(out[..<count])
    }
}

public final class OpusDecoder: @unchecked Sendable {
    public let sampleRate: Int32
    public let channels: Int32
    private var decoder: OpaquePointer?

    public init(sampleRate: Int32 = 48_000, channels: Int32 = 2) throws {
        self.sampleRate = sampleRate
        self.channels = channels

        var error: Int32 = OPUS_OK
        guard let raw = opus_decoder_create(sampleRate, channels, &error), error == OPUS_OK else {
            throw OpusCodecError.createDecoderFailed(error)
        }
        self.decoder = raw
    }

    deinit {
        if let decoder {
            opus_decoder_destroy(decoder)
        }
    }

    /// Decodes an Opus packet into interleaved Float32 PCM, or synthesizes PLC audio when `packet == nil`.
    @discardableResult
    public func decode(
        packet: Data?,
        frameSize: Int,
        output: UnsafeMutablePointer<Float>,
        decodeFEC: Bool = false
    ) throws -> Int {
        guard let decoder else {
            throw OpusCodecError.decodeFailed(OPUS_INVALID_STATE)
        }
        let decoded: Int32
        if let packet, !packet.isEmpty {
            decoded = packet.withUnsafeBytes { rawBuffer in
                let ptr = rawBuffer.bindMemory(to: UInt8.self).baseAddress
                return opus_decode_float(
                    decoder,
                    ptr,
                    Int32(packet.count),
                    output,
                    Int32(frameSize),
                    decodeFEC ? 1 : 0
                )
            }
        } else {
            decoded = opus_decode_float(
                decoder,
                nil,
                0,
                output,
                Int32(frameSize),
                0
            )
        }
        if decoded < 0 {
            throw OpusCodecError.decodeFailed(decoded)
        }
        return Int(decoded)
    }

    @discardableResult
    public func decode(
        packet: Data?,
        frameSize: Int = 960,
        into output: inout [Float],
        decodeFEC: Bool = false
    ) throws -> Int {
        let requiredCount = frameSize * Int(channels)
        if output.count < requiredCount {
            output = [Float](repeating: 0, count: requiredCount)
        }
        return try output.withUnsafeMutableBufferPointer { buf in
            try decode(packet: packet, frameSize: frameSize, output: buf.baseAddress!, decodeFEC: decodeFEC)
        }
    }
}
