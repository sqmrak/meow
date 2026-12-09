import Foundation

final class BrightonAudioBuffer {
    private let lock = NSCondition()
    private var samples = [Float](repeating: 0, count: 65536)
    private var head = 0, count = 0
    private var rate: UInt32 = 0
    private var dropped: UInt64 = 0

    func append(_ input: [Float], rate: UInt32) {
        lock.lock()
        defer { lock.unlock() }
        if self.rate != rate { head = 0; count = 0; self.rate = rate }
        for sample in input {
            if count == samples.count { head = (head + 1) % samples.count; count -= 1; dropped += 1 }
            samples[(head + count) % samples.count] = sample
            count += 1
        }
        if count >= 2 { lock.signal() }
    }

    func wait(milliseconds: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let deadline = Date(timeIntervalSinceNow: Double(milliseconds) / 1000)
        while count < 2 {
            if !lock.wait(until: deadline) { return count >= 2 }
        }
        return true
    }

    func read(into output: UnsafeMutableBufferPointer<Float>) -> (count: Int, rate: UInt32, dropped: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        let available = min(output.count, count) & ~1
        for index in 0..<available {
            output[index] = samples[head]
            head = (head + 1) % samples.count
        }
        count -= available
        let lost = dropped
        dropped = 0
        return (available, rate, lost)
    }
}
