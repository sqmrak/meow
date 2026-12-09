import BrightonJIT
import Foundation

struct TranslationRequest {
    let key: UInt64
    let virtual: UInt32
    let thumb: Bool
    /// snapshot of the guest page, safe to read while the guest writes
    let page: Data
    /// the page's count of writes at the time of the request, `generation` the engine's count of flushes
    let epoch: UInt32
    let generation: Int
    let settings: TranslationSettings

    func matches(_ other: TranslationRequest) -> Bool {
        key == other.key && epoch == other.epoch && generation == other.generation && settings === other.settings && page == other.page
    }
}

struct TranslationResult {
    let request: TranslationRequest
    /// nil when nothing at the address can be translated
    let block: TranslatedBlock?
    let nanoseconds: UInt64
}

/// translates blocks off the emulation thread using request snapshots
final class TranslationQueue {
    private let condition = NSCondition()
    private var requests: [TranslationRequest] = []
    private var results: [TranslationResult] = []
    private var stopping = false
    private var finished = false
    /// requests made and not yet taken back as results
    private var outstanding = 0
    private var active: TranslationRequest?
    private var thread: Thread?
    /// whether `results` holds anything, read by the emulation thread on every lookup without taking the lock
    private let resultsReady = ManagedAtomicFlag()

    init(make: @escaping (TranslationRequest) -> TranslatedBlock?) {
        let thread = Thread { [unowned self] in self.run(make) }
        thread.name = "brighton-translation"
        thread.qualityOfService = .utility
        self.thread = thread
        thread.start()
    }

    var pending: Int {
        condition.lock()
        defer { condition.unlock() }
        return outstanding
    }

    var hasResults: Bool { resultsReady.isSet }

    func submit(_ request: TranslationRequest) {
        condition.lock()
        requests.append(request)
        outstanding += 1
        condition.signal()
        condition.unlock()
    }

    func takeResults() -> [TranslationResult] {
        condition.lock()
        let taken = results
        results.removeAll(keepingCapacity: true)
        outstanding -= taken.count
        resultsReady.clear()
        condition.unlock()
        return taken
    }

    /// demand uses finished speculation when available, without waiting for the worker
    func takeReady(matching request: TranslationRequest) -> TranslationResult? {
        guard resultsReady.isSet else { return nil }
        condition.lock()
        defer { condition.unlock() }
        guard let index = results.firstIndex(where: { $0.request.matches(request) }) else { return nil }
        let result = results.remove(at: index)
        outstanding -= 1
        if results.isEmpty { resultsReady.clear() }
        return result
    }

    /// discard work a synchronous demand already covers, leaving the active snapshot alone
    func cancelQueued(key: UInt64) -> Int {
        condition.lock()
        defer { condition.unlock() }
        let before = requests.count
        requests.removeAll { $0.key == key }
        let cancelled = before - requests.count
        outstanding -= cancelled
        if cancelled != 0 { condition.broadcast() }
        return cancelled
    }

    func waitUntilIdle() {
        condition.lock()
        while !finished && (active != nil || !requests.isEmpty) { condition.wait() }
        condition.unlock()
    }

    func shutdown() {
        condition.lock()
        stopping = true
        condition.broadcast()
        while !finished { condition.wait() }
        condition.unlock()
    }

    private func run(_ make: (TranslationRequest) -> TranslatedBlock?) {
        while true {
            condition.lock()
            while requests.isEmpty && !stopping { condition.wait() }
            if stopping {
                finished = true
                condition.broadcast()
                condition.unlock()
                return
            }
            let request = requests.removeFirst()
            active = request
            condition.unlock()
            let started = DispatchTime.now().uptimeNanoseconds
            let block = make(request)
            let spent = DispatchTime.now().uptimeNanoseconds &- started
            condition.lock()
            results.append(TranslationResult(request: request, block: block, nanoseconds: spent))
            active = nil
            resultsReady.set()
            condition.broadcast()
            condition.unlock()
        }
    }
}

/// a flag one thread sets and another reads without a lock, with the ordering the queue needs
final class ManagedAtomicFlag {
    private let storage = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
    init() { storage.initialize(to: 0) }
    deinit { storage.deallocate() }
    var isSet: Bool { brighton_flag_load(storage) != 0 }
    func set() { brighton_flag_store(storage, 1) }
    func clear() { brighton_flag_store(storage, 0) }
}
