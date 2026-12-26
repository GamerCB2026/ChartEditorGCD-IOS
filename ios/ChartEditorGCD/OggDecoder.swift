import Foundation
import WebKit

/// Decodifica Ogg Vorbis (.ogg) a WAV PCM 16-bit usando stb_vorbis (C nativo arm64) en background.
/// Se expone a JS vía WKScriptMessageHandlerWithReply ("gcdOgg") para BaseAudioContext.decodeAudioData.
final class OggDecoder: NSObject, WKScriptMessageHandlerWithReply {
    private let queue = DispatchQueue(label: "com.gamercb.gcd.ogg", qos: .userInitiated, attributes: .concurrent)

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let b64 = message.body as? String, !b64.isEmpty else {
            replyHandler(nil, "empty ogg payload")
            return
        }
        queue.async {
            guard let oggData = Data(base64Encoded: b64, options: .ignoreUnknownCharacters), !oggData.isEmpty else {
                DispatchQueue.main.async { replyHandler(nil, "invalid base64") }
                return
            }
            guard let wavData = Self.decodeOggToWav(oggData) else {
                DispatchQueue.main.async { replyHandler(nil, "stb_vorbis decode failed") }
                return
            }
            let outB64 = wavData.base64EncodedString()
            DispatchQueue.main.async { replyHandler(outB64, nil) }
        }
    }

    static func decodeOggToWav(_ oggData: Data) -> Data? {
        var channels: Int32 = 0
        var sampleRate: Int32 = 0
        var pcmPtr: UnsafeMutablePointer<Int16>? = nil

        let samplesPerChannel: Int32 = oggData.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
            return stb_vorbis_decode_memory(ptr, Int32(oggData.count), &channels, &sampleRate, &pcmPtr)
        }

        defer {
            if let pcmPtr { free(pcmPtr) }
        }

        guard samplesPerChannel > 0, channels > 0, sampleRate > 0, let pcm = pcmPtr else {
            return nil
        }

        let numChannels = UInt16(channels)
        let rate = UInt32(sampleRate)
        let bitsPerSample: UInt16 = 16
        let pcmByteCount = Int(samplesPerChannel) * Int(channels) * MemoryLayout<Int16>.size
        let dataSize = UInt32(pcmByteCount)
        let riffSize = UInt32(36) &+ dataSize
        let byteRate = rate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign = numChannels * (bitsPerSample / 8)

        var wav = Data(capacity: 44 + pcmByteCount)
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) }
        }

        wav.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLE(riffSize)
        wav.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        wav.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLE(UInt32(16))
        appendLE(UInt16(1)) // PCM
        appendLE(numChannels)
        appendLE(rate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        wav.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLE(dataSize)
        wav.append(UnsafeBufferPointer(start: pcm, count: Int(samplesPerChannel) * Int(channels)))
        return wav
    }
}
