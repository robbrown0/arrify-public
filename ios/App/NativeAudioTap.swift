import AVFoundation
import MediaToolbox
import ArrifyCore

#if DEBUG
/// Installed before an item receives its mix; the callback must not allocate,
/// block or retain the borrowed render buffer. Never compiled into Release.
typealias NativeAudioRenderObserver = @Sendable (UnsafeBufferPointer<Float>, UInt32, UInt32, Double) -> Void
#endif

/// Only the tap callbacks touch format/render state. Configuration uses the
/// kernel's lock-free atomics. Retained storage outlives every render callback.
private final class NativeAudioTapState: @unchecked Sendable {
    let kernel: SoundProcessingKernel
    var supported = false
    #if DEBUG
    var observer: NativeAudioRenderObserver?
    var sampleRate: Double = 0
    #endif
    init(_ kernel: SoundProcessingKernel) { self.kernel = kernel }
}

final class NativeAudioTap {
    let kernel: SoundProcessingKernel
    let tap: MTAudioProcessingTap
    #if DEBUG
    private let state: NativeAudioTapState
    var renderObserverForTesting: NativeAudioRenderObserver? {
        get { state.observer }
        set { state.observer = newValue }
    }
    #endif
    init?() {
        guard let kernel = SoundProcessingKernel() else { return nil }
        self.kernel = kernel
        let state = NativeAudioTapState(kernel)
        #if DEBUG
        self.state = state
        #endif
        let storage = Unmanaged.passRetained(state)
        var callbacks = MTAudioProcessingTapCallbacks(version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: storage.toOpaque(),
            init: { _, info, output in output.pointee = info },
            finalize: { tap in Unmanaged<NativeAudioTapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
            prepare: { tap, _, pointer in
                let state = Unmanaged<NativeAudioTapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                let format = pointer.pointee
                #if DEBUG
                state.sampleRate = format.mSampleRate
                #endif
                state.supported = format.mFormatID == kAudioFormatLinearPCM && format.mBitsPerChannel == 32 &&
                    format.mFormatFlags & kAudioFormatFlagIsFloat != 0 && format.mFormatFlags & kAudioFormatFlagIsPacked != 0 &&
                    format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0 && (1...8).contains(format.mChannelsPerFrame)
                state.kernel.prepare(sampleRate: format.mSampleRate, channels: state.supported ? format.mChannelsPerFrame : 0)
            },
            unprepare: { tap in
                let state = Unmanaged<NativeAudioTapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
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
                    state.kernel.process(bytes.assumingMemoryBound(to: Float.self), frames: frames, channels: channels, channelOffset: offset)
                    #if DEBUG
                    state.observer?(UnsafeBufferPointer(start: bytes.assumingMemoryBound(to: Float.self), count: frames * Int(channels)), channels, offset, state.sampleRate)
                    #endif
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
