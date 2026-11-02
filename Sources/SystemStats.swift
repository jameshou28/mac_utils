import AppKit
import Darwin
import IOKit

// System stats: CPU, GPU, memory, disk. Sampled on a background queue every `stats.interval` seconds.
// Everything here works without root: Mach host stats, sysctl, and IOKit registry properties
// (IOAccelerator for the GPU, IOBlockStorageDriver for disk I/O). UI is in StatsUI.swift.

enum Metric: String, CaseIterable, Identifiable {
    case cpu, gpu, memory, disk
    var id: String { rawValue }
    var title: String { ["cpu": "CPU", "gpu": "GPU", "memory": "Memory", "disk": "Disk"][rawValue]! }
    var short: String { ["cpu": "CPU", "gpu": "GPU", "memory": "MEM", "disk": "SSD"][rawValue]! }
    var icon: String { ["cpu": "cpu", "gpu": "cube.transparent", "memory": "memorychip", "disk": "internaldrive"][rawValue]! }
    var defaultHex: String { ["cpu": "#0A84FF", "gpu": "#BF5AF2", "memory": "#30D158", "disk": "#FF9F0A"][rawValue]! }
    /// What the menu bar value shows. First = default.
    var choices: [(key: String, label: String)] {
        switch self {
        case .cpu: return [("total", "Total %"), ("user", "User %"), ("system", "System %"), ("load", "Load average (1 min)")]
        case .gpu: return [("util", "Utilization %"), ("memory", "Memory in use")]
        case .memory: return [("pct", "Used %"), ("used", "Used"), ("free", "Free"), ("swap", "Swap used")]
        case .disk: return [("pct", "Used %"), ("free", "Free space"), ("io", "Read / write speed")]
        }
    }

    // prefs: stats.<metric>.<key>
    func key(_ k: String) -> String { "stats.\(rawValue).\(k)" }
    private var d: UserDefaults { Prefs.d }
    var shows: Bool { d.object(forKey: key("show")) as? Bool ?? true }
    var style: String { d.string(forKey: key("style")) ?? "value" }  // value | graph | bar | graph+value | bar+value
    var label: String { d.string(forKey: key("label")) ?? "icon" }   // icon | name | stacked | none
    var choice: String { d.string(forKey: key("value")) ?? choices[0].key }
    var color: NSColor { NSColor(hex: d.string(forKey: key("color")) ?? "") ?? NSColor(hex: defaultHex)! }
    var alertAt: Int { d.object(forKey: key("alert")) as? Int ?? 90 }  // 0 = off
    var alertColor: NSColor { NSColor(hex: d.string(forKey: key("alertColor")) ?? "") ?? .systemRed }
    static let prefKeys = ["show", "style", "label", "value", "color", "alert", "alertColor"]
}

struct Volume: Hashable { let name: String, total: Int64, free: Int64 }

/// Current details (not kept in history).
struct Snapshot {
    var cores: [Double] = []  // per-core busy %
    var pCores = 0
    var cpuUser = 0.0, cpuSys = 0.0
    var load: [Double] = [0, 0, 0]
    var gpuName = "", gpuUtil = 0.0, gpuRenderer = 0.0, gpuTiler = 0.0, gpuMem: UInt64 = 0
    var memTotal = ProcessInfo.processInfo.physicalMemory
    var memApp: UInt64 = 0, memWired: UInt64 = 0, memCompressed: UInt64 = 0, memCached: UInt64 = 0
    var swapUsed: UInt64 = 0, swapTotal: UInt64 = 0
    var pressure: Int32 = 1  // 1 normal, 2 warning, 4 critical
    var volumes: [Volume] = []
    var diskRead = 0.0, diskWrite = 0.0  // bytes/s
    var diskReadTotal: UInt64 = 0, diskWriteTotal: UInt64 = 0

