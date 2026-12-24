import Foundation

/// Something async code can wait for, with a timeout. `fire()` wakes every waiter; `reset()`
/// arms it again (for a kick that's used over and over).
final class Signal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    func fire() {
        lock.lock()
        fired = true
        let ws = waiters
        waiters = [:]
        lock.unlock()
        for (_, k) in ws { k.resume(returning: true) }
    }

    func reset() {
        lock.lock()
        fired = false
        lock.unlock()
    }

    var isFired: Bool {
        lock.lock(); defer { lock.unlock() }
        return fired
    }

    /// True when it fired, false when `timeout` passed first.
    func wait(timeout: TimeInterval) async -> Bool {
        let id = UUID()
        return await withCheckedContinuation { (k: CheckedContinuation<Bool, Never>) in
            lock.lock()
            if fired {
                lock.unlock()
                k.resume(returning: true)
                return
            }
            waiters[id] = k
            lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + max(0, timeout)) { [weak self] in
                guard let self = self else { return }
                self.lock.lock()
                let w = self.waiters.removeValue(forKey: id)
                self.lock.unlock()
                w?.resume(returning: false)
            }
        }
    }
}

/// The answer to a text, link or file: ack, nack or refused.
final class AckWaiter {
    let fp: String
    let signal = Signal()
    var ok = false
    var error = ""

    init(fp: String) { self.fp = fp }

    func resolve(ok: Bool, error: String) {
        if signal.isFired { return }
        self.ok = ok
        self.error = error
        signal.fire()
    }
}

func meshSleep(_ seconds: TimeInterval) async {
    try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
}
