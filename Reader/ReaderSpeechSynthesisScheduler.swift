import Foundation

/// One ordered stream per SDK request. A foreground subscriber replays the
/// prefix already received by prefetch, then follows new audio without issuing
/// a second request or waiting for the entire passage.
final class ReaderSynthesisStream: @unchecked Sendable {
    typealias Audio = @Sendable (Data) -> Void
    typealias Boundary = @Sendable (UInt, UInt, String) -> Void
    private enum Event {
        case audio(Data), boundary(UInt, UInt, String), completed
    }
    private struct Subscriber {
        let audio: Audio?
        let boundary: Boundary?
        let completed: (@Sendable () -> Void)?
        func receive(_ event: Event) {
            switch event {
            case .audio(let data): audio?(data)
            case .boundary(let offset, let ticks, let word): boundary?(offset, ticks, word)
            case .completed: completed?()
            }
        }
    }
    private let queue = DispatchQueue(label: "ReaderSpeech.sharedStream", qos: .userInitiated)
    private var history: [Event] = []
    private var subscribers: [UUID: Subscriber] = [:]
    func add(_ id: UUID, audio: Audio?, boundary: Boundary?, completed: (@Sendable () -> Void)?) {
        guard audio != nil || boundary != nil || completed != nil else { return }
        queue.sync {
            let subscriber = Subscriber(audio: audio, boundary: boundary, completed: completed)
            subscribers[id] = subscriber
            history.forEach { subscriber.receive($0) }
        }
    }
    func remove(_ id: UUID) { queue.async { self.subscribers.removeValue(forKey: id) } }
    private func send(_ event: Event) {
        // Serialize snapshot replay with future events; no missing/duplicate
        // prefix, and slow client feeding never blocks the Speech SDK callback.
        queue.async {
            self.history.append(event)
            self.subscribers.values.forEach { $0.receive(event) }
        }
    }
    func audio(_ data: Data) { send(.audio(data)) }
    func boundary(_ offset: UInt, _ ticks: UInt, _ word: String) { send(.boundary(offset, ticks, word)) }
    func completed() { send(.completed) }
    func flush() { queue.sync { } }
}

/// SDK cancellation can take several seconds; never invoke it while holding a
/// scheduling lock. The underlying SDK worker exits before its lane is reused.
final class ReaderSynthesisCancellation: @unchecked Sendable {
    let stream = ReaderSynthesisStream()
    private let lock = NSLock()
    private var cancelled = false
    private var stop: (() -> Void)?
    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }
    func check() throws { if isCancelled { throw CancellationError() } }
    func register(_ stop: @escaping () -> Void) {
        lock.lock()
        self.stop = stop
        let alreadyCancelled = cancelled
        lock.unlock()
        if alreadyCancelled {
            DispatchQueue.global(qos: .userInitiated).async(execute: stop)
        }
    }
    func cancel() {
        lock.lock()
        guard !cancelled else { lock.unlock(); return }
        cancelled = true
        let callback = stop
        lock.unlock()
        if let callback {
            DispatchQueue.global(qos: .userInitiated).async(execute: callback)
        }
    }
}