    var cpu: Double { cpuUser + cpuSys }
    var memUsed: UInt64 { memApp + memWired + memCompressed }
    var memPct: Double { memTotal > 0 ? Double(memUsed) / Double(memTotal) * 100 : 0 }
    var root: Volume? { volumes.first }
    var diskPct: Double { root.map { $0.total > 0 ? Double($0.total - $0.free) / Double($0.total) * 100 : 0 } ?? 0 }
    var pressureText: String { pressure >= 4 ? "Critical" : pressure >= 2 ? "Warning" : "Normal" }

    /// 0–100 value used for the bar, the alert threshold and the % choices.
    func percent(_ m: Metric) -> Double {
        switch m {
        case .cpu: return cpu
        case .gpu: return gpuUtil
        case .memory: return memPct
        case .disk: return diskPct
        }
    }
}

struct Sample { let t: Date, cpuUser: Double, cpuSys: Double, gpu: Double, mem: Double, read: Double, write: Double }

struct Proc: Identifiable {
    let pid: pid_t, name: String
    var cpu = 0.0, mem: UInt64 = 0, gpu = 0.0, read = 0.0, write = 0.0
    var id: pid_t { pid }
    func sortKey(_ m: Metric) -> Double {
        switch m {
        case .cpu: return cpu
        case .gpu: return gpu
        case .memory: return Double(mem)
        case .disk: return read + write
        }
    }
}

// MARK: - Formatting (covered by --selftest)

/// Short byte count for tight spaces: 512K, 3.4M, 12G, 1.25T.
func shortBytes(_ b: Double) -> String {
    let k = b / 1024, m = k / 1024, g = m / 1024
    if g >= 1000 { return String(format: "%.2fT", g / 1024) }
    if g >= 10 { return String(format: "%.0fG", g) }
    if g >= 1 { return String(format: "%.1fG", g) }
    if m >= 10 { return String(format: "%.0fM", m) }
    if m >= 1 { return String(format: "%.1fM", m) }
    return String(format: "%.0fK", k)
}

func bytes(_ b: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(b), countStyle: .memory) }
func diskBytes(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

/// Menu bar text for a metric's chosen value. "\n" = two stacked lines.
func valueText(_ m: Metric, _ choice: String, _ s: Snapshot) -> String {
    switch (m, choice) {
    case (.cpu, "user"): return "\(Int(s.cpuUser.rounded()))%"
    case (.cpu, "system"): return "\(Int(s.cpuSys.rounded()))%"
    case (.cpu, "load"): return String(format: "%.2f", s.load[0])
    case (.gpu, "memory"): return shortBytes(Double(s.gpuMem))
    case (.memory, "used"): return shortBytes(Double(s.memUsed))
    case (.memory, "free"): return shortBytes(Double(s.memTotal - min(s.memTotal, s.memUsed)))
    case (.memory, "swap"): return shortBytes(Double(s.swapUsed))
    case (.disk, "free"): return shortBytes(Double(s.root?.free ?? 0))
    case (.disk, "io"): return "R \(shortBytes(s.diskRead))\nW \(shortBytes(s.diskWrite))"
    default: return "\(Int(s.percent(m).rounded()))%"
    }
}

/// Per-core busy (user+system %) from two host_processor_info tick snapshots.
/// Ticks are [user, system, idle, nice] per core and wrap at UInt32.max.
func cpuUsage(prev: [[UInt32]], cur: [[UInt32]]) -> [(user: Double, sys: Double)] {
    guard prev.count == cur.count else { return cur.map { _ in (0, 0) } }
    return zip(prev, cur).map { p, c in
        let d = (0..<4).map { Double(c[$0] &- p[$0]) }
        let total = d.reduce(0, +)
        return total > 0 ? ((d[0] + d[3]) / total * 100, d[1] / total * 100) : (0, 0)
    }
}

// MARK: - Raw readers

func sysctlValue<T>(_ name: String, _ v: T) -> T {
    var v = v, size = MemoryLayout<T>.size
    return sysctlbyname(name, &v, &size, nil, 0) == 0 ? v : v
}

func cpuTicks() -> [[UInt32]] {
    var n: natural_t = 0, info: processor_info_array_t?, count: mach_msg_type_number_t = 0
    guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &n, &info, &count) == KERN_SUCCESS, let info else { return [] }
    defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(count) * vm_size_t(MemoryLayout<integer_t>.stride)) }
    let st = Int(CPU_STATE_MAX)
    return (0..<Int(n)).map { i in
        [CPU_STATE_USER, CPU_STATE_SYSTEM, CPU_STATE_IDLE, CPU_STATE_NICE].map { UInt32(bitPattern: info[i * st + Int($0)]) }
    }
}

