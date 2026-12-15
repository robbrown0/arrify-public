import AVFoundation
import MediaToolbox
import ArrifyCore

/// Only the tap callbacks touch format/render state. Configuration uses the
/// kernel's lock-free atomics. Retained storage outlives every render callback.
private final class NativeAudioTapState: @unchecked Sendable {
    let kernel: SoundProcessingKernel
    var supported = false
    init(_ kernel: SoundProcessingKernel) { self.kernel = kernel }
}

final class NativeAudioTap {
    let kernel: SoundProcessingKernel
    let tap: MTAudioProcessingTap
    init?() {
        guard let kernel = SoundProcessingKernel() else { return nil }
        self.kernel = kernel
        let storage = Unmanaged.passRetained(NativeAudioTapState(kernel))
        var callbacks = MTAudioProcessingTapCallbacks(version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: storage.toOpaque(),
            init: { _, info, output in output.pointee = info },
            finalize: { tap in Unmanaged<NativeAudioTapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
            prepare: { tap, _, pointer in
                let state = Unmanaged<NativeAudioTapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                let format = pointer.pointee
                print("SIGNAL tapPrepare \(format)")
                state.supported = format.mFormatID == kAudioFormatLinearPCM && format.mBitsPerChannel == 32 &&
                    format.mFormatFlags & kAudioFormatFlagIsFloat != 0 && format.mFormatFlags & kAudioFormatFlagIsPacked != 0 &&
                    format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0 && (1...8).contains(format.mChannelsPerFrame)
                state.kernel.prepare(sampleRate: format.mSampleRate, channels: state.supported ? format.mChannelsPerFrame : 0)
            },
            unprepare: { tap in
                let state = Unmanaged<NativeAudioTapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                print("SIGNAL tapUnprepare")
                state.supported = false; state.kernel.reset()
            },
            process: { tap, count, flags, buffers, framesOut, flagsOut in
                guard MTAudioProcessingTapGetSourceAudio(tap, count, buffers, flagsOut, nil, framesOut) == noErr else { framesOut.pointee = 0; return }
                let state = Unmanaged<NativeAudioTapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                guard state.supported else { return }
                if (flags | flagsOut.pointee) & kMTAudioProcessingTapFlag_StartOfStream != 0 { state.kernel.reset() }
                state.kernel.beginBlock()
                var offset: UInt32 = 0
                for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
                    let channels = buffer.mNumberChannels
                    guard channels > 0, let bytes = buffer.mData else { continue }
                    let frames = min(framesOut.pointee, Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * Int(channels)))
                    let samples = bytes.assumingMemoryBound(to: Float.self), n = frames * Int(channels)
                    let before = UnsafeBufferPointer(start: samples, count: n).reduce(0.0) { $0 + Double($1 * $1) }
                    state.kernel.process(samples, frames: frames, channels: channels, channelOffset: offset)
                    let after = UnsafeBufferPointer(start: samples, count: n).reduce(0.0) { $0 + Double($1 * $1) }
                    print("SIGNAL tapBlock frames=\(frames) bytes=\(buffer.mDataByteSize) before=\(before) after=\(after) flags=\(flags) flagsOut=\(flagsOut.pointee)")
                    offset += channels
                }
            })
        var created: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &created)
        guard status == noErr, let created else {
            if created == nil { storage.release() }
            return nil
        }
        tap = created
    }
}
