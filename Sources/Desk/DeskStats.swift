import Darwin
import Foundation
import IOKit.ps

/// Aggregate CPU ticks across all cores. Percent = busy delta / total delta between two reads.
func deskCpuTicks() -> (busy: UInt64, total: UInt64)? {
    var load = host_cpu_load_info()
    var n = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
    let r = withUnsafeMutablePointer(to: &load) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &n) }
    }
    guard r == KERN_SUCCESS else { return nil }
    let t = load.cpu_ticks  // (user, system, idle, nice)
    let busy = UInt64(t.0) + UInt64(t.1) + UInt64(t.3)
    return (busy, busy + UInt64(t.2))
}

func cpuPercent(_ a: (busy: UInt64, total: UInt64), _ b: (busy: UInt64, total: UInt64)) -> Double {
    guard b.total > a.total, b.busy >= a.busy else { return 0 }  // ponytail: 32-bit tick wrap just reads 0 for one sample
    return Double(b.busy - a.busy) / Double(b.total - a.total) * 100
}

/// "Memory Used" the way Activity Monitor counts it: app (internal − purgeable) + wired + compressed.
func memory() -> (used: UInt64, total: UInt64)? {
    var s = vm_statistics64()
    var n = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
    let r = withUnsafeMutablePointer(to: &s) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &n) }
    }
    guard r == KERN_SUCCESS else { return nil }
    let pages = UInt64(s.internal_page_count) - UInt64(s.purgeable_count) + UInt64(s.wire_count) + UInt64(s.compressor_page_count)
    return (pages * UInt64(vm_kernel_page_size), ProcessInfo.processInfo.physicalMemory)
}

func disk() -> (free: Int64, total: Int64)? {
    let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
    guard let free = v?.volumeAvailableCapacityForImportantUsage, let total = v?.volumeTotalCapacity else { return nil }
    return (free, Int64(total))
}

struct Battery: Equatable { var pct: Int; var charging: Bool; var plugged: Bool }

/// nil on Macs without a battery.
func battery() -> Battery? {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
    for ps in list {
        guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
              let cur = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
        return Battery(pct: cur * 100 / max, charging: d[kIOPSIsChargingKey] as? Bool ?? false,
                       plugged: d[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue)
    }
    return nil
}

/// Live numbers for the System DeskStats widget, refreshed every 2 s.
final class DeskStats: ObservableObject {
    static let shared = DeskStats()
    @Published var cpu = 0.0
    @Published var mem: (used: UInt64, total: UInt64) = (0, 1)
    @Published var disk: (free: Int64, total: Int64) = (0, 1)
    @Published var battery: Battery?
    private var last = deskCpuTicks()
    private var timer: Timer?

    func start() {
        guard timer == nil else { return }
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
    }

    private var diskAt = Date.distantPast
    func tick() {
        if let now = deskCpuTicks() {
            if let last { cpu = cpuPercent(last, now) }
            last = now
        }
        if let m = memory() { mem = m }
        if Date().timeIntervalSince(diskAt) > 30, let d = MacUtils.disk() { disk = d; diskAt = Date() }  // a filesystem query; barely changes
        battery = MacUtils.battery()
    }
}
