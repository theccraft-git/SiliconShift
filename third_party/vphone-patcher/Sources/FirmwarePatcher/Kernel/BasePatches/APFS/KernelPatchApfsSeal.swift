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
    ///
    /// Returns true when the predicate now returns 0, including when a previous
    /// run already stubbed it. Nothing is emitted in that case.
    @discardableResult
    func patchApfsRootHashRequired() -> Bool {
        log("\n[2b] is_root_hash_authentication_required: return 0")
        log("  kernel buffer \(buffer.count) bytes; seal string \(buffer.findString("root volume seal is broken") == nil ? "absent" : "present")")

        // The boot log prints the function name through __func__. The sentence
        // beside it is not always one C string, so either anchor is enough.
        let needles = [
            "root hash authentication is required",
            "is_root_hash_authentication_required",
        ]
        var strOff: Int?
        for needle in needles {
            if let found = buffer.findString(needle) {
                strOff = found
                log("  anchor \(needle)")
                break
            }
        }
        guard let strOff else {
            log("  [-] string not found")
            return false
        }
        let refs = findStringRefs(strOff, in: apfsTextRange())
        if refs.isEmpty {
            log("  [-] no code refs")
            return false
        }
        for (adrpOff, _) in refs {
            if rootHashPredicateAlreadyStubbed(before: adrpOff) {
                log("  [=] already returns 0")
                return true
            }
            // The string is logged from this predicate, so the function that
            // references it is the one to stub, however far the prologue sits.
            guard let funcStart = findFunctionStart(adrpOff, maxBack: 0x8000),
                  funcStart + 8 <= buffer.data.count,
                  buffer.readU32(at: funcStart) == ARM64.pacibspU32
            else { continue }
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

    /// The hash mismatch (`expected` all zeros, then error 80) is logged from
    /// `authapfs_validate_node_hash`. Returning 0 there makes the caller treat
    /// the node as authentic. The outer `authapfs_validate_node` still has to
    /// run: replacing it with `mov w0, #0; ret` panics during `nx_mount` while
    /// the container cache is being built. A previous boot wrote that stub
    /// over `pacibsp; stp x28, x27, [sp, #-0x60]!`; this puts those bytes back.
    ///
    /// Returns true when the hash function now returns 0.
    @discardableResult
    func patchApfsValidateNode() -> Bool {
        log("\n[2c] authapfs_validate_node_hash: return 0")
        log("  \(rootHashAnchorReport())")
        if restoreValidateNodePrologue() {
            log("  [+] restored authapfs_validate_node prologue")
        }
        return stubHashCheck("authapfs_validate_node_hash")
    }

    /// Put back the prologue a whole-function stub overwrote.
    private func restoreValidateNodePrologue() -> Bool {
        guard let strOff = exactCStringOffset("authapfs_validate_node") else { return false }
        for (adrpOff, _) in stringRefs(strOff, name: "authapfs_validate_node") {
            guard let stub = stubbedPrologueOffset(before: adrpOff) else { continue }
            emit(
                stub,
                ARM64.pacibsp,
                patchID: "kernel-boot-apfs_seal_broken.validate_restore",
                virtualAddress: fileOffsetToVA(stub),
                description: "pacibsp [restore authapfs_validate_node]",
            )
            // stp x28, x27, [sp, #-0x60]!  — the instruction the stub replaced.
            emit(
                stub + 4,
                ARM64.encodeU32(0xA9BA_6FFC),
                patchID: "kernel-boot-apfs_seal_broken.validate_restore_stp",
                virtualAddress: fileOffsetToVA(stub + 4),
                description: "stp x28, x27, [sp, #-0x60]! [restore authapfs_validate_node]",
            )
            return true
        }
        return false
    }

    private func stubHashCheck(_ name: String) -> Bool {
        guard let strOff = exactCStringOffset(name) else {
            log("  [-] exact string \(name) not found")
            return false
        }
        let refs = stringRefs(strOff, name: name)
        if refs.isEmpty {
            log("  [-] no code refs to \(name)")
            return false
        }
        for (adrpOff, _) in refs {
            if rootHashPredicateAlreadyStubbed(before: adrpOff) {
                log("  [=] \(name) already returns 0")
                return true
            }
            guard let funcStart = findFunctionStart(adrpOff, maxBack: 0x10000),
                  funcStart + 8 <= buffer.data.count,
                  isFunctionPrologue(buffer.readU32(at: funcStart))
            else { continue }
            emit(
                funcStart,
                ARM64.movW0_0,
                patchID: "kernel-boot-apfs_seal_broken.hash",
                virtualAddress: fileOffsetToVA(funcStart),
                description: "mov w0,#0 [\(name)]",
            )
            emit(
                funcStart + 4,
                ARM64.ret,
                patchID: "kernel-boot-apfs_seal_broken.hash_ret",
                virtualAddress: fileOffsetToVA(funcStart + 4),
                description: "ret [\(name)]",
            )
            return true
        }
        log("  [-] function start for \(name) not found")
        return false
    }

    private func stringRefs(_ strOff: Int, name: String) -> [(adrpOff: Int, addOff: Int)] {
        let ranged = findStringRefs(strOff, in: apfsTextRange())
        if !ranged.isEmpty { return ranged }
        let all = findStringRefs(strOff)
        log("  \(name): no refs in the APFS kext; \(all.count) in the whole kernel")
        return all
    }

    /// Which of the boot-log anchors are plaintext in this kernelcache.
    func rootHashAnchorReport() -> String {
        let names = [
            "authapfs_validate_node",
            "authapfs_validate_node_hash",
            "failed to validate node",
            "root hash authentication is required",
            "is_root_hash_authentication_required",
            "root volume seal is broken",
        ]
        return names.map { "\($0)=\(buffer.findString($0) == nil ? "absent" : "present")" }.joined(separator: "; ")
    }

    /// Start of a C string that is exactly `needle`, not a longer name that
    /// merely contains it (`authapfs_validate_node_hash`).
    private func exactCStringOffset(_ needle: String) -> Int? {
        guard let encoded = needle.data(using: .utf8) else { return nil }
        var pattern = encoded
        pattern.append(0)
        var from = 0
        while from < buffer.data.count, let range = buffer.data.range(of: pattern, in: from ..< buffer.data.count) {
            let start = range.lowerBound
            if start == 0 || buffer.data[start - 1] == 0 { return start }
            from = start + 1
        }
        return nil
    }

    private func isFunctionPrologue(_ insn: UInt32) -> Bool {
        if insn == ARM64.pacibspU32 { return true }
        return insn & 0x7FC0_7FFF == 0x2900_7BFD // stp x29, x30, [sp, #imm]
    }

    /// The stub replaces `pacibsp` and the next prologue instruction, so a
    /// second pass sees `mov w0, #0; ret` followed by the old third instruction
    /// (a stack store or `sub sp`) and sitting right after the previous
    /// function. An early `mov w0, #0; ret` inside the body is not that shape.
    private func rootHashPredicateAlreadyStubbed(before adrpOff: Int) -> Bool {
        stubbedPrologueOffset(before: adrpOff) != nil
    }

    /// File offset of `mov w0, #0; ret` standing in for a function prologue.
    private func stubbedPrologueOffset(before adrpOff: Int) -> Int? {
        let count = buffer.data.count
        guard adrpOff >= 8, adrpOff <= count else { return nil }
        let stop = max(0, adrpOff - 0x10000)
        var scan = (adrpOff - 4) & ~3
        while scan >= 4, scan > stop, scan + 12 <= count {
            let insn = buffer.readU32(at: scan)
            if insn == ARM64.pacibspU32 { return nil }
            if insn == 0x5280_0000,
               buffer.readU32(at: scan + 4) == ARM64.retU32,
               rootHashPrologueRemainder(buffer.readU32(at: scan + 8)),
               rootHashPrecededByFunctionEnd(scan)
            {
                return scan
            }
            scan -= 4
        }
        return nil
    }

    private func rootHashPrecededByFunctionEnd(_ offset: Int) -> Bool {
        var scan = offset - 4
        var skipped = 0
        while scan >= 0, skipped < 6, scan + 4 <= buffer.data.count {
            let insn = buffer.readU32(at: scan)
            if insn == ARM64.nopU32 {
                skipped += 1
                scan -= 4
                continue
            }
            if insn == ARM64.retU32 || insn == ARM64.retaaU32 || insn == ARM64.retabU32 { return true }
            if insn & 0xFC00_0000 == 0x1400_0000 { return true } // B
            return false
        }
        return false
    }

    /// The instruction that used to be third in the prologue, left behind the stub.
    private func rootHashPrologueRemainder(_ insn: UInt32) -> Bool {
        if insn & 0xFF00_03FF == 0xD100_03FF { return true } // sub sp, sp, #imm
        if insn & 0xFFC0_03E0 == 0xA900_03E0 || insn & 0xFFC0_03E0 == 0xA980_03E0 { return true } // stp …, [sp]
        if insn & 0xFFC0_03FF == 0x9100_03FD { return true } // add x29, sp, #imm
        return false
    }

    /// Stub root-hash authentication in a decompressed kernelcache.
    /// `.alreadyBypassed` writes nothing. `.absent` means this kernel has no such check.
    public static func bypassRootHashAuthentication(in macho: Data) -> KernelRootHashBypassResult {
        let patcher = KernelPatcher(data: macho, verbose: true)
        patcher.parseMachO()
        guard !patcher.segments.isEmpty else {
            return .absent("kernelcache payload is \(macho.count) bytes and is not a Mach-O")
        }
        patcher.buildADRPIndex()
        _ = patcher.patchApfsRootHashRequired()
        let validated = patcher.patchApfsValidateNode()
        if !patcher.patches.isEmpty { return .patched(patcher.patchedData) }
        // The hash check is the one that rejects a zeroed node. The outer
        // function has to keep running.
        if validated { return .alreadyBypassed }
        return .absent(
            "kernelcache payload is \(macho.count) bytes; authapfs_validate_node_hash was not stubbed (\(patcher.rootHashAnchorReport()))"
        )
    }
}

/// What ``KernelPatcher/bypassRootHashAuthentication(in:)`` did to a kernelcache.
public enum KernelRootHashBypassResult: Sendable {
    /// The payload, with the predicate stubbed.
    case patched(Data)
    /// The predicate already returns 0.
    case alreadyBypassed
    /// This kernel does not authenticate a root hash that way. The string says what was searched.
    case absent(String)
}
