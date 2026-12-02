// GuestKernelBootRepair.swift — stub root-hash authentication in an installed kernel.
//
// iBoot loads the kernel from Preboot, not from the system snapshot. A guest
// whose CFW finished before this stub existed still panics in
// authapfs_validate_node (error 80) on every boot. Rewriting that one IMG4,
// keeping its personalized manifest, lets the next start use the stub without
// another restore.

import CryptoKit
import Foundation
import FirmwarePatcher
import VPhoneCoreKit

public enum GuestKernelBootRepair {
    public enum Result: Sendable {
        case updated
        case alreadyBypassed
        case notApplicable(String)
        case failed(String)

        public var logLine: String {
            switch self {
            case .updated:
                return "root-hash bypass: Preboot kernelcache updated"
            case .alreadyBypassed:
                return "root-hash bypass: kernel already skips root-hash authentication"
            case let .notApplicable(reason):
                return "root-hash bypass: \(reason)"
            case let .failed(reason):
                return "root-hash bypass failed: \(reason)"
            }
        }
    }

    /// Patch the Preboot kernelcache on `disk` when iOS 27 would still authenticate
    /// a root hash. Safe to call on every start: a kernel that already returns 0
    /// from that check is left as it is.
    public static func prepare(disk: URL) -> Result {
        do {
            return try rewrite(disk)
        } catch {
            return .failed("\(error)")
        }
    }

    private struct KernelFile {
        var volume: String
        var path: String
        var bytes: Data
        var mode: mode_t
        var uid: uid_t
        var gid: gid_t
    }

    private static func rewrite(_ disk: URL) throws -> Result {
        guard let kernel = try load(disk) else {
            return .notApplicable("no Preboot kernelcache")
        }
        let current = digest(kernel.bytes)
        if remembered(disk, matches: current) {
            return .alreadyBypassed
        }
        print("[monolith] Preboot kernelcache \(kernel.bytes.count) bytes on \(kernel.volume)")
        switch try CustomFirmwarePostRestoreDeviceTree.kernelcacheBypassingRootHashAuthentication(kernel.bytes) {
        case let .absent(detail):
            return .notApplicable(detail)
        case .alreadyBypassed:
            remember(disk, digest: current)
            return .alreadyBypassed
        case let .patched(updated):
            let image = try VPhoneAPFSImage(disk, writable: true)
            let volume = try image.volume(named: kernel.volume)
            try volume.writeFile(kernel.path, contents: updated, mode: kernel.mode, owner: (kernel.uid, kernel.gid))
            try image.commit()
            remember(disk, digest: digest(updated))
            return .updated
        }
    }

    private static func load(_ disk: URL) throws -> KernelFile? {
        let image = try VPhoneAPFSImage(disk, writable: false)
        let names = image.volumeNames.sorted { ($0 == "Preboot" ? 0 : 1) < ($1 == "Preboot" ? 0 : 1) }
        for name in names {
            let volume = try image.volume(named: name)
            for entry in try volume.entries() {
                guard try volume.isDirectory(entry) else { continue }
                let path = "\(entry)/System/Library/Caches/com.apple.kernelcaches/kernelcache"
                guard try volume.isRegularFile(path), let meta = try volume.status(path) else { continue }
                return KernelFile(
                    volume: name,
                    path: path,
                    bytes: try volume.readData(path),
                    mode: meta.st_mode & 0o7777,
                    uid: meta.st_uid,
                    gid: meta.st_gid,
                )
            }
        }
        return nil
    }

    private static func noteURL(_ disk: URL) -> URL {
        disk.deletingLastPathComponent().appendingPathComponent("root-hash-bypass")
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func remembered(_ disk: URL, matches digest: String) -> Bool {
        guard let text = try? String(contentsOf: noteURL(disk), encoding: .utf8) else { return false }
        return text.trimmingCharacters(in: .whitespacesAndNewlines) == digest
    }

    private static func remember(_ disk: URL, digest: String) {
        try? digest.write(to: noteURL(disk), atomically: true, encoding: .utf8)
    }
}
