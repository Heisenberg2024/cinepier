import Metal
import os

/// Publish captured state to Metal's completion and presentation threads.
/// A feedback object's own lock protects its samples, but the callback must
/// first acquire the reference to that object. Each registration has its own
/// handoff, so unrelated frames never wait for each other's handlers.
struct MetalCallback<Value>: Sendable {
    typealias Handler = @Sendable (Value) -> Void

    private let pending = OSAllocatedUnfairLock<Handler?>(initialState: nil)

    init(_ handler: @escaping Handler) {
        pending.withLock { $0 = handler }
    }

    func deliver(_ value: Value) {
        let handler = pending.withLock { slot -> Handler? in
            defer { slot = nil }
            return slot
        }
        // Release the lock before taking any feedback or surface lock.
        handler?(value)
    }
}

extension MTLCommandBuffer {
    func onPlaybackCompletion(_ handler: @escaping MetalCallback<MTLCommandBuffer>.Handler) {
        let callback = MetalCallback<MTLCommandBuffer>(handler)
        addCompletedHandler { callback.deliver($0) }
    }
}

extension MTLDrawable {
    func onPlaybackPresentation(_ handler: @escaping MetalCallback<MTLDrawable>.Handler) {
        let callback = MetalCallback<MTLDrawable>(handler)
        addPresentedHandler { callback.deliver($0) }
    }
}
