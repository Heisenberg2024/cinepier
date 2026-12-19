import Darwin
import Cmpv
import Metal

/// Snapshot only at minute boundaries and lifecycle transitions. Metal,
/// tagged VM and heap counters have different ownership and may overlap.
enum PlaybackMemory {
    static var loadedLibrary: URL? {
        let address = unsafeBitCast(mpv_client_api_version as @convention(c) () -> UInt, to: UnsafeRawPointer.self)
        var info = Dl_info()
        guard dladdr(address, &info) != 0, let name = info.dli_fname else { return nil }
        return URL(fileURLWithPath: String(cString: name)).resolvingSymlinksInPath()
    }

    static func snapshot(_ device: MTLDevice, phase: String, seconds: Double) -> String {
        var memory = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: memory) / MemoryLayout<integer_t>.stride)
        let status = withUnsafeMutablePointer(to: &memory) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        var heap = malloc_statistics_t()
        malloc_zone_statistics(nil, &heap)
        var record = "ALLOC phase=\(phase) sec=\(seconds) metal=\(device.currentAllocatedSize)"
        record += " heapUsed=\(heap.size_in_use) heapReserved=\(heap.size_allocated) blocks=\(heap.blocks_in_use)"
        guard status == KERN_SUCCESS else { return record + " physical=N/A" }
        record += " physical=\(memory.phys_footprint) resident=\(memory.resident_size)"
        record += " internal=\(memory.internal) external=\(memory.external) compressed=\(memory.compressed)"
        record += " regions=\(memory.region_count) reusable=\(memory.reusable)"
        record += " graphics=\(memory.ledger_tag_graphics_footprint) media=\(memory.ledger_tag_media_footprint)"
        record += " neural=\(memory.ledger_tag_neural_footprint)"
        return record
    }
}
