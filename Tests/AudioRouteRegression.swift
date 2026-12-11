import Foundation
import CoreMedia
import AudioToolbox

// macOS command-line regression using the exact iOS encoder source.
// Exercises rate and channel transitions on one running encoder, not separate instances.
@main
struct AudioRouteRegression {
    static func main() {
        let rates = [AudioValueRange(mMinimum: 32000, mMaximum: 32000),
                     AudioValueRange(mMinimum: 64000, mMaximum: 64000)]
        precondition(AudioEncoder.selectBitrate(preferred: 256000, ranges: rates) == 64000)
        precondition(AudioEncoder.selectBitrate(preferred: 48000, ranges: rates) == 32000)
        precondition(AudioEncoder.selectBitrate(preferred: 16000, ranges: rates) == 32000)
        precondition(AudioEncoder.selectBitrate(preferred: 64000, ranges: []) == nil)
        let lock = NSLock()
        var packets: [Data] = []
        let encoder = AudioEncoder { packet in
            lock.lock(); packets.append(packet); lock.unlock()
        }
        for (rate, channels) in [(44100.0, 2), (16000.0, 1), (48000.0, 2), (44100.0, 2)] {
            for chunk in 0..<32 {
                var format = AudioStreamBasicDescription(
                    mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                    mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                    mBytesPerPacket: UInt32(channels * 2), mFramesPerPacket: 1,
                    mBytesPerFrame: UInt32(channels * 2), mChannelsPerFrame: UInt32(channels),
                    mBitsPerChannel: 16, mReserved: 0)
                var description: CMAudioFormatDescription?
                precondition(CMAudioFormatDescriptionCreate(allocator: nil, asbd: &format,
                    layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
                    extensions: nil, formatDescriptionOut: &description) == noErr)
                let frames = 1024
                let size = frames * channels * 2
                var block: CMBlockBuffer?
                precondition(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil,
                    blockLength: size, blockAllocator: nil, customBlockSource: nil,
                    offsetToData: 0, dataLength: size, flags: 0, blockBufferOut: &block) == noErr)
                var samples = [Int16](repeating: 0, count: frames * channels)
                for frame in 0..<frames {
                    let value = Int16(sin(Double(frame + chunk * frames) * 2 * .pi * 440 / rate) * 12000)
                    for channel in 0..<channels { samples[frame * channels + channel] = value }
                }
                samples.withUnsafeBytes { bytes in
                    precondition(CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block!,
                        offsetIntoDestination: 0, dataLength: size) == noErr)
                }
                var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: Int32(rate)),
                    presentationTimeStamp: CMTime(value: Int64(chunk * frames), timescale: Int32(rate)),
                    decodeTimeStamp: .invalid)
                var sampleSize = channels * 2
                var buffer: CMSampleBuffer?
                precondition(CMSampleBufferCreateReady(allocator: nil, dataBuffer: block,
                    formatDescription: description, sampleCount: frames, sampleTimingEntryCount: 1,
                    sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                    sampleSizeArray: &sampleSize, sampleBufferOut: &buffer) == noErr)
                encoder.encode(sampleBuffer: buffer!)
            }
        }
        // Drains the serial queue before examining output.
        encoder.invalidate()
        lock.lock(); let result = packets; lock.unlock()
        var transitions: [Int] = []
        var counts: [Int: Int] = [:]
        for packet in result {
            let bytes = Array(packet)
            precondition(bytes.count > 7 && bytes[0] == 0xff && (bytes[1] & 0xf0) == 0xf0)
            let length = (Int(bytes[3] & 3) << 11) | (Int(bytes[4]) << 3) | Int(bytes[5] >> 5)
            precondition(length == bytes.count && length < 4104)
            let rateIndex = Int((bytes[2] >> 2) & 15)
            precondition(((bytes[2] & 1) << 2 | (bytes[3] >> 6)) == 2)
            if transitions.last != rateIndex { transitions.append(rateIndex) }
            counts[rateIndex, default: 0] += 1
        }
        precondition(transitions == [4, 8, 3, 4], "Missing audio after format transition: \(transitions)")
        precondition(counts.values.allSatisfy { $0 >= 10 }, "Insufficient AAC output")
        print("PASS: AAC output survived stereo 44.1k -> mono 16k -> stereo 48k -> stereo 44.1k")
    }
}
