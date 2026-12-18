import Foundation

// One reference per user-authorized computer audio stream. Keep half a
// second of mono samples at 4 kHz in RAM only when the command mic is on.
// The capture queue only appends. Matching runs on the mic decoder queue.
final class PlaybackEcho {
    private let lock = NSLock()
    private var enabled = false
    private var closed = false
    private var reference = [Float]()
    private var previous = [Float]()
    private var lastBuffer: TimeInterval = 0
    private var lastMic: TimeInterval = 0

    func listen(_ value: Bool) {
        lock.lock()
        defer { lock.unlock() }
        enabled = value && !closed
        if !enabled { reference.removeAll(); previous.removeAll() }
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        closed = true
        enabled = false
        reference.removeAll()
        previous.removeAll()
    }

    // Both paths use the same box filter. Fractional sample boundaries
    // keep the microphone aligned at e.g. 44.1 kHz.
    private static func downsample(_ pcm: [Int16], rate: Double) -> [Float] {
        let step = rate / 4000
        let count = Int(Double(pcm.count) / step)
        guard count > 0 else { return [] }
        var result = [Float]()
        result.reserveCapacity(count)
        var start = 0
        for i in 1...count {
            let end = min(pcm.count, Int(Double(i) * step))
            guard end > start else { break }
            var sum: Float = 0
            for j in start..<end { sum += Float(pcm[j]) }
            result.append(sum / Float(end - start))
            start = end
        }
        return result
    }

    func append(_ playback: [Int16], now: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        guard enabled, !playback.isEmpty else { return }
        if now - lastBuffer > 0.15 {
            reference.removeAll(keepingCapacity: true)
            previous.removeAll(keepingCapacity: true)
        }
        lastBuffer = now
        reference.append(contentsOf: Self.downsample(playback, rate: 16000))
        if reference.count > 2000 { reference.removeFirst(reference.count - 2000) }
    }

    // The streams have different rates, gains and delivery delays. Only
    // suppress a strong waveform match. Unrelated or mixed speech passes.
    func matches(_ mic: [Int16], rate: Double, now: TimeInterval) -> Bool {
        guard rate.isFinite, rate >= 16000,
              Double(mic.count) >= rate * 0.016, Double(mic.count) <= rate * 0.2 else { return false }
        let current = Self.downsample(mic, rate: rate)
        lock.lock()
        guard enabled, !reference.isEmpty, now - lastBuffer <= 0.35 else {
            lock.unlock()
            return false
        }
        // A single vowel in two unrelated phrases can sound very similar.
        // Require alignment across adjacent buffers at the same delay.
        let sample = reference
        var x = now - lastMic < 0.09 ? previous : []
        x.append(contentsOf: current)
        previous = Array(x.suffix(192))
        lastMic = now
        lock.unlock()
        let n = x.count
        guard n >= 64, sample.count >= n else { return false }
        let mean = x.reduce(0, +) / Float(n)
        var energy: Float = 0
        for i in x.indices {
            x[i] -= mean
            energy += x[i] * x[i]
        }
        let floor = Float(n) * 16 * 16
        guard energy > floor else { return false }
        let threshold: Float = n < 180 ? 0.99 : 0.90
        var sum: Float = 0, squares: Float = 0
        for v in sample.suffix(n) { sum += v; squares += v * v }
        for offset in stride(from: sample.count - n, through: 0, by: -1) {
            let variance = squares - sum * sum / Float(n)
            if variance > floor {
                var product: Float = 0
                for i in 0..<n { product += x[i] * sample[offset + i] }
                if product * product > threshold * threshold * energy * variance {
                    if n == current.count { return true }
                    // A human can start talking over well-aligned playback.
                    // Preserve that onset even if the previous frame dominates.
                    let start = offset + n - current.count
                    var speech: Float = 0, output: Float = 0, dot: Float = 0
                    for i in current.indices {
                        let a = current[i], b = sample[start + i]
                        speech += a * a
                        output += b * b
                        dot += a * b
                    }
                    if dot * dot > 0.70 * 0.70 * speech * output { return true }
                }
            }
            if offset > 0 {
                let add = sample[offset - 1], remove = sample[offset + n - 1]
                sum += add - remove
                squares += add * add - remove * remove
            }
        }
        return false
    }
}
