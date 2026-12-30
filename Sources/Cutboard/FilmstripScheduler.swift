import CoreGraphics
import Foundation

/// Global bounded scheduler for filmstrip and poster frame decoding.
///
/// Replaces unbounded per-clip `Task` spawning with a single priority queue
/// capped at `maxConcurrent` active `AVAssetImageGenerator` decodes.
@MainActor
final class FilmstripScheduler {
    static let shared = FilmstripScheduler()

    /// Maximum number of concurrent poster/filmstrip frame jobs globally.
    /// Keeps SSD poster cache lookups snappy while still tightly bounding VideoToolbox decodes.
    let maxConcurrent = 4

    @MainActor
    struct Request {
        let item: CanvasItem
        let keyMs: Int64
        let isPoster: Bool
        let distanceFromCenter: CGFloat
        let epoch: UInt64

        init(
            item: CanvasItem,
            keyMs: Int64,
            isPoster: Bool,
            distanceFromCenter: CGFloat,
            epoch: UInt64? = nil
        ) {
            self.item = item
            self.keyMs = keyMs
            self.isPoster = isPoster
            self.distanceFromCenter = distanceFromCenter
            self.epoch = epoch ?? FilmstripScheduler.shared.currentEpoch
        }
    }

    private struct JobKey: Hashable {
        let itemID: ObjectIdentifier
        let keyMs: Int64
    }

    private struct ActiveSlot {
        let token: UInt64
        let task: Task<Void, Never>
        var cancelled: Bool
    }

    private(set) var currentEpoch: UInt64 = 0
    private var nextToken: UInt64 = 0
    private var activeSlots: [JobKey: ActiveSlot] = [:]
    private var pendingQueue: [Request] = []

    private init() {}

    /// Replace the pending decode queue with `requests`.
    ///
    /// Currently running tasks are kept only if their `(item, keyMs)` is still present
    /// in `requests`; all other running tasks are cancelled. Remaining requests are sorted
    /// with poster frames first, then nearest to the viewport center.
    func replaceQueue(with requests: [Request]) {
        var deduped: [JobKey: Request] = [:]
        deduped.reserveCapacity(requests.count)

        for req in requests where req.epoch == currentEpoch {
            let key = JobKey(itemID: ObjectIdentifier(req.item), keyMs: req.keyMs)
            if let existing = deduped[key] {
                let reqWins: Bool
                if req.isPoster != existing.isPoster {
                    reqWins = req.isPoster
                } else {
                    reqWins = req.distanceFromCenter < existing.distanceFromCenter
                }
                if reqWins {
                    deduped[key] = req
                }
            } else {
                deduped[key] = req
            }
        }

        // Cancel in-flight tasks that are no longer desired.
        for (key, slot) in activeSlots {
            if deduped[key] == nil, !slot.cancelled {
                slot.task.cancel()
                activeSlots[key]?.cancelled = true
            }
        }

        // Queue everything desired that is not already actively running (and uncancelled).
        var nextPending: [Request] = []
        nextPending.reserveCapacity(deduped.count)
        for (key, req) in deduped {
            if let slot = activeSlots[key], !slot.cancelled {
                continue
            }
            nextPending.append(req)
        }

        nextPending.sort { a, b in
            if a.isPoster != b.isPoster {
                return a.isPoster
            }
            return a.distanceFromCenter < b.distanceFromCenter
        }

        pendingQueue = nextPending
        pump()
    }

    /// Cancel all queued and in-flight decode jobs for a specific `CanvasItem`.
    func cancelAll(for item: CanvasItem) {
        let targetID = ObjectIdentifier(item)
        pendingQueue.removeAll { ObjectIdentifier($0.item) == targetID }

        let keysToRemove = activeSlots.keys.filter { $0.itemID == targetID }
        for key in keysToRemove {
            activeSlots[key]?.task.cancel()
            activeSlots.removeValue(forKey: key)
        }
        pump()
    }

    /// Advance the epoch and cancel every queued and in-flight decode job (e.g. on project load).
    func cancelAll() {
        currentEpoch &+= 1
        pendingQueue.removeAll()
        for slot in activeSlots.values {
            slot.task.cancel()
        }
        activeSlots.removeAll()
    }

    private func pump() {
        while activeSlots.count < maxConcurrent, !pendingQueue.isEmpty {
            guard let index = pendingQueue.firstIndex(where: { req in
                let key = JobKey(itemID: ObjectIdentifier(req.item), keyMs: req.keyMs)
                return activeSlots[key] == nil
            }) else {
                break
            }

            let req = pendingQueue.remove(at: index)
            guard req.epoch == currentEpoch else { continue }

            let key = JobKey(itemID: ObjectIdentifier(req.item), keyMs: req.keyMs)
            nextToken &+= 1
            let token = nextToken
            let item = req.item
            let keyMs = req.keyMs
            let isPoster = req.isPoster
            let expectedEpoch = currentEpoch

            let task = Task { @MainActor [weak self, weak item] in
                defer {
                    if let self {
                        if self.activeSlots[key]?.token == token {
                            self.activeSlots.removeValue(forKey: key)
                        }
                        self.pump()
                    }
                }
                guard !Task.isCancelled,
                      let self,
                      self.currentEpoch == expectedEpoch,
                      let item else { return }
                await item.decodeFrame(keyMs: keyMs, isPoster: isPoster)
            }

            activeSlots[key] = ActiveSlot(token: token, task: task, cancelled: false)
        }
    }
}