/// Foreground and background keep independent admission lanes, but identical
/// keys share one SDK operation and its replayable stream across both lanes.
actor ReaderSpeechSynthesisScheduler {
    static let shared = ReaderSpeechSynthesisScheduler()

    enum Priority: Int, Comparable, Sendable {
        case download, prefetch, playback, interactive
        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    struct Delivery: Sendable {
        let audio: ReaderCachedSpeech
        /// True when this consumer received live/replayed stream PCM (do not replay again).
        let isProducer: Bool
    }

    typealias Operation = @Sendable (ReaderSynthesisCancellation) throws -> ReaderCachedSpeech

    private enum Lane: String {
        case foreground, background
        init(priority: Priority) {
            self = priority >= .playback ? .foreground : .background
        }
    }

    private struct Waiter {
        let priority: Priority
        let continuation: CheckedContinuation<Delivery, Error>
        let receivesStream: Bool
    }

    private final class Job {
        let identifier = UUID()
        let cacheKey: String
        let lookupKey: String
        var lane: Lane
        let producer: UUID
        let order: UInt64
        let operation: Operation
        var waiters: [UUID: Waiter] = [:]
        let cancellation = ReaderSynthesisCancellation()
        var cacheGeneration: UInt64?
        var priority: Priority { waiters.values.map(\.priority).max() ?? .download }

        init(cacheKey: String, lookupKey: String, lane: Lane,
             producer: UUID, order: UInt64, operation: @escaping Operation) {
            self.cacheKey = cacheKey
            self.lookupKey = lookupKey
            self.lane = lane
            self.producer = producer
            self.order = order
            self.operation = operation
        }
    }

    private var jobs: [String: Job] = [:]
    private var runningForeground: Job?
    private var runningBackground: Job?
    private var sequence: UInt64 = 0
    private let cache: ReaderSpeechDiskCache?

    init(cache: ReaderSpeechDiskCache? = .shared) { self.cache = cache }

    var pendingRequestCount: Int { jobs.values.reduce(0) { $0 + $1.waiters.count } }

    func request(key: String, priority: Priority,
                 onAudio: ReaderSynthesisStream.Audio? = nil,
                 onBoundary: ReaderSynthesisStream.Boundary? = nil,
                 onCompleted: (@Sendable () -> Void)? = nil,
                 operation: @escaping Operation) async throws -> Delivery {
        let consumer = UUID()
        let lane = Lane(priority: priority)
        let lookup = key
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let job: Job
                if let existing = jobs[lookup], !existing.cancellation.isCancelled {
                    job = existing
                    if priority >= .playback, active(.background) !== job, active(.foreground) !== job {
                        job.lane = .foreground
                    }
                } else {
                    sequence &+= 1
                    job = Job(cacheKey: key, lookupKey: lookup, lane: lane,
                              producer: consumer, order: sequence, operation: operation)
                    jobs[lookup] = job
                }
                job.waiters[consumer] = Waiter(priority: priority, continuation: continuation, receivesStream: onAudio != nil)
                job.cancellation.stream.add(consumer, audio: onAudio, boundary: onBoundary, completed: onCompleted)
                startNext(job.lane)
            }
        } onCancel: {
            Task { await self.cancel(lookup: lookup, consumer: consumer) }
        }
    }

    private func active(_ lane: Lane) -> Job? {
        lane == .foreground ? runningForeground : runningBackground
    }

    private func setActive(_ job: Job?, for lane: Lane) {
        if lane == .foreground { runningForeground = job }
        else { runningBackground = job }
    }

    private func cancel(lookup: String, consumer: UUID) {
        let candidates = [jobs[lookup], runningForeground, runningBackground].compactMap { $0 }
        for job in candidates where job.lookupKey == lookup {
            guard let waiter = job.waiters.removeValue(forKey: consumer) else { continue }
            job.cancellation.stream.remove(consumer)
            waiter.continuation.resume(throwing: CancellationError())
            if job.waiters.isEmpty {
                job.cancellation.cancel()
                if jobs[lookup] === job { jobs.removeValue(forKey: lookup) }
            }
            break
        }
        startNext(.foreground)
        startNext(.background)
    }

    func cancelAll() {
        var all = Array(jobs.values)
        for job in [runningForeground, runningBackground].compactMap({ $0 }) {
            if !all.contains(where: { $0 === job }) { all.append(job) }
        }
        jobs.removeAll()
        for job in all {
            job.cancellation.cancel()
            let waiting = job.waiters.values
            job.waiters.removeAll()
            for waiter in waiting {
                waiter.continuation.resume(throwing: CancellationError())
            }
        }
    }

    private func startNext(_ lane: Lane) {
        guard active(lane) == nil else { return }
        guard let job = jobs.values
            .filter({ $0.lane == lane && !$0.waiters.isEmpty })
            .sorted(by: { $0.priority == $1.priority
                ? $0.order < $1.order : $0.priority > $1.priority }).first else { return }
        setActive(job, for: lane)
        Task {
            job.cacheGeneration = await cache?.generation
            // A prior request may have written this exact PCM while queued.
            if let cache, let hit = await cache.load(job.cacheKey) {
                await finish(job.identifier, lane: lane, result: .success(hit), fromCache: true)
                return
            }
            let cancellation = job.cancellation
            let operation = job.operation
            let identifier = job.identifier
            let qos: DispatchQoS.QoSClass = lane == .foreground ? .userInitiated : .utility
            DispatchQueue.global(qos: qos).async {
                let result = Result {
                    try cancellation.check()
                    let audio = try operation(cancellation)
                    try cancellation.check()
                    cancellation.stream.flush()
                    return audio
                }
                Task { await self.finish(identifier, lane: lane, result: result, fromCache: false) }
            }
        }
    }

    private func finish(_ identifier: UUID, lane: Lane,
                        result: Result<ReaderCachedSpeech, Error>, fromCache: Bool) async {
        guard let job = active(lane), job.identifier == identifier else { return }
        if !job.cancellation.isCancelled, case .success(let audio) = result, !fromCache {
            await cache?.enqueueStore(audio, key: job.cacheKey, generation: job.cacheGeneration)
        }
        guard active(lane) === job else { return }
        setActive(nil, for: lane)
        if jobs[job.lookupKey] === job { jobs.removeValue(forKey: job.lookupKey) }
        let waiting = job.waiters
        job.waiters.removeAll()
        for (id, waiter) in waiting {
            if job.cancellation.isCancelled {
                waiter.continuation.resume(throwing: CancellationError())
            } else {
                waiter.continuation.resume(with: result.map {
                    Delivery(audio: $0, isProducer: !fromCache && (id == job.producer || waiter.receivesStream))
                })
            }
        }
        startNext(lane)
    }
}
