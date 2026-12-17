// Just enough of the app for the Guard files to compile on their own.
import Foundation
import Darwin

struct MemoryRunningApp: Sendable {
    var pid: pid_t
    var name: String
    var bundleID: String?
    var bundlePath: String?
    var isRegular: Bool
}

enum OptimizerProc {
    static func isSystemPath(_ path: String) -> Bool {
        ["/System/", "/usr/libexec/", "/usr/sbin/", "/usr/bin/", "/sbin/", "/bin/", "/usr/lib/"].contains { path.hasPrefix($0) }
    }
}

enum ProcessReader {
    static func path(of pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &buf, 4096) > 0 ? String(cString: buf) : nil
    }
}
