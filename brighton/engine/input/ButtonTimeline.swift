import Foundation

/// Each pin has its own timeline. The GPIO interrupt latches a pending bit,
/// not the sequence of levels, so the guest must run between opposite edges.
struct ButtonTimeline {
    private struct Edge {
        let pressed: Bool
        let delay: UInt64
    }

    private var queued: ArraySlice<Edge> = []
    private var lastSent: UInt64?
    private var lastLanded: UInt64 = 0
    private var down = false

    var deadline: UInt64 {
        guard let edge = queued.first else { return .max }
        return lastLanded &+ edge.delay
    }

    mutating func enqueue(pressed: Bool, sent: UInt64, unitsPerSecond: Double) {
        guard pressed != down else { return }
        // Leave time for AppleM68Buttons to debounce even if an entire
        // double click arrived in one read. Preserve longer host holds,
        // including the two seconds needed for "slide to power off".
        let delay: UInt64
        if let lastSent {
            let elapsed = Double(sent - min(sent, lastSent)) / 1e9
            let seconds = min(max(elapsed, 0.060), pressed ? 0.5 : 3)
            delay = UInt64(seconds * unitsPerSecond)
        } else {
            delay = 0
        }
        queued.append(Edge(pressed: pressed, delay: delay))
        down = pressed
        lastSent = sent
    }

    mutating func takeDue(at now: UInt64) -> Bool? {
        guard now >= deadline, let edge = queued.popFirst() else { return nil }
        lastLanded = now
        return edge.pressed
    }
}
