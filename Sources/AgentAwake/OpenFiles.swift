import Darwin

enum OpenFiles {
    /// Paths of the files that this user's processes write their standard output or
    /// standard error to. Only those two descriptors are read, so a scan costs two
    /// calls per process rather than one per open file.
    static func standardOutputs() -> Set<String> {
        let uid = getuid()
        let bytes = proc_listpids(UInt32(PROC_UID_ONLY), uid, nil, 0)
        guard bytes > 0 else { return [] }
        // Room for processes started between the two calls.
        var pids = [pid_t](repeating: 0, count: Int(bytes) / MemoryLayout<pid_t>.size + 64)
        let filled = proc_listpids(
            UInt32(PROC_UID_ONLY), uid, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard filled > 0 else { return [] }

        var paths: Set<String> = []
        for pid in pids.prefix(Int(filled) / MemoryLayout<pid_t>.size) where pid > 0 {
            for fd in [STDOUT_FILENO, STDERR_FILENO] {
                if let path = path(of: fd, in: pid) { paths.insert(path) }
            }
        }
        return paths
    }

    private static func path(of fd: Int32, in pid: pid_t) -> String? {
        var info = vnode_fdinfowithpath()
        let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        // Fails for a descriptor that isn't a file, such as a pipe or a terminal.
        guard proc_pidfdinfo(pid, fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { return nil }
        return withUnsafeBytes(of: info.pvip.vip_path) { raw in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
    }
}
