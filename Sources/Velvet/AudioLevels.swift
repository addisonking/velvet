import Accelerate
@preconcurrency import AVFoundation
import AudioToolbox
import CoreAudio
import SwiftUI

/// which surfaces with a waveform are on screen; the audio tap only runs while one is
@MainActor @Observable
final class WaveformDemand {
    static let shared = WaveformDemand()
    var panel = false
    var lockScreen = false
    var any: Bool { panel || lockScreen }
}

@Observable
final class AudioSignal: @unchecked Sendable {
    var present = false
}

/// real-time frequency bands of whatever the mac is playing, via a private core audio process tap.
/// needs "system audio recording" permission; without it the tap delivers silence and the bars stay hidden.
final class AudioLevels: @unchecked Sendable {
    static let shared = AudioLevels()
    static let bandCount = 5

    private let lock = NSLock()
    private var smoothed = [Float](repeating: 0, count: bandCount)
    /// flips true the first time real audio arrives, so the ui can tell "silent" from "no permission"
    let signal = AudioSignal()

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "velvet.audiolevels", qos: .userInteractive)
    private var running = false

    // fft state, only touched on `queue` (pre-allocated for zero per-hop allocations)
    private let fftSize = 1024
    private lazy var fft = vDSP.FFT(log2n: vDSP_Length(log2(Double(fftSize))), radix: .radix2, ofType: DSPSplitComplex.self)
    private lazy var window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: fftSize, isHalfWindow: false)
    private var ring = [Float]()
    private var ringHead = 0
    private var scratchWindowed = [Float](repeating: 0, count: 1024)
    private var scratchReal = [Float](repeating: 0, count: 512)
    private var scratchImag = [Float](repeating: 0, count: 512)
    private var scratchMags = [Float](repeating: 0, count: 512)
    private var sampleRate: Double = 48_000

    func bands() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        return smoothed
    }

    // MARK: lifecycle

    @MainActor
    func setActive(_ active: Bool) {
        active ? start() : stop()
    }

    @MainActor
    private func start() {
        guard !running else { return }
        running = true
        queue.async { [weak self] in self?.startTap() }
    }

    @MainActor
    private func stop() {
        guard running else { return }
        running = false
        queue.async { [weak self] in
            self?.teardown()
            self?.lock.lock()
            self?.smoothed = [Float](repeating: 0, count: Self.bandCount)
            self?.lock.unlock()
        }
    }

    private func startTap() {
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.uuid = UUID()
        desc.name = "Velvet levels"
        desc.isPrivate = true
        desc.muteBehavior = .unmuted
        guard AudioHardwareCreateProcessTap(desc, &tapID) == noErr else { return }

        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &format)
        sampleRate = format.mSampleRate > 0 ? format.mSampleRate : 48_000
        let channels = max(Int(format.mChannelsPerFrame), 1)
        let interleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0

        guard let outputUID = Self.defaultOutputUID() else { teardown(); return }
        let config: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Velvet Levels",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        guard AudioHardwareCreateAggregateDevice(config as CFDictionary, &aggregateID) == noErr else { teardown(); return }

        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [weak self] _, input, _, _, _ in
            self?.consume(input, channels: channels, interleaved: interleaved)
        }
        guard status == noErr, AudioDeviceStart(aggregateID, procID) == noErr else { teardown(); return }
    }

    private func teardown() {
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil
        aggregateID = kAudioObjectUnknown
        tapID = kAudioObjectUnknown
        ring.removeAll(keepingCapacity: true)
        ringHead = 0
    }

    // MARK: dsp

    private func consume(_ list: UnsafePointer<AudioBufferList>, channels: Int, interleaved: Bool) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        guard let first = buffers.first, let data = first.mData else { return }
        let floats = data.assumingMemoryBound(to: Float.self)
        let count = Int(first.mDataByteSize) / MemoryLayout<Float>.size
        let stride = interleaved ? channels : 1
        var i = 0
        while i < count {
            ring.append(floats[i])
            i += stride
        }
        while ring.count - ringHead >= fftSize {
            ring.withUnsafeBufferPointer { buf in
                analyze(UnsafeBufferPointer(rebasing: buf[ringHead..<(ringHead + fftSize)]))
            }
            ringHead += fftSize / 2
        }
        if ringHead > 4096 {
            ring.removeFirst(ringHead)
            ringHead = 0
        } else if ringHead == ring.count {
            ring.removeAll(keepingCapacity: true)
            ringHead = 0
        }
    }

    /// dev: feed the bars from an audio file at the demo playback position, no audio output
    @MainActor
    func feed(file url: URL) {
        guard let file = try? AVAudioFile(forReading: url),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(fftSize)) else { return }
        sampleRate = file.processingFormat.sampleRate
        signal.present = true
        Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                file.framePosition = AVAudioFramePosition(NowPlaying.shared.position() * self.sampleRate)
                buffer.frameLength = 0
                guard (try? file.read(into: buffer, frameCount: AVAudioFrameCount(self.fftSize))) != nil,
                      let ch = buffer.floatChannelData, Int(buffer.frameLength) == self.fftSize else { return }
                let samples = Array(UnsafeBufferPointer(start: ch[0], count: self.fftSize))
                self.queue.async {
                    samples.withUnsafeBufferPointer { self.analyze($0) }
                }
            }
        }
    }

    private func analyze(_ samples: UnsafeBufferPointer<Float>) {
        precondition(samples.count == fftSize)
        guard let src = samples.baseAddress else { return }
        vDSP_vmul(src, 1, window, 1, &scratchWindowed, 1, vDSP_Length(fftSize))
        let half = fftSize / 2
        scratchReal.withUnsafeMutableBufferPointer { rp in
            scratchImag.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                scratchWindowed.withUnsafeBytes { raw in
                    vDSP_ctoz(raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(half))
                }
                fft?.forward(input: split, output: &split)
                vDSP.absolute(split, result: &scratchMags)
            }
        }

        // log spaced bands, roughly bass → air
        let edges: [Double] = [45, 180, 500, 1400, 4000, 12000]
        let binHz = sampleRate / Double(fftSize)
        var levels = [Float](repeating: 0, count: Self.bandCount)
        var peak: Float = 0
        for b in 0..<Self.bandCount {
            let lo = max(1, Int(edges[b] / binHz)), hi = min(half - 1, max(lo + 1, Int(edges[b + 1] / binHz)))
            var sum: Float = 0
            for k in lo..<hi {
                let m = scratchMags[k]
                sum += m
                if m > peak { peak = m }
            }
            let mean = sum / Float(hi - lo)
            // higher bands carry less energy; tilt them up so the bars feel even
            let tilt = Float(1 + Double(b) * 0.9)
            let db = 20 * log10(mean * tilt / Float(fftSize) + 1e-7)
            levels[b] = min(max((db + 62) / 48, 0), 1)
        }

        lock.lock()
        for b in 0..<Self.bandCount {
            let cur = smoothed[b], target = levels[b]
            smoothed[b] = cur + (target - cur) * (target > cur ? 0.55 : 0.18)
        }
        lock.unlock()

        if peak > 1e-4 {
            DispatchQueue.main.async {
                if !self.signal.present { self.signal.present = true }
            }
        }
    }

    private static func defaultOutputUID() -> String? {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr else { return nil }
        var uid: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var uidAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(id, &uidAddr, 0, nil, &uidSize, &uid) == noErr else { return nil }
        return uid?.takeRetainedValue() as String?
    }
}

