// KernelPatchApfsSeal.swift — APFS seal broken patch.
//
// Patch 2: NOP the conditional branch that leads into the
// "root volume seal is broken" panic path in _authapfs_seal_is_broken.
//
// Strategy (mirrors kernel_patch_apfs_seal.py):
//   1. Find string "root volume seal is broken" in the APFS kext text range.
//   2. For every ADRP+ADD xref, scan forward ≤ 0x40 bytes to find a
//      BL to _panic (panicOffset).
//   3. From the ADRP offset, scan backward ≤ 0x200 bytes for a conditional
//      branch whose target lands in [adrp_off - 0x40, bl_off + 4].
//   4. NOP that conditional branch.

import Foundation
import VPhonePatchKit

extension KernelPatcher {
    @discardableResult
    func patchApfsSealBroken() -> Bool {
        log("\n[2] _authapfs_seal_is_broken: seal broken panic")

        guard let strOff = buffer.findString("root volume seal is broken") else {
            log("  [-] string 'root volume seal is broken' not found")
            return false
        }

        let apfsRange = apfsTextRange()
        let refs = findStringRefs(strOff, in: apfsRange)
        if refs.isEmpty {
            log("  [-] no ADRP+ADD refs to 'root volume seal is broken'")
            return false
        }

        guard let panicOff = panicOffset else {
            log("  [-] _panic offset not resolved")
            return false
        }

        for (adrpOff, addOff) in refs {
            // Find BL to _panic within 0x40 bytes after the ADD.
            var blOff: Int? = nil
            let blScanEnd = min(addOff + 0x40, buffer.count - 4)
            var scan = addOff
            while scan <= blScanEnd {
                if isBL(at: scan, target: panicOff) {
                    blOff = scan
                    break
                }
                scan += 4
            }

            guard let confirmedBlOff = blOff else { continue }

            // Search backward from just before ADRP for a conditional branch
            // whose target falls in [adrp_off - 0x40, bl_off + 4].
            let errLo = adrpOff - 0x40
            let errHi = confirmedBlOff + 4
            let backLimit = max(adrpOff - 0x200, 0)

            var back = adrpOff - 4
            while back >= backLimit {
                guard let insn = disasm.disassembleOne(in: buffer.data, at: back) else {
                    back -= 4
                    continue
                }

                if let branchTarget = conditionalBranchTarget(insn: insn) {
                    if branchTarget >= errLo, branchTarget <= errHi {
                        let desc = "NOP \(insn.mnemonic) (seal broken) [_authapfs_seal_is_broken]"
                        emit(back, ARM64.nop, patchID: "kernel-boot-apfs_seal_broken", description: desc)
                        return true
                    }
                }

                back -= 4
            }
        }

        log("  [-] conditional branch to seal-broken panic not found")
        return false
    }

    /// iOS 27 still authenticates the root hash after the seal-broken panic is
    /// skipped. A volume this installer wrote has zero node hashes, so that
    /// check panics (`authapfs_validate_node` error 80) on the way to the
    /// mount. The predicate that decides to run it returns 0 instead.
    @discardableResult
    func patchApfsRootHashRequired() -> Bool {
        log("\n[2b] is_root_hash_authentication_required: return 0")

        guard let strOff = buffer.findString("root hash authentication is required") else {
            log("  [-] string not found")
            return false
        }
        let refs = findStringRefs(strOff, in: apfsTextRange())
        if refs.isEmpty {
            log("  [-] no code refs")
            return false
        }
        for (adrpOff, _) in refs {
            guard let funcStart = findFunctionStart(adrpOff) else { continue }
            // The predicate is a small function. A hit this far back is the
            // mount path, and stubbing that would skip the mount itself.
            guard adrpOff - funcStart <= 0x800 else { continue }
            emit(
                funcStart,
                ARM64.movW0_0,
                patchID: "kernel-boot-apfs_seal_broken.auth",
                virtualAddress: fileOffsetToVA(funcStart),
                description: "mov w0,#0 [is_root_hash_authentication_required]",
            )
            emit(
                funcStart + 4,
                ARM64.ret,
                patchID: "kernel-boot-apfs_seal_broken.auth_ret",
                virtualAddress: fileOffsetToVA(funcStart + 4),
                description: "ret [is_root_hash_authentication_required]",
            )
            return true
        }
        log("  [-] function start not found")
        return false
    }
}
