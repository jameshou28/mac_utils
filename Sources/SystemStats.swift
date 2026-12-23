import AppKit
import Darwin
import IOKit
import SystemConfiguration

// System stats: CPU, GPU, memory, disk, network. Sampled on a background queue every `stats.interval` seconds.
// Everything here works without root: Mach host stats, sysctl, and IOKit registry properties
// (IOAccelerator for the GPU, IOBlockStorageDriver for disk I/O). UI is in StatsUI.swift.

enum Metric: String, CaseIterable, Identifiable {
    case cpu, gpu, memory, disk, network
    var id: String { rawValue }
    var title: String { ["cpu": "CPU", "gpu": "GPU", "memory": "Memory", "disk": "Disk", "network": "Network"][rawValue]! }
    var short: String { ["cpu": "CPU", "gpu": "GPU", "memory": "MEM", "disk": "SSD", "network": "NET"][rawValue]! }
    var icon: String { ["cpu": "cpu", "gpu": "cube.transparent", "memory": "memorychip", "disk": "internaldrive", "network": "network"][rawValue]! }
    /// What the menu bar value shows. First = default.
    var choices: [(key: String, label: String)] {
        switch self {
        case .cpu: return [("total", "Total %"), ("user", "User %"), ("system", "System %"), ("load", "Load average (1 min)")]
        case .gpu: return [("util", "Utilization %"), ("memory", "Memory in use")]
        case .memory: return [("pct", "Used %"), ("used", "Used"), ("free", "Free"), ("swap", "Swap used")]
        case .disk: return [("pct", "Used %"), ("free", "Free space"), ("io", "Read / write speed")]
        case .network: return [("io", "Download / upload"), ("down", "Download"), ("up", "Upload")]
        }
    }
    /// Shown as bytes/s rather than a percentage (charts, graphs, top processes).
    var isRate: Bool { self == .disk || self == .network }

    // prefs: stats.<metric>.<key>
    func key(_ k: String) -> String { "stats.\(rawValue).\(k)" }
    private var d: UserDefaults { Prefs.d }
    var shows: Bool { d.object(forKey: key("show")) as? Bool ?? true }
    /// Off = not sampled at all (Settings › <metric> › Track). Its menu bar item is removed too.
    var enabled: Bool { d.object(forKey: key("enabled")) as? Bool ?? true }
    var style: String { d.string(forKey: key("style")) ?? "value" }  // value | graph | bar | graph+value | bar+value
    var label: String { d.string(forKey: key("label")) ?? "icon" }   // icon | name | stacked | none
    var choice: String { d.string(forKey: key("value")) ?? choices[0].key }
    /// Own color if picked on its page, else the app accent.
    var color: NSColor { NSColor(hex: d.string(forKey: key("color")) ?? "") ?? accentNS }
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
    var netIn = 0.0, netOut = 0.0  // bytes/s, all physical interfaces
    var netInTotal: UInt64 = 0, netOutTotal: UInt64 = 0
    var netIface = "", netIP: String?, netRouter: String?

    var cpu: Double { min(100, cpuUser + cpuSys) }  // per-core sums can round a hair past 100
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
        case .network: return 0  // ponytail: no natural 100%; bars/highlight stay empty for network
        }
    }
}

struct Sample { let t: Date, on: Set<Metric> /* metrics with a real reading; the rest are 0 */, cpuUser: Double, cpuSys: Double, gpu: Double, mem: Double, read: Double, write: Double, netIn: Double, netOut: Double }

