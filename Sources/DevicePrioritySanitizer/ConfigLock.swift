import Foundation

// MARK: - Advisory lock (config.json.lock; flock + informational PID)
//
// One writable editor at a time. The exclusion is a kernel `flock` on the lock
// file, held for the window's lifetime: acquisition is atomic (no read/probe/
// write race), and the kernel drops the lock when the holder dies — no stale
// detection, no PID-reuse ambiguity. The PID written into the file is only
// there to name the holder in the refusal message. The file itself is never
// unlinked (unlinking a flock file lets a third process lock a fresh inode
// while a second still holds the old one).

enum ConfigLock {
    /// Descriptors currently held, by lock path (UI zone: main thread only).
    nonisolated(unsafe) private static var held: [String: Int32] = [:]

    static func path(for configPath: String) -> String {
        "\(configPath).lock"
    }

    /// Returns nil when acquired, or the holder's reason line when refused.
    static func acquire(configPath: String) -> String? {
        let lockPath = path(for: configPath)
        guard held[lockPath] == nil else { return nil }
        let descriptor = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return "cannot create the edit lock at \(lockPath)" }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let holder = holderPID(descriptor).map { " (PID \($0))" } ?? ""
            close(descriptor)
            return "another configuration window\(holder) is editing this file"
        }
        _ = ftruncate(descriptor, 0)
        let pid = Array("\(ProcessInfo.processInfo.processIdentifier)".utf8)
        _ = pwrite(descriptor, pid, pid.count, 0)
        held[lockPath] = descriptor
        return nil
    }

    static func release(configPath: String) {
        let lockPath = path(for: configPath)
        guard let descriptor = held.removeValue(forKey: lockPath) else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }

    private static func holderPID(_ descriptor: Int32) -> Int32? {
        var buffer = [UInt8](repeating: 0, count: 32)
        let count = pread(descriptor, &buffer, buffer.count, 0)
        guard count > 0 else { return nil }
        return Int32(
            String(decoding: buffer.prefix(count), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