/// Every IOKit service of a class, as property dictionaries (plus the entry, retained for the caller's block).
func ioServices(_ cls: String, _ body: (io_registry_entry_t, [String: Any]) -> Void) {
    var it: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &it) == KERN_SUCCESS else { return }
    defer { IOObjectRelease(it) }
    while case let s = IOIteratorNext(it), s != 0 {
        var props: Unmanaged<CFMutableDictionary>?
        if IORegistryEntryCreateCFProperties(s, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
           let d = props?.takeRetainedValue() as? [String: Any] { body(s, d) }
        IOObjectRelease(s)
    }
}

func ioProp(_ e: io_registry_entry_t, _ key: String) -> Any? {
    IORegistryEntryCreateCFProperty(e, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}

/// GPU time (ns) used so far per pid, from the accelerator's user clients ("pid 401, WindowServer").
func gpuTimes(_ accel: io_registry_entry_t) -> [pid_t: UInt64] {
    var out: [pid_t: UInt64] = [:], it: io_iterator_t = 0
    guard IORegistryEntryCreateIterator(accel, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &it) == KERN_SUCCESS else { return out }
    defer { IOObjectRelease(it) }
    while case let c = IOIteratorNext(it), c != 0 {
        defer { IOObjectRelease(c) }
        guard let creator = ioProp(c, "IOUserClientCreator") as? String, let usage = ioProp(c, "AppUsage") as? [[String: Any]],
              let pid = creator.split(separator: ",").first.flatMap({ pid_t($0.dropFirst(4)) }) else { continue }
        out[pid, default: 0] += usage.reduce(0) { $0 + (($1["accumulatedGPUTime"] as? NSNumber)?.uint64Value ?? 0) }
    }
    return out
}

func volumes() -> [Volume] {
    let keys: [URLResourceKey] = [.volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
    let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
    return urls.compactMap { u in
        guard let v = try? u.resourceValues(forKeys: Set(keys)), let total = v.volumeTotalCapacity, total > 0 else { return nil }
        // "important usage" matches Finder (counts purgeable space as free); not available on every volume
        let free = v.volumeAvailableCapacityForImportantUsage ?? Int64(v.volumeAvailableCapacity ?? 0)
        return Volume(name: u.path == "/" ? (v.volumeName ?? "Macintosh HD") : (v.volumeName ?? u.lastPathComponent), total: Int64(total), free: free)
    }
}

// MARK: - Sampler (confined to Stats.q)

final class Sampler {
    private var ticks: [[UInt32]] = []
    private var disk: (r: UInt64, w: UInt64, t: Date)?
    private var gpuPrev: (times: [pid_t: UInt64], t: Date)?
    private var ioPrev: (bytes: [pid_t: (UInt64, UInt64)], t: Date)?
    private var lastVolumes = Date.distantPast, vols: [Volume] = []

    func sample(procs wantProcs: Bool) -> (Snapshot, Sample, [Proc]?) {
        var s = Snapshot(), now = Date()
        // CPU
        let t = cpuTicks()
        let per = cpuUsage(prev: ticks, cur: t)
        ticks = t
        s.cores = per.map { $0.user + $0.sys }
        s.cpuUser = per.isEmpty ? 0 : per.map(\.user).reduce(0, +) / Double(per.count)
        s.cpuSys = per.isEmpty ? 0 : per.map(\.sys).reduce(0, +) / Double(per.count)
        s.pCores = Int(sysctlValue("hw.perflevel0.logicalcpu", Int32(0)))
        var la = [0.0, 0, 0]
        if getloadavg(&la, 3) == 3 { s.load = la }

        // GPU
        var gpuNow: [pid_t: UInt64] = [:]
        ioServices("IOAccelerator") { e, d in
            guard let perf = d["PerformanceStatistics"] as? [String: Any] else { return }
            s.gpuName = d["model"] as? String ?? "GPU"
            s.gpuUtil = (perf["Device Utilization %"] as? NSNumber)?.doubleValue ?? 0
            s.gpuRenderer = (perf["Renderer Utilization %"] as? NSNumber)?.doubleValue ?? 0
            s.gpuTiler = (perf["Tiler Utilization %"] as? NSNumber)?.doubleValue ?? 0
            s.gpuMem = (perf["In use system memory"] as? NSNumber)?.uint64Value ?? 0
            if wantProcs { gpuNow.merge(gpuTimes(e), uniquingKeysWith: +) }
        }

        // Memory (Activity Monitor's definition: app + wired + compressed)
        var vm = vm_statistics64_data_t()
        var cnt = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        if withUnsafeMutablePointer(to: &vm, { $0.withMemoryRebound(to: integer_t.self, capacity: Int(cnt)) {
            host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &cnt) } }) == KERN_SUCCESS {
            let page = UInt64(vm_kernel_page_size)
            s.memApp = UInt64(vm.internal_page_count - min(vm.internal_page_count, vm.purgeable_count)) * page
            s.memWired = UInt64(vm.wire_count) * page
            s.memCompressed = UInt64(vm.compressor_page_count) * page
            s.memCached = UInt64(vm.external_page_count + vm.purgeable_count) * page
        }
        let swap = sysctlValue("vm.swapusage", xsw_usage())
        s.swapUsed = swap.xsu_used
        s.swapTotal = swap.xsu_total
        s.pressure = sysctlValue("kern.memorystatus_vm_pressure_level", Int32(1))

        // Disk: capacity every 30s (it barely moves), I/O every tick
        if now.timeIntervalSince(lastVolumes) > 30 { vols = volumes(); lastVolumes = now }
        s.volumes = vols
        var r: UInt64 = 0, w: UInt64 = 0
        ioServices("IOBlockStorageDriver") { _, d in
            guard let st = d["Statistics"] as? [String: Any] else { return }
            r += (st["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
            w += (st["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
        }
        if let disk, now > disk.t {
            let dt = now.timeIntervalSince(disk.t)
            s.diskRead = Double(r &- disk.r) / dt
            s.diskWrite = Double(w &- disk.w) / dt
        }
        disk = (r, w, now)
        s.diskReadTotal = r
        s.diskWriteTotal = w

        let sample = Sample(t: now, cpuUser: s.cpuUser, cpuSys: s.cpuSys, gpu: s.gpuUtil, mem: s.memPct, read: s.diskRead, write: s.diskWrite)
        return (s, sample, wantProcs ? processes(gpu: gpuNow, now: now) : nil)
    }

    /// All processes: CPU % and RSS from `ps` (covers other users' processes too),
    /// footprint + disk I/O from proc_pid_rusage (own processes only), GPU % from accelerator user clients.
    private func processes(gpu: [pid_t: UInt64], now: Date) -> [Proc] {
        // ponytail: ps %cpu is the kernel's decayed average, not an exact per-interval delta; fine for a top list
        let ps = Process(), pipe = Pipe()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-Aceo", "pid=,pcpu=,rss=,comm="]
        ps.standardOutput = pipe
        guard (try? ps.run()) != nil else { return [] }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        ps.waitUntilExit()
        var io: [pid_t: (UInt64, UInt64)] = [:]
        let gdt = gpuPrev.map { now.timeIntervalSince($0.t) } ?? 0
        let iodt = ioPrev.map { now.timeIntervalSince($0.t) } ?? 0
        var list: [Proc] = out.split(separator: "\n").compactMap { line in
            let f = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard f.count == 4, let pid = pid_t(f[0]) else { return nil }
            var p = Proc(pid: pid, name: String(f[3]), cpu: Double(f[1]) ?? 0, mem: (UInt64(f[2]) ?? 0) * 1024)
            var ri = rusage_info_v4()
            let ok = withUnsafeMutablePointer(to: &ri) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            } == 0
            if ok {
                p.mem = ri.ri_phys_footprint  // what Activity Monitor's Memory column shows
                io[pid] = (ri.ri_diskio_bytesread, ri.ri_diskio_byteswritten)
                if iodt > 0, let prev = ioPrev?.bytes[pid] {
                    p.read = Double(ri.ri_diskio_bytesread &- prev.0) / iodt
                    p.write = Double(ri.ri_diskio_byteswritten &- prev.1) / iodt
                }
            }
            if gdt > 0, let g = gpu[pid], let prev = gpuPrev?.times[pid], g >= prev {
                p.gpu = min(100, Double(g - prev) / (gdt * 1e9) * 100)
            }
            return p
        }
        gpuPrev = (gpu, now)
        ioPrev = (io, now)
        // ps -c gives a 16-char process name; prefer the app's display name when there is one
        for i in list.indices {
            if let app = NSRunningApplication(processIdentifier: list[i].pid), let n = app.localizedName {
                list[i] = Proc(pid: list[i].pid, name: n, cpu: list[i].cpu, mem: list[i].mem, gpu: list[i].gpu, read: list[i].read, write: list[i].write)
            }
        }
        return list
    }
}

// MARK: - Shared store

final class Stats: ObservableObject {
    static let shared = Stats()
    @Published private(set) var snap = Snapshot()
    @Published private(set) var history: [Sample] = []
    @Published private(set) var procs: [Proc] = []
    var onUpdate: () -> Void = {}
    static let maxHistory: TimeInterval = 3600

    private let q = DispatchQueue(label: "menubarai.stats")
    private let sampler = Sampler()
    private var timer: Timer?
    private var interval = 0.0
    private var watchers = 0  // open dropdowns / settings pages; processes are only listed while > 0

    static var intervalPref: Double { Prefs.d.object(forKey: "stats.interval") as? Double ?? 2 }

    init() {
        reschedule()
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            if Stats.intervalPref != self?.interval { self?.reschedule() }
        }
    }

    private func reschedule() {
        interval = Stats.intervalPref
        timer?.invalidate()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)  // keep ticking while a menu is open
        timer = t
        tick()
    }

    func watch(_ on: Bool) {
        watchers = max(0, watchers + (on ? 1 : -1))
        if on && watchers == 1 { tick() }
    }

    func tick() {
        let wantProcs = watchers > 0
        q.async { [sampler] in
            let (s, sample, ps) = sampler.sample(procs: wantProcs)
            DispatchQueue.main.async {
                self.snap = s
                self.history.append(sample)
                if let first = self.history.first, sample.t.timeIntervalSince(first.t) > Stats.maxHistory {
                    self.history.removeFirst(self.history.prefixCount { sample.t.timeIntervalSince($0.t) > Stats.maxHistory })
                }
                if let ps { self.procs = ps }
                self.onUpdate()
            }
        }
    }

    func top(_ m: Metric, _ n: Int) -> [Proc] {
        Array(procs.sorted { $0.sortKey(m) > $1.sortKey(m) }.prefix(n))
    }
}

extension Array {
    func prefixCount(_ pred: (Element) -> Bool) -> Int { firstIndex { !pred($0) } ?? count }
}