struct Proc: Identifiable {
    let pid: pid_t, name: String
    var cpu = 0.0, mem: UInt64 = 0, gpu = 0.0, read = 0.0, write = 0.0, netIn = 0.0, netOut = 0.0
    var id: pid_t { pid }
    func sortKey(_ m: Metric) -> Double {
        switch m {
        case .cpu: return cpu
        case .gpu: return gpu
        case .memory: return Double(mem)
        case .disk: return read + write
        case .network: return netIn + netOut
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
    case (.network, "down"): return "↓\(shortBytes(s.netIn))"
    case (.network, "up"): return "↑\(shortBytes(s.netOut))"
    case (.network, _): return "↓ \(shortBytes(s.netIn))\n↑ \(shortBytes(s.netOut))"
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

/// Registry entries of a class, matched once and kept (the full property copy `ioServices` makes costs ~100× a single
/// property read). Re-matched when a read fails or the set changes (an external disk or eGPU plugged in).
final class IOEntries {
    let cls: String
    private(set) var entries: [io_registry_entry_t] = []
    private var matchedAt = Date.distantPast
    init(_ cls: String) { self.cls = cls }
    deinit { entries.forEach { IOObjectRelease($0) } }

    /// `body` returns false for an entry that's gone stale; the set is then matched again for the next call.
    func each(_ body: (io_registry_entry_t) -> Bool) {
        if entries.isEmpty || Date().timeIntervalSince(matchedAt) > 60 { rematch() }  // hot-plug: refresh once a minute
        var stale = false
        for e in entries where !body(e) { stale = true }
        if stale { matchedAt = .distantPast }
    }
    private func rematch() {
        entries.forEach { IOObjectRelease($0) }
        entries = []
        matchedAt = Date()
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &it) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(it) }
        while case let s = IOIteratorNext(it), s != 0 { entries.append(s) }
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

/// Physical interfaces only: Wi-Fi/Ethernet (en*) and cellular (pdp_ip*). VPN tunnels (utun*) would count traffic twice.
func countsAsNetwork(_ ifname: String) -> Bool { ifname.hasPrefix("en") || ifname.hasPrefix("pdp_ip") }

/// Bytes received/sent since boot on physical interfaces (64-bit counters from NET_RT_IFLIST2, no root).
func interfaceBytes() -> (rx: UInt64, tx: UInt64) {
    var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
    var len = 0
    guard sysctl(&mib, 6, nil, &len, nil, 0) == 0, len > 0 else { return (0, 0) }
    var buf = [UInt8](repeating: 0, count: len)
    guard sysctl(&mib, 6, &buf, &len, nil, 0) == 0 else { return (0, 0) }
    var rx: UInt64 = 0, tx: UInt64 = 0, i = 0
    buf.withUnsafeBytes { p in
        while i + MemoryLayout<if_msghdr>.size <= len {
            let h = p.loadUnaligned(fromByteOffset: i, as: if_msghdr.self)
            if Int32(h.ifm_type) == RTM_IFINFO2 {
                let m = p.loadUnaligned(fromByteOffset: i, as: if_msghdr2.self)
                // the name is in the link-level address right after the header (if_indextoname is a syscall per interface)
                let sdl = i + MemoryLayout<if_msghdr2>.size
                var name = ""
                if sdl + MemoryLayout<sockaddr_dl>.size <= len {
                    let a = p.loadUnaligned(fromByteOffset: sdl, as: sockaddr_dl.self)
                    let n = Int(a.sdl_nlen), at = sdl + MemoryLayout<sockaddr_dl>.offset(of: \sockaddr_dl.sdl_data)!
                    if n > 0, at + n <= len { name = String(decoding: UnsafeRawBufferPointer(rebasing: p[at..<at + n]), as: UTF8.self) }
                }
                if countsAsNetwork(name) {
                    rx += m.ifm_data.ifi_ibytes
                    tx += m.ifm_data.ifi_obytes
                }
            }
            guard h.ifm_msglen > 0 else { break }
            i += Int(h.ifm_msglen)
        }
    }
    return (rx, tx)
}

/// Primary interface + router from the system configuration store.
private let netStore = SCDynamicStoreCreate(nil, "MacUtils" as CFString, nil, nil)  // one session, reused every tick
func primaryNetwork() -> (iface: String, router: String?) {
    guard let st = netStore,
          let d = SCDynamicStoreCopyValue(st, "State:/Network/Global/IPv4" as CFString) as? [String: Any] else { return ("", nil) }
    return (d["PrimaryInterface"] as? String ?? "", d["Router"] as? String)
}

/// One `nettop -x` CSV row ("time,name.pid,bytes_in,bytes_out,") → pid and cumulative bytes.
func parseNettopRow(_ line: Substring) -> (pid: pid_t, rx: UInt64, tx: UInt64)? {
    let f = line.split(separator: ",", omittingEmptySubsequences: false)
    guard f.count >= 4, let dot = f[1].lastIndex(of: "."), let pid = pid_t(f[1][f[1].index(after: dot)...]),
          let rx = UInt64(f[2]), let tx = UInt64(f[3]) else { return nil }
    return (pid, rx, tx)
}

/// `nettop -L 2 -s 1` output (two blocks of "time,name.pid,bytes_in,bytes_out,") → per-pid bytes/s between them.
func nettopRates(_ out: String) -> [pid_t: (Double, Double)] {
    var blocks: [[pid_t: (UInt64, UInt64)]] = []
    for line in out.split(separator: "\n") {
        if line.hasPrefix("time,") { blocks.append([:]); continue }
        guard !blocks.isEmpty, let r = parseNettopRow(line) else { continue }
        let o = blocks[blocks.count - 1][r.pid] ?? (0, 0)
        blocks[blocks.count - 1][r.pid] = (o.0 + r.rx, o.1 + r.tx)
    }
    guard blocks.count >= 2 else { return [:] }
    return netRates(prev: blocks[blocks.count - 2], cur: blocks[blocks.count - 1], dt: 1)  // -s 1
}

/// Per-process network speed. The only public source is `nettop`. Streaming it (it needs a pty to flush) cost ~146% CPU,
/// so instead one short run (two samples 1 s apart; ~1.5 s CPU over ~5 s) at most every 10 s, only while a Network
/// view is open. Rates are dropped once nobody asks for them.
final class NetTop {
    private let lock = NSLock()
    private var rates: [pid_t: (Double, Double)] = [:]
    private var running = false, lastRun = Date.distantPast

    /// Call each stats tick while a Network view is open.
    func refreshIfNeeded() {
        lock.lock(); defer { lock.unlock() }
        guard !running, Date().timeIntervalSince(lastRun) >= 10 else { return }
        running = true
        lastRun = Date()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let r = nettopRates(output("/usr/bin/nettop", ["-P", "-x", "-J", "bytes_in,bytes_out", "-L", "2", "-s", "1"]))
            guard let self else { return }
            self.lock.lock(); self.rates = r; self.running = false; self.lock.unlock()
        }
    }
    func clear() { lock.lock(); rates = [:]; lastRun = .distantPast; lock.unlock() }
    func rate(_ pid: pid_t) -> (Double, Double)? { lock.lock(); defer { lock.unlock() }; return rates[pid] }
}

/// Bytes/s per pid between two cumulative snapshots (pids that are new or whose counters went backwards are skipped).
func netRates(prev: [pid_t: (UInt64, UInt64)], cur: [pid_t: (UInt64, UInt64)], dt: Double) -> [pid_t: (Double, Double)] {
    var out: [pid_t: (Double, Double)] = [:]
    for (pid, c) in cur {
        guard let p = prev[pid], c.0 >= p.0, c.1 >= p.1 else { continue }
        out[pid] = (Double(c.0 - p.0) / dt, Double(c.1 - p.1) / dt)
    }
    return out
}

// MARK: - Sampler (confined to Stats.q)

final class Sampler {
    private var ticks: [[UInt32]] = []
    private var disk: (r: UInt64, w: UInt64, t: Date)?
    private var net: (rx: UInt64, tx: UInt64, t: Date)?
    let netTop = NetTop()
    private var gpuPrev: (times: [pid_t: UInt64], t: Date)?
    private var ioPrev: (bytes: [pid_t: (UInt64, UInt64)], t: Date)?
    private var lastVolumes = Date.distantPast, vols: [Volume] = []
    private let accel = IOEntries("IOAccelerator"), blocks = IOEntries("IOBlockStorageDriver")
    private lazy var pCores = Int(sysctlValue("hw.perflevel0.logicalcpu", Int32(0)))  // constant
    private var gpuName: String?

    /// Sampling stopped: the next reading starts a new baseline instead of averaging over the time in between.
    func forget() { ticks = []; disk = nil; net = nil }

    func sample(procs wantProcs: Bool, net wantNet: Bool = false, metrics on: Set<Metric> = Set(Metric.allCases)) -> (Snapshot, Sample, [Proc]?) {
        var s = Snapshot(), now = Date()
        // CPU
        let t = on.contains(.cpu) || wantProcs ? cpuTicks() : []
        var read = wantProcs ? on.union([.cpu, .gpu]) : on
        if ticks.isEmpty { read.remove(.cpu) }  // nothing to compare with yet (first read, or CPU was hidden): not a real 0%
        let per = cpuUsage(prev: ticks, cur: t)
        ticks = t
        s.cores = per.map { $0.user + $0.sys }
        s.cpuUser = per.isEmpty ? 0 : per.map(\.user).reduce(0, +) / Double(per.count)
        s.cpuSys = per.isEmpty ? 0 : per.map(\.sys).reduce(0, +) / Double(per.count)
        s.pCores = pCores
        var la = [0.0, 0, 0]
        if getloadavg(&la, 3) == 3 { s.load = la }

        // GPU
        var gpuNow: [pid_t: UInt64] = [:]
        if on.contains(.gpu) || wantProcs { accel.each { e in
            guard let perf = ioProp(e, "PerformanceStatistics") as? [String: Any] else { return true }  // skip, don't retry (would count twice)
            if gpuName == nil { gpuName = ioProp(e, "model") as? String ?? "GPU" }
            s.gpuName = gpuName ?? "GPU"
            s.gpuUtil = (perf["Device Utilization %"] as? NSNumber)?.doubleValue ?? 0
            s.gpuRenderer = (perf["Renderer Utilization %"] as? NSNumber)?.doubleValue ?? 0
            s.gpuTiler = (perf["Tiler Utilization %"] as? NSNumber)?.doubleValue ?? 0
            s.gpuMem = (perf["In use system memory"] as? NSNumber)?.uint64Value ?? 0
            if wantProcs { gpuNow.merge(gpuTimes(e), uniquingKeysWith: +) }
            return true
        } }

        // Memory (Activity Monitor's definition: app + wired + compressed)
        var vm = vm_statistics64_data_t()
        var cnt = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        if on.contains(.memory), withUnsafeMutablePointer(to: &vm, { $0.withMemoryRebound(to: integer_t.self, capacity: Int(cnt)) {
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

        // Disk: capacity every 5 min, I/O every tick
        if on.contains(.disk) {
        if now.timeIntervalSince(lastVolumes) > 300 { vols = volumes(); lastVolumes = now }  // "important usage" sizes purgeable space via CacheDelete: slow, and free space barely moves
        s.volumes = vols
        var r: UInt64 = 0, w: UInt64 = 0
        var rr: UInt64 = 0, ww: UInt64 = 0
        blocks.each { e in
            guard let st = ioProp(e, "Statistics") as? [String: Any] else { return true }  // some drivers have none
            rr += (st["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
            ww += (st["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
            return true
        }
        r = rr; w = ww
        if let disk, now > disk.t {
            let dt = now.timeIntervalSince(disk.t)
            s.diskRead = Double(r &- disk.r) / dt
            s.diskWrite = Double(w &- disk.w) / dt
        } else { read.remove(.disk) }  // no baseline yet, as for CPU
        disk = (r, w, now)
        s.diskReadTotal = r
        s.diskWriteTotal = w
        } else { disk = nil }

        // Network: interface counters every tick
        if on.contains(.network) {
        let nb = interfaceBytes()
        if let net, now > net.t, nb.rx >= net.rx, nb.tx >= net.tx {
            let dt = now.timeIntervalSince(net.t)
            s.netIn = Double(nb.rx - net.rx) / dt
            s.netOut = Double(nb.tx - net.tx) / dt
        } else { read.remove(.network) }
        net = (nb.rx, nb.tx, now)
        s.netInTotal = nb.rx
        s.netOutTotal = nb.tx
        let pn = primaryNetwork()
        s.netIface = pn.iface
        s.netRouter = pn.router
        s.netIP = pn.iface.isEmpty ? nil : ipv4(pn.iface)
        } else { net = nil }
        if wantNet { netTop.refreshIfNeeded() } else { netTop.clear() }

        let sample = Sample(t: now, on: read, cpuUser: s.cpuUser, cpuSys: s.cpuSys, gpu: s.gpuUtil, mem: s.memPct, read: s.diskRead, write: s.diskWrite,
                            netIn: s.netIn, netOut: s.netOut)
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
            if let n = netTop.rate(pid) { p.netIn = n.0; p.netOut = n.1 }
            if gdt > 0, let g = gpu[pid], let prev = gpuPrev?.times[pid], g >= prev {
                p.gpu = min(100, Double(g - prev) / (gdt * 1e9) * 100)
            }
            return p
        }
        gpuPrev = (gpu, now)
        ioPrev = (io, now)
        // ps -c gives a 16-char process name; prefer the app's display name when there is one
        let names = Dictionary(NSWorkspace.shared.runningApplications.compactMap { a in a.localizedName.map { (a.processIdentifier, $0) } },
                               uniquingKeysWith: { a, _ in a })  // one snapshot, not a lookup per pid
        for i in list.indices {
            if let n = names[list[i].pid] {
                list[i] = Proc(pid: list[i].pid, name: n, cpu: list[i].cpu, mem: list[i].mem, gpu: list[i].gpu, read: list[i].read, write: list[i].write,
                               netIn: list[i].netIn, netOut: list[i].netOut)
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
    private var menuMetrics: [Metric] = []  // open stats dropdowns (NSMenu open/close always pair up)
    /// Stats page currently on screen (Settings open on it), set by App. Checked each tick, so nothing can leak.
    var visiblePage: () -> Metric? = { nil }
    var wantProcs: Bool { !menuMetrics.isEmpty || visiblePage() != nil }
    var wantNet: Bool { menuMetrics.contains(.network) || visiblePage() == .network }

    static var intervalPref: Double { Prefs.d.object(forKey: "stats.interval") as? Double ?? 2 }

    init() {
        reschedule()
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            if Stats.intervalPref != self.interval { self.reschedule() } else if self.timer == nil { self.tick() }  // an item added
        }
    }

    private func reschedule() {
        interval = Stats.intervalPref
        timer?.invalidate()
        timer = nil
        tick()  // starts the timer if anything is on screen
    }

    /// Metrics something shows right now: a menu bar item, an open dropdown, or the Settings page. Nothing else reads
    /// Stats, so with none of these the sampler doesn't run at all (a hidden metric's graph starts when it's shown).
    private var needed: Set<Metric> {
        var m = Set(MenuBar.order.compactMap { Metric(rawValue: $0.rawValue) }.filter(\.enabled))
        m.formUnion(menuMetrics)
        if let p = visiblePage() { m.insert(p) }
        return m
    }

    /// A stats dropdown opened/closed (`m` = its metric; Battery's energy list passes .cpu).
    func watch(_ m: Metric, _ on: Bool) {
        if on { menuMetrics.append(m) } else if let i = menuMetrics.firstIndex(of: m) { menuMetrics.remove(at: i) }
        if on { tick() }
    }

    func tick() {
        let on = needed
        guard !on.isEmpty else { timer?.invalidate(); timer = nil; q.async { [sampler] in sampler.forget() }; return }
        if timer == nil {
            let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.tick() }
            t.tolerance = interval * 0.1
            RunLoop.main.add(t, forMode: .common)  // keep ticking while a menu is open
            timer = t
        }
        let procs = wantProcs, net = wantNet
        q.async { [sampler] in
            let (s, sample, ps) = sampler.sample(procs: procs, net: net, metrics: on)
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
