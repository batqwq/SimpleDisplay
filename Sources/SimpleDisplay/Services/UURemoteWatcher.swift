import CoreGraphics
import Darwin
import Foundation

struct UURemoteProbeState: Equatable {
    var serverPID: pid_t?
    var serverRunning: Bool { serverPID != nil }
    var isStreaming: Bool
    var cpuPercent: Double
    var udpSocketCount: Int
    var hasDirectPeer: Bool
}

/// Polls local `UURemoteServer` process & stream activity without spawning subprocesses
/// or requiring elevated privileges. Debounces connect/disconnect edges before invoking
/// `onConnectionChanged`.
@MainActor
final class UURemoteWatcher {
    var onStateUpdated: ((UURemoteProbeState) -> Void)?
    var onConnectionChanged: ((Bool) -> Void)?

    private(set) var currentState = UURemoteProbeState(
        serverPID: nil,
        isStreaming: false,
        cpuPercent: 0,
        udpSocketCount: 0,
        hasDirectPeer: false
    )

    private var timer: Timer?
    private var lastPID: pid_t?
    private var lastCPUTimeNs: UInt64 = 0
    private var lastSampleDate: Date?

    private var debouncedConnected: Bool = false
    private var consecutiveActive: Int = 0
    private var consecutiveIdle: Int = 0

    private let connectPolls = 1
    private let disconnectPolls = 3

    func start() {
        guard timer == nil else { return }
        poll()
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.poll()
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func resetConnectionEdge(to connected: Bool) {
        debouncedConnected = connected
        consecutiveActive = 0
        consecutiveIdle = 0
    }

    func poll() {
        let now = Date()
        let pid = findUURemoteServerPID()

        var cpuPct = 0.0
        var udpCount = 0
        var directPeer = false

        if let pid {
            if let totalNs = taskTotalCPUNanoseconds(pid: pid) {
                if lastPID == pid, let prevDate = lastSampleDate {
                    let dtNs = now.timeIntervalSince(prevDate) * 1_000_000_000.0
                    if dtNs > 100_000_000, totalNs >= lastCPUTimeNs {
                        cpuPct = Double(totalNs - lastCPUTimeNs) / dtNs * 100.0
                    }
                }
                lastPID = pid
                lastCPUTimeNs = totalNs
                lastSampleDate = now
            }
            let sockets = inspectSockets(pid: pid)
            udpCount = sockets.udpCount
            directPeer = sockets.hasDirectPeer
        } else {
            lastPID = nil
            lastCPUTimeNs = 0
            lastSampleDate = nil
        }

        let nvencFresh = isFileRecentlyModified("/tmp/nvencvt-stats.log", within: 5.0, now: now)
        let streamerLogPath = "/Users/Shared/UURemote/\(getuid())/com.netease.uuremote.server/Logs/Streamer/streamer_log_controlled.slog"
        let streamerLogFresh = isFileRecentlyModified(streamerLogPath, within: 8.0, now: now)
        let overlayVisible = hasUURemoteServerWindow()

        let activeSample: Bool
        if pid == nil {
            activeSample = false
        } else if nvencFresh || directPeer || overlayVisible {
            activeSample = true
        } else {
            activeSample = cpuPct >= 2.0 && (udpCount >= 2 || streamerLogFresh)
        }

        if activeSample {
            consecutiveActive += 1
            consecutiveIdle = 0
            if !debouncedConnected && consecutiveActive >= connectPolls {
                debouncedConnected = true
                onConnectionChanged?(true)
            }
        } else {
            consecutiveIdle += 1
            consecutiveActive = 0
            let neededIdle = (pid == nil) ? 1 : disconnectPolls
            if debouncedConnected && consecutiveIdle >= neededIdle {
                debouncedConnected = false
                onConnectionChanged?(false)
            }
        }

        let state = UURemoteProbeState(
            serverPID: pid,
            isStreaming: debouncedConnected || activeSample,
            cpuPercent: cpuPct,
            udpSocketCount: udpCount,
            hasDirectPeer: directPeer
        )
        if state != currentState {
            currentState = state
            onStateUpdated?(state)
        }
    }

    // MARK: - Low-overhead Darwin Probes

    private func findUURemoteServerPID() -> pid_t? {
        let estimated = proc_listallpids(nil, 0)
        guard estimated > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(estimated) + 64)
        let byteCount = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard byteCount > 0 else { return nil }
        let count = Int(byteCount) / MemoryLayout<pid_t>.size
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))

        for i in 0..<count {
            let pid = pids[i]
            guard pid > 0 else { continue }
            let len = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
            if len > 0 {
                let path = String(cString: pathBuf)
                if path.hasSuffix("/UURemoteServer") {
                    return pid
                }
            }
        }
        return nil
    }

    private func taskTotalCPUNanoseconds(pid: pid_t) -> UInt64? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        let res = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size)
        guard res == size else { return nil }

        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        let numer = UInt64(max(tb.numer, 1))
        let denom = UInt64(max(tb.denom, 1))
        let raw = info.pti_total_user &+ info.pti_total_system
        return (raw / denom) * numer + ((raw % denom) * numer) / denom
    }

    private func inspectSockets(pid: pid_t) -> (udpCount: Int, hasDirectPeer: Bool) {
        let fdSize = MemoryLayout<proc_fdinfo>.size
        let bufBytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bufBytes > 0 else { return (0, false) }

        let capacity = Int(bufBytes) / fdSize + 16
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
        let actualBytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(capacity * fdSize))
        guard actualBytes > 0 else { return (0, false) }

        let count = Int(actualBytes) / fdSize
        var udpCount = 0
        var hasDirectPeer = false

        for i in 0..<count {
            guard fds[i].proc_fdtype == PROX_FDTYPE_SOCKET else { continue }
            var sock = socket_fdinfo()
            let sockSize = Int32(MemoryLayout<socket_fdinfo>.size)
            let got = proc_pidfdinfo(pid, fds[i].proc_fd, PROC_PIDFDSOCKETINFO, &sock, sockSize)
            guard got == sockSize else { continue }

            if sock.psi.soi_kind == SOCKINFO_IN && sock.psi.soi_type == SOCK_DGRAM {
                if sock.psi.soi_proto.pri_in.insi_lport != 0 {
                    udpCount += 1
                }
            } else if sock.psi.soi_kind == SOCKINFO_TCP {
                let tcp = sock.psi.soi_proto.pri_tcp
                if tcp.tcpsi_state == TSI_S_ESTABLISHED {
                    let fport = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_fport))
                    if fport != 0 && fport != 80 && fport != 443 && fport != 8443 {
                        hasDirectPeer = true
                    }
                }
            }
        }

        return (udpCount, hasDirectPeer)
    }

    private func isFileRecentlyModified(_ path: String, within seconds: TimeInterval, now: Date) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let mtime = attrs[.modificationDate] as? Date else {
            return false
        }
        return now.timeIntervalSince(mtime) <= seconds
    }

    private func hasUURemoteServerWindow() -> Bool {
        guard let wins = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        for w in wins {
            if let owner = w[kCGWindowOwnerName as String] as? String, owner == "UURemoteServer" {
                return true
            }
        }
        return false
    }
}
