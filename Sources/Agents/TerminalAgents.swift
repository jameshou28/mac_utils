import Darwin
import Foundation

/// Read-only discovery of existing terminal CLIs. Never starts an agent or sends terminal input.
enum TerminalAgents {
    static func identity(_ pid: Int32) -> (tty: String, started: Date)? {
        var process = kinfo_proc(), length = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var bsd = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.stride
        guard sysctl(&mib, 4, &process, &length, nil, 0) == 0, length > 0,
              proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, Int32(size)) == size,
              bsd.pbi_uid == getuid(), let device = devname(process.kp_eproc.e_tdev, S_IFCHR) else { return nil }
        let tty = String(cString: device)
        guard tty.hasPrefix("tty") else { return nil }
        return ("/dev/" + tty, Date(timeIntervalSince1970: Double(bsd.pbi_start_tvsec) + Double(bsd.pbi_start_tvusec) / 1_000_000))
    }
    static func executable(_ pid: Int32) -> String? {
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        let value = String(cString: path)
        return FileManager.default.isExecutableFile(atPath: value) ? value : nil
    }
    struct ProcessRow: Equatable {
        var pid: Int32
        var parent: Int32
        var uid: UInt32
        var tty: String
        var executable: String
        var provider: AgentProvider? {
            guard tty.hasPrefix("tty"), !executable.contains("/app-server-daemon/") else { return nil }
            let name = executable.hasPrefix("codex ") ? "codex" : executable.hasPrefix("claude ") ? "claude" : URL(fileURLWithPath: executable).lastPathComponent
            switch name {
            case "claude": return .claude
            case "codex": return .codex
            default: return nil
            }
        }
    }
    static func parse(_ output: String, uid: UInt32) -> [ProcessRow] {
        let rows = output.split(separator: "\n").compactMap { line -> ProcessRow? in
            let parts = line.split(maxSplits: 4, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
            guard parts.count == 5, let pid = Int32(parts[0]), pid > 1,
                  let parent = Int32(parts[1]), let owner = UInt32(parts[2]) else { return nil }
            return ProcessRow(pid: pid, parent: parent, uid: owner, tty: String(parts[3]), executable: String(parts[4]).trimmingCharacters(in: .whitespaces))
        }
        let byPID = Dictionary(rows.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        return rows.filter { row in
            guard row.uid == uid, let provider = row.provider else { return false }
            var parent = row.parent
            // Node/shims may wrap a CLI; show its outer terminal process once.
            for _ in 0..<30 {
                if parent == getpid() { return false }
                guard let ancestor = byPID[parent] else { break }
                if ancestor.uid == uid && ancestor.provider == provider && ancestor.tty == row.tty { return false }
                if ancestor.parent == parent { break }
                parent = ancestor.parent
            }
            return true
        }
    }
    static func read() -> [Session] {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,ppid=,uid=,tty=,comm="]
        process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return [] }
        return parse(String(decoding: data, as: UTF8.self), uid: getuid()).compactMap { row in
            guard let provider = row.provider, alive(row.pid) else { return nil }
            var info = proc_vnodepathinfo()
            let size = MemoryLayout<proc_vnodepathinfo>.stride
            let cwd: String
            if proc_pidinfo(row.pid, PROC_PIDVNODEPATHINFO, 0, &info, Int32(size)) == size {
                cwd = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { bytes in
                    String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
                }
            } else { cwd = "" }
            var bsd = proc_bsdinfo()
            let bsdSize = MemoryLayout<proc_bsdinfo>.stride
            let started = proc_pidinfo(row.pid, PROC_PIDTBSDINFO, 0, &bsd, Int32(bsdSize)) == bsdSize
                ? Date(timeIntervalSince1970: Double(bsd.pbi_start_tvsec) + Double(bsd.pbi_start_tvusec) / 1_000_000) : Date.distantPast
            return Session(id: "terminal:\(provider.rawValue):\(row.pid)", pid: row.pid,
                           name: cwd.isEmpty ? provider.title + " terminal" : URL(fileURLWithPath: cwd).lastPathComponent,
                           cwd: cwd, account: provider.title, status: "running", waitingFor: nil, since: started,
                           agent: provider.title, terminalTTY: "/dev/" + row.tty)
        }
    }
}
