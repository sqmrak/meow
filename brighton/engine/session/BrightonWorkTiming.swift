struct BrightonWorkTiming {
    private(set) var busyNanoseconds: UInt64 = 0
    private(set) var pacingNanoseconds: UInt64 = 0
    private(set) var awaitingNanoseconds: UInt64 = 0
    private(set) var forgivenLags: UInt64 = 0
    private(set) var forgivenLagNanoseconds: UInt64 = 0
    private var pendingWork: UInt64 = 0
    private var lastReport: UInt64

    init(now: UInt64) { lastReport = now }

    var idleNanoseconds: UInt64 { pacingNanoseconds &+ awaitingNanoseconds }

    mutating func waited(_ nanoseconds: UInt64, pacing: Bool) {
        if pacing { pacingNanoseconds &+= nanoseconds }
        else { awaitingNanoseconds &+= nanoseconds }
    }

    /// the host fell more than the bound behind the ios clock and the clock was pinned to real time again
    mutating func forgave(lagNanoseconds: UInt64) {
        forgivenLags &+= 1
        forgivenLagNanoseconds &+= lagNanoseconds
    }

    // a report contains only work, even when a cycle also slept to pace the ios clock
    mutating func finish(elapsed: UInt64, waited: UInt64, now: UInt64, target: UInt64, suspended: Bool) -> UInt64? {
        let busy = elapsed - min(elapsed, waited)
        busyNanoseconds &+= busy
        pendingWork &+= busy
        if suspended {
            pendingWork = 0
            lastReport = now
            return nil
        }
        guard target > 0, now &- lastReport >= target else { return nil }
        let actual = pendingWork
        pendingWork = 0
        lastReport = now
        return actual == 0 ? nil : actual
    }
}