/// apple music's now playing bars: rounded capsules that grow out from the center, driven by the real audio.
struct Waveform: View {
    var barWidth: CGFloat = 2.5
    var spacing: CGFloat = 2
    var height: CGFloat = 14
    let np = NowPlaying.shared
    private static let order = [3, 1, 0, 2, 4] // bass in the middle, like apple's

    var body: some View {
        if AudioLevels.shared.signal.present || Waveform.preview != nil {
            TimelineView(.animation(minimumInterval: 1 / 45, paused: !np.isPlaying)) { _ in
                let bands = Waveform.preview ?? AudioLevels.shared.bands()
                Canvas { ctx, size in
                    let n = Self.order.count
                    let total = CGFloat(n) * barWidth + CGFloat(n - 1) * spacing
                    var x = (size.width - total) / 2
                    for idx in Self.order {
                        let level = np.isPlaying ? CGFloat(bands[idx]) : 0
                        let h = max(barWidth, level * size.height)
                        let rect = CGRect(x: x, y: (size.height - h) / 2, width: barWidth, height: h)
                        ctx.fill(Capsule().path(in: rect), with: .color(.white.opacity(0.78)))
                        x += barWidth + spacing
                    }
                }
            }
            .frame(width: CGFloat(Self.order.count) * (barWidth + spacing), height: height)
            .animation(.easeOut(duration: 0.12), value: np.isPlaying)
            .allowsHitTesting(false)
        }
    }

    /// fixed levels for the snapshot harness
    nonisolated(unsafe) static var preview: [Float]?
}
