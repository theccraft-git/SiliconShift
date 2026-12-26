// KernelCollectionLinker.swift — Link a staged KDK volume without kmutil.
//
// iOS cannot run kmutil or become root. The mix still has to turn the extracted
// kernel and kexts into the MH_FILESET the restore boots. This linker places
// those images in the collection layout the recipe names, resolves their binds
// against the kernel and each other, rewrites the PC-relative references that
// moved with them, and writes the collection chained fixups iBoot applies.

import CryptoKit
import Foundation
import Img4tool
import VPhonePatchKit

enum KernelCollectionLinker {
    /// Whether this host links a mix in process. iOS has neither kmutil nor root.
    static var linksInProcess: Bool {
        #if os(iOS)
        true
        #else
        !FileManager.default.isExecutableFile(atPath: "/usr/bin/kmutil")
        #endif
    }

    /// Link `volume` and return an IM4P `krnl` container shaped like `original`.
    static func link(
        volume: URL,
        kernel: URL,
        identifiers: [String],
        layout: KernelCacheBase.BuilderLayout,
        original: Data,
    ) throws -> Data {
        let payload = try Self.payload(of: original)
        let base = try collectionBase(payload)
        print("  [kc] loading \(identifiers.count) kexts")
        var images = try loadImages(volume: volume, kernel: kernel, identifiers: identifiers)
        print("  [kc] resolving binds")
        try resolve(&images)
        print("  [kc] placing the collection")
        var placed = try place(images, layout: layout, base: base, original: payload)
        var prelink: [[String: Any]] = []
        for item in placed where item.image.identifier != "com.apple.kernel" {
            prelink.append(try prelinkInfo(item, placedKmod: false))
        }
        // The prelink blob names the tail addresses, and those addresses depend
        // on the blob's size. Reserve a page past the first estimate.
        let reserved = try prelinkBlob(prelink).count + Int(KDKMachO.pageSize)
        let tail = try placeTail(placed, base: base, prelinkSize: reserved)
        placed = anchorEmptySegments(tail.placed, at: tail.infoAddress, base: base)
        prelink = []
        for item in placed where item.image.identifier != "com.apple.kernel" {
            prelink.append(try prelinkInfo(item, placedKmod: true))
        }
        guard try prelinkBlob(prelink).count <= reserved else {
            throw PatcherError.invalidFormat("the mixed kernelcache prelink info outgrew its reserved segment")
        }
        print("  [kc] writing the collection")
        let collection = try emitPlaced(
            placed, base: base, original: try? KDKKernelCollection(payload), prelink: prelink,
            infoAddress: tail.infoAddress, infoReserve: reserved,
        )
        print("  [kc] collection \(collection.count) bytes")
        try validateFileset(collection, base: base)
        return try wrap(collection, original: original)
    }

    // MARK: - Load

    struct Image {
        var identifier: String
        var path: String
        var info: [String: Any]
        var bytes: [UInt8]
        var header: KDKMachO.Header
        var commands: [KDKMachO.LoadCommand]
        var symbols: [KDKSymbol]
        var binds: [UInt64: (name: String, addend: Int64, auth: UInt64?)]
        /// `owner` is the image whose standalone addresses `target` uses.
        var rebases: [UInt64: (target: UInt64, auth: UInt64?, owner: String)]
        var codeless: Bool
    }

    struct Placed {
        var image: Image
        var slide: [String: UInt64]
        var segments: [KDKMachO.Segment]
        /// Fileset entry address. Images with no `__TEXT` keep their header in
        /// front of the first segment, because that header is not inside one.
        var entryAddress: UInt64
    }

    static func loadImages(volume: URL, kernel: URL, identifiers: [String]) throws -> [Image] {
        var images = [try load(kernel, identifier: "com.apple.kernel", path: "", info: [:])]
        let extensions = volume.appending(path: "System/Library/Extensions")
        let bundles = try KernelCacheKDK.kexts(in: extensions)
        var byID: [String: KernelCacheKDK.Bundle] = [:]
        for bundle in bundles {
            if let id = bundle.plist["CFBundleIdentifier"] as? String, byID[id] == nil {
                byID[id] = bundle
            }
        }
        for identifier in identifiers {
            guard let bundle = byID[identifier] else {
                throw PatcherError.fileNotFound("\(identifier) in the staged kernelcache volume")
            }
            let executable = bundle.plist["CFBundleExecutable"] as? String ?? ""
            // KPI interfaces are prelink-only. A stock collection has no fileset
            // entry for them, and the kernel skips their executable path because
            // OSKernelResource marks them as interfaces.
            if isKernelResource(bundle.plist, identifier: identifier) {
                images.append(codelessImage(identifier: identifier, path: bundle.path, info: bundle.plist))
                continue
            }
            let infoDir = (bundle.infoPath as NSString).deletingLastPathComponent
            let candidates = executable.isEmpty ? [] : ["\(infoDir)/MacOS/\(executable)", "\(infoDir)/\(executable)"]
            if let relative = candidates.first(where: { FileManager.default.fileExists(atPath: extensions.appending(path: $0).path) }) {
                images.append(try load(extensions.appending(path: relative), identifier: identifier, path: bundle.path, info: bundle.plist))
            } else if !executable.isEmpty {
                throw PatcherError.fileNotFound("\(identifier) executable \(executable)")
            } else {
                images.append(codelessImage(identifier: identifier, path: bundle.path, info: bundle.plist))
            }
        }
        return images
    }

    static func isKernelResource(_ info: [String: Any], identifier: String) -> Bool {
        if identifier.hasPrefix("com.apple.kpi.") { return true }
        if let flag = info["OSKernelResource"] as? Bool { return flag }
        if let number = info["OSKernelResource"] as? NSNumber { return number.boolValue }
        return false
    }

    static func codelessImage(identifier: String, path: String, info: [String: Any]) -> Image {
        Image(
            identifier: identifier, path: path, info: info, bytes: [],
            header: KDKMachO.Header(magic: 0, cpuType: 0, cpuSubtype: 0, fileType: 0, commandCount: 0, commandsSize: 0, flags: 0, reserved: 0),
            commands: [], symbols: [], binds: [:], rebases: [:], codeless: true,
        )
    }

    static func load(_ url: URL, identifier: String, path: String, info: [String: Any]) throws -> Image {
        let data = try Data(contentsOf: url)
        let bytes = KDKMachO.Bytes(data: data)
        let (header, commands) = try KDKMachO.loadCommands(in: bytes, at: 0)
        var symbols: [KDKSymbol] = []
        if let symtab = commands.first(where: { $0.command == KDKMachO.lcSymtab }) {
            symbols = try KDKMachO.symbols(symtab.bytes, in: bytes)
        }
        var image = Image(
            identifier: identifier, path: path, info: info, bytes: [UInt8](data),
            header: header, commands: commands, symbols: symbols, binds: [:], rebases: [:], codeless: false,
        )
        try decodeFixups(&image)
        return image
    }

    // MARK: - Fixups

    static func decodeFixups(_ image: inout Image) throws {
        guard let load = image.commands.first(where: { $0.command == KDKMachO.lcDyldChainedFixups }) else { return }
        guard load.bytes.count >= 16 else {
            throw PatcherError.invalidFormat("\(image.identifier) has a short chained-fixup command")
        }
        let dataOff = Int(load.bytes.le(UInt32.self, 8))
        let dataSize = Int(load.bytes.le(UInt32.self, 12))
        guard dataOff > 0, dataSize > 32, dataOff + dataSize <= image.bytes.count else {
            throw PatcherError.invalidFormat("\(image.identifier) has a truncated chained-fixup blob")
        }
        let blob = Array(image.bytes[dataOff ..< dataOff + dataSize])
        let starts = Int(try blob.u32(4, image.identifier))
        let importsOff = Int(try blob.u32(8, image.identifier))
        let symbolsOff = Int(try blob.u32(12, image.identifier))
        let importCount = Int(try blob.u32(16, image.identifier))
        let format = try blob.u32(20, image.identifier)
        guard format == 1 else {
            throw PatcherError.invalidFormat("\(image.identifier) uses chained import format \(format)")
        }
        var imports: [String] = []
        for index in 0 ..< importCount {
            let word = try blob.u32(importsOff + index * 4, image.identifier)
            let nameOff = Int(word >> 9)
            imports.append(cstring(blob, symbolsOff + nameOff))
        }
        let base = imageBase(image)
        let segCount = Int(try blob.u32(starts, image.identifier))
        let segments = image.commands.compactMap(\.segment)
        for index in 0 ..< segCount {
            let relative = Int(try blob.u32(starts + 4 + index * 4, image.identifier))
            if relative == 0 { continue }
            let record = starts + relative
            let pageSize = UInt64(try blob.u16(record + 4, image.identifier))
            let pointerFormat = try blob.u16(record + 6, image.identifier)
            let segmentOffset = try blob.u64(record + 8, image.identifier)
            let pages = Int(try blob.u16(record + 20, image.identifier))
            guard pointerFormat == 7, pageSize > 0 else {
                throw PatcherError.invalidFormat("\(image.identifier) uses chained pointer format \(pointerFormat)")
            }
            let recordSize = Int(try blob.u32(record, image.identifier))
            for page in 0 ..< pages {
                let first = try blob.u16(record + 22 + page * 2, image.identifier)
                if first == 0xFFFF { continue }
                var chains = [first]
                if first & 0x8000 != 0 {
                    chains = []
                    var cursor = Int(first & 0x7FFF)
                    while true {
                        guard 22 + cursor * 2 + 2 <= recordSize else {
                            throw PatcherError.invalidFormat("\(image.identifier) has a bad fixup chain")
                        }
                        let value = try blob.u16(record + 22 + cursor * 2, image.identifier)
                        chains.append(value & 0x7FFF)
                        cursor += 1
                        if value & 0x8000 != 0 { break }
                    }
                }
                for chain in chains {
                    var offset = segmentOffset + UInt64(page) * pageSize + UInt64(chain)
                    let pageStart = segmentOffset + UInt64(page) * pageSize
                    var steps = 0
                    while true {
                        steps += 1
                        guard steps <= Int(pageSize / 4) + 1 else {
                            throw PatcherError.invalidFormat("\(image.identifier) fixup chain does not end")
                        }
                        guard offset >= pageStart, offset - pageStart < pageSize else {
                            throw PatcherError.invalidFormat("\(image.identifier) fixup leaves its page")
                        }
                        let fileOffset = try fileOffset(ofVMOffset: offset, segments: segments, base: base)
                        let raw = try image.bytes.u64(fileOffset, image.identifier)
                        let address = base + offset
                        let auth: UInt64? = raw >> 63 == 1 ? raw & 0x0007_FFFF_0000_0000 : nil
                        if raw & (1 << 62) != 0 {
                            let ordinal = Int(raw & 0xFFFF)
                            guard imports.indices.contains(ordinal) else {
                                throw PatcherError.invalidFormat("\(image.identifier) binds import \(ordinal)")
                            }
                            let addend = raw >> 63 == 0 ? signExtend((raw >> 32) & 0x7FFFF, bits: 19) : 0
                            image.binds[address] = (imports[ordinal], addend, auth)
                        } else {
                            let field = raw & (raw >> 63 == 1 ? 0xFFFF_FFFF : 0x7FF_FFFF_FFFF)
                            let high = raw >> 63 == 1 ? 0 : ((raw >> 43) & 0xFF) << 56
                            image.rebases[address] = (base + field + high, auth, image.identifier)
                        }
                        let next = (raw >> 51) & 0x7FF
                        if next == 0 { break }
                        offset += next * 4
                    }
                }
            }
        }
    }

    /// Standalone chained targets are offsets from the image `__TEXT`.
    static func imageBase(_ image: Image) -> UInt64 {
        image.commands.compactMap(\.segment).first { $0.name == "__TEXT" }?.address ?? 0
    }

    static func fileOffset(ofVMOffset offset: UInt64, segments: [KDKMachO.Segment], base: UInt64) throws -> Int {
        let address = base + offset
        // Packed segments are contiguous, so one segment's end address is the
        // next segment's start. The segment that contains the fixup owns it.
        // A one-past-the-end match is only for an address no segment contains.
        for allowEnd in [false, true] {
            for segment in segments where segment.contains(address) || (allowEnd && address == segment.address + segment.memorySize) {
                let file = segment.fileOffset + (address - segment.address)
                guard let value = Int(exactly: file) else {
                    throw PatcherError.invalidFormat("fixup file offset exceeds the host integer range")
                }
                return value
            }
        }
        // Standalone images store segment_offset as the vm offset from the image base,
        // and the file is packed from 0, so fall back to the segment that covers it.
        for segment in segments {
            let start = segment.address - base
            if offset >= start, offset < start + segment.fileSize, let value = Int(exactly: segment.fileOffset + (offset - start)) {
                return value
            }
        }
        throw PatcherError.invalidFormat("fixup at offset 0x\(String(offset, radix: 16)) is outside the image")
    }

    // MARK: - Resolve

    static func resolve(_ images: inout [Image]) throws {
        var exports: [String: (address: UInt64, owner: String)] = [:]
        var aliases: [String: String] = [:]
        for image in images where !image.codeless {
            for symbol in image.symbols where symbol.isExternal && !symbol.isUndefined && !symbol.name.isEmpty {
                if symbol.isIndirect {
                    aliases[symbol.name] = symbol.indirectName
                } else if symbol.value != 0, exports[symbol.name] == nil {
                    exports[symbol.name] = (symbol.value, image.identifier)
                }
            }
        }
        func lookup(_ name: String, seen: inout Set<String>) -> (address: UInt64, owner: String)? {
            if let value = exports[name] { return value }
            guard let next = aliases[name], seen.insert(name).inserted else { return nil }
            return lookup(next, seen: &seen)
        }
        var missing: [String] = []
        for index in images.indices where !images[index].codeless {
            for (address, bind) in images[index].binds {
                var seen = Set<String>()
                if let target = lookup(bind.name, seen: &seen) {
                    let resolved = UInt64(bitPattern: Int64(bitPattern: target.address) &+ bind.addend)
                    images[index].rebases[address] = (resolved, bind.auth, target.owner)
                } else if images[index].symbols.contains(where: { $0.name == bind.name && $0.isWeakReference }) {
                    images[index].rebases[address] = (0, bind.auth, "")
                } else {
                    missing.append("\(images[index].identifier) → \(bind.name)")
                }
            }
            images[index].binds.removeAll()
        }
        guard missing.isEmpty else {
            throw PatcherError.invalidFormat("kernelcache mix has unresolved symbols: \(missing.prefix(8).joined(separator: ", "))")
        }
    }

    // MARK: - Place

    /// Segments a stock collection names. iBoot's load properties describe
    /// only these, in this order.
    static let collectionSegmentOrder = [
        "__TEXT", "__PRELINK_TEXT", "__DATA_CONST", "__DATA_SPTM",
        "__TEXT_EXEC", "__TEXT_BOOT_EXEC", "__PRELINK_INFO", "__DATA", "__LINKEDIT",
    ]

    /// Where a fileset segment's bytes sit in the collection. The kernel keeps
    /// segments the collection header does not name; Apple folds those into the
    /// segment iBoot maps, and a mix has to do the same or `__TEXT_BOOT_EXEC`
    /// no longer ends where `__PRELINK_INFO` begins.
    static func collectionSegment(for name: String) -> String? {
        switch name {
        case "__PRELINK_TEXT", "__DATA_CONST",
             "__TEXT_EXEC", "__TEXT_BOOT_EXEC", "__PRELINK_INFO", "__DATA", "__LINKEDIT":
            return name
        case "__TEXT":
            // Fileset boot reads kext and kernel __TEXT from the collection's
            // __PRELINK_TEXT. The collection __TEXT segment is only the header.
            return "__PRELINK_TEXT"
        case "__DATA_SPTM":
            // The collection keeps an early __DATA_SPTM for iBoot. The kernel's
            // own __DATA_SPTM is the copy at the start of collection __DATA.
            return "__DATA"
        case "__LASTDATA_CONST":
            return "__DATA_CONST"
        case "__KLD", "__LAST":
            return "__TEXT_EXEC"
        case "__KLDDATA", "__BOOTDATA":
            return "__DATA"
        case "__LINKINFO":
            return "__LINKEDIT"
        default:
            return nil
        }
    }

    static func place(_ images: [Image], layout: KernelCacheBase.BuilderLayout, base: UInt64, original _: Data) throws -> [Placed] {
        for image in images where !image.codeless {
            for segment in image.commands.compactMap(\.segment) where segment.memorySize > 0 || segment.fileSize > 0 {
                guard collectionSegment(for: segment.name) != nil else {
                    throw PatcherError.invalidFormat("\(image.identifier) segment \(segment.name) has no place in the collection")
                }
            }
        }
        let names = collectionSegmentOrder

        let kernel = images[0]
        let kexts = Array(images.dropFirst())
        var cursor = base
        // Leave room for the collection header at the start of __TEXT.
        let headerReserve: UInt64 = 0x4000
        var placements: [String: [String: (address: UInt64, file: UInt64)]] = [:]

        // __DATA, __LINKEDIT and the prelink info are placed after the
        // executable segments, in the order a stock collection uses. iBoot's
        // load properties describe that order.
        for name in names where name != "__PRELINK_INFO" && name != "__DATA" && name != "__LINKEDIT" {
            cursor = align(cursor, KDKMachO.pageSize)
            if name == "__TEXT" {
                cursor += headerReserve
            }
            if name == "__DATA_SPTM" {
                // iBoot loads this range before the kernel runs. The kernel
                // header points at the second copy, placed with __DATA.
                if let sptm = kernel.commands.compactMap(\.segment).first(where: { $0.name == "__DATA_SPTM" }) {
                    cursor += align(max(sptm.memorySize, sptm.fileSize), KDKMachO.pageSize)
                }
                continue
            }
            let order: [Image]
            if name == "__TEXT_EXEC" {
                order = layout == .kernelLast ? kexts + [kernel] : [kernel] + kexts
            } else {
                order = [kernel] + kexts
            }
            for image in order where !image.codeless {
                // A KPI pseudo-kext has no __TEXT. Its header sits in front of
                // __LINKEDIT, so the whole file is placed as one blob below.
                guard image.commands.contains(where: { $0.segment?.name == "__TEXT" }) else { continue }
                for segment in image.commands.compactMap(\.segment) where collectionSegment(for: segment.name) == name {
                    let size = align(max(segment.memorySize, segment.fileSize), KDKMachO.pageSize)
                    guard size > 0 else { continue }
                    placements[image.identifier, default: [:]][segment.name] = (cursor, cursor - base)
                    cursor += size
                }
            }
        }

        var placed: [Placed] = []
        for image in images {
            var slide: [String: UInt64] = [:]
            var segments: [KDKMachO.Segment] = []
            var entry = base
            if !image.codeless {
                for var segment in image.commands.compactMap(\.segment) {
                    guard let spot = placements[image.identifier]?[segment.name] else { continue }
                    slide[segment.name] = spot.address &- segment.address
                    segment.address = spot.address
                    segment.fileOffset = spot.file
                    for i in segment.sections.indices {
                        segment.sections[i].address = segment.sections[i].address &+ slide[segment.name]!
                        if segment.sections[i].offset != 0 {
                            let old = image.commands.compactMap(\.segment).first { $0.name == segment.name }!.fileOffset
                            guard UInt64(segment.sections[i].offset) >= old else {
                                throw PatcherError.invalidFormat("\(image.identifier) section offset is before its segment")
                            }
                            let moved = spot.file + UInt64(segment.sections[i].offset) - old
                            guard let offset = UInt32(exactly: moved) else {
                                throw PatcherError.invalidFormat("\(image.identifier) section offset does not fit")
                            }
                            segment.sections[i].offset = offset
                        }
                    }
                    segments.append(segment)
                }
                if let text = placements[image.identifier]?["__TEXT"] {
                    entry = text.address
                } else if let first = segments.first {
                    entry = first.address
                }
            }
            placed.append(Placed(image: image, slide: slide, segments: segments, entryAddress: entry))
        }
        return placed
    }

    /// Places the prelink info, `__DATA`, header-only kexts and `__LINKEDIT`
    /// after the segments `place` already laid out.
    static func placeTail(_ placed: [Placed], base: UInt64, prelinkSize: Int) throws -> (placed: [Placed], infoAddress: UInt64) {
        var cursor = base
        for item in placed {
            for segment in item.segments {
                cursor = max(cursor, segment.address + align(max(segment.memorySize, segment.fileSize), KDKMachO.pageSize))
            }
        }
        cursor = align(cursor, KDKMachO.pageSize)
        let infoAddress = cursor
        cursor += align(UInt64(prelinkSize), KDKMachO.pageSize)

        var finished: [Placed] = []
        // Kernel data comes first. The kernel's empty __PRELINK_DATA marks where
        // kext data starts, and the fileset boot path measures kext data from
        // that address to the end of the collection __DATA segment.
        if let kernel = placed.first, !kernel.image.codeless {
            var current = try placeSegments(in: "__DATA", of: kernel, at: &cursor, base: base)
            if let prelinkData = kernel.image.commands.compactMap(\.segment).first(where: { $0.name == "__PRELINK_DATA" }) {
                cursor = align(cursor, KDKMachO.pageSize)
                var segment = prelinkData
                segment.address = cursor
                segment.fileOffset = cursor - base
                current.slide["__PRELINK_DATA"] = cursor &- prelinkData.address
                current.segments.append(segment)
            }
            finished.append(current)
        }
        for item in placed.dropFirst() where !item.image.codeless && item.image.commands.contains(where: { $0.segment?.name == "__TEXT" }) {
            finished.append(try placeSegments(in: "__DATA", of: item, at: &cursor, base: base))
        }
        // Header-only kexts sit at the start of __LINKEDIT, before the real
        // linkedit bytes, so the collection segment can cover their headers.
        var headers: [String: UInt64] = [:]
        for item in placed where !item.image.codeless
            && !item.image.commands.contains(where: { $0.segment?.name == "__TEXT" })
        {
            cursor = align(cursor, KDKMachO.pageSize)
            headers[item.image.identifier] = cursor
            cursor += max(align(UInt64(item.image.bytes.count), KDKMachO.pageSize), KDKMachO.pageSize)
        }
        let withData = Dictionary(uniqueKeysWithValues: finished.map { ($0.image.identifier, $0) })
        finished = []
        for item in placed {
            var current = withData[item.image.identifier] ?? item
            if let header = headers[item.image.identifier] {
                current = try placeHeaderBlob(current, at: header, base: base)
            } else if !item.image.codeless {
                current = try placeSegments(in: "__LINKEDIT", of: current, at: &cursor, base: base)
            }
            finished.append(current)
        }
        return (finished, infoAddress)
    }

    /// Places every fileset segment whose bytes belong in collection segment `group`.
    static func placeSegments(in group: String, of item: Placed, at cursor: inout UInt64, base: UInt64) throws -> Placed {
        var next = item
        for original in item.image.commands.compactMap(\.segment) where collectionSegment(for: original.name) == group {
            let size = align(max(original.memorySize, original.fileSize), KDKMachO.pageSize)
            guard size > 0 else { continue }
            next = try placeSegment(original, of: next, at: &cursor, base: base)
        }
        return next
    }

    /// Empty kernel segments keep a fileset address inside the collection.
    static func anchorEmptySegments(_ placed: [Placed], at address: UInt64, base: UInt64) -> [Placed] {
        placed.map { item in
            var next = item
            for original in item.image.commands.compactMap(\.segment) where original.memorySize == 0 && original.fileSize == 0 {
                guard next.slide[original.name] == nil else { continue }
                var segment = original
                segment.address = address
                segment.fileOffset = address - base
                next.slide[original.name] = address &- original.address
                next.segments.append(segment)
            }
            return next
        }
    }

    static func placeSegment(_ original: KDKMachO.Segment, of item: Placed, at cursor: inout UInt64, base: UInt64) throws -> Placed {
        cursor = align(cursor, KDKMachO.pageSize)
        var segment = original
        let slide = cursor &- original.address
        segment.address = cursor
        segment.fileOffset = cursor - base
        for i in segment.sections.indices {
            segment.sections[i].address = segment.sections[i].address &+ slide
            if segment.sections[i].offset != 0 {
                guard UInt64(segment.sections[i].offset) >= original.fileOffset else {
                    throw PatcherError.invalidFormat("\(item.image.identifier) section offset is before its segment")
                }
                let moved = segment.fileOffset + UInt64(segment.sections[i].offset) - original.fileOffset
                guard let offset = UInt32(exactly: moved) else {
                    throw PatcherError.invalidFormat("\(item.image.identifier) section offset does not fit")
                }
                segment.sections[i].offset = offset
            }
        }
        var next = item
        next.slide[original.name] = slide
        next.segments.append(segment)
        cursor += align(max(segment.memorySize, segment.fileSize), KDKMachO.pageSize)
        return next
    }

    static func placeHeaderBlob(_ item: Placed, at header: UInt64, base: UInt64) throws -> Placed {
        var next = item
        next.entryAddress = header
        for original in item.image.commands.compactMap(\.segment) {
            var segment = original
            let address = header + original.fileOffset
            segment.address = address
            segment.fileOffset = address - base
            next.slide[original.name] = address &- original.address
            next.segments.append(segment)
        }
        if let index = next.segments.firstIndex(where: { $0.name == "__LINKEDIT" }) {
            let end = next.segments[index].address + next.segments[index].memorySize
            next.segments[index].address = header
            next.segments[index].fileOffset = header - base
            next.segments[index].memorySize = align(max(end - header, UInt64(item.image.bytes.count)), KDKMachO.pageSize)
            next.segments[index].fileSize = next.segments[index].memorySize
        }
        return next
    }

    static func remap(_ address: UInt64, in placed: Placed) -> UInt64? {
        let segments = placed.image.commands.compactMap(\.segment)
        // Packed segments are contiguous, so one segment's end is the next
        // segment's start. The segment that contains the address owns it.
        for segment in segments where segment.contains(address) {
            if let slide = placed.slide[segment.name] {
                return address &+ slide
            }
        }
        for segment in segments where address == segment.address &+ segment.memorySize {
            if let slide = placed.slide[segment.name] {
                return address &+ slide
            }
        }
        return nil
    }

    // MARK: - Emit

    /// Every segment lands at `address - base`, the layout the collection fixup walk reads.
    static func emitPlaced(
        _ placed: [Placed], base: UInt64, original: KDKKernelCollection?, prelink: [[String: Any]],
        infoAddress: UInt64, infoReserve: Int,
    ) throws -> Data {
        var end: UInt64 = 0x4000
        for item in placed where !item.image.codeless {
            for segment in item.segments {
                end = max(end, segment.fileOffset + align(max(segment.fileSize, 1), 1))
                end = max(end, segment.address - base + align(segment.memorySize, KDKMachO.pageSize))
            }
        }
        var file = [UInt8](repeating: 0, count: Int(align(end, KDKMachO.pageSize)))
        var fixups: [(address: UInt64, target: UInt64, auth: UInt64?, owner: String)] = []

        for item in placed where !item.image.codeless {
            try writePlaced(item, into: &file, base: base, fixups: &fixups)
        }
        // iBoot's __DATA_SPTM range is the early copy. The kernel reads the
        // copy that writePlaced stored at the start of __DATA.
        if let kernel = placed.first,
           let source = kernel.image.commands.compactMap(\.segment).first(where: { $0.name == "__DATA_SPTM" }),
           source.fileSize > 0,
           let early = collectionSegments(placed, base: base, infoAddress: infoAddress, infoSize: UInt64(infoReserve), original: original)
            .first(where: { $0.name == "__DATA_SPTM" })
        {
            let from = Int(source.fileOffset)
            let count = Int(source.fileSize)
            let dest = Int(early.fileOffset)
            guard from + count <= kernel.image.bytes.count, dest + count <= file.count else {
                throw PatcherError.invalidFormat("the kernel __DATA_SPTM segment does not fit in the collection")
            }
            file.replaceSubrange(dest ..< dest + count, with: kernel.image.bytes[from ..< from + count])
        }
        let byID = Dictionary(uniqueKeysWithValues: placed.map { ($0.image.identifier, $0) })
        // Resolve records an unbound weak bind as target 0 with no owner. Kexts
        // are packed from address 0, so a real rebase can also target 0. Only the
        // unbound slot stays a raw zero and stays out of the fixup chain: a
        // format-8 target of 0 is the collection header, and slide would turn a
        // chained zero into a pointer to that header.
        var nulls = 0
        for site in fixups where site.target == 0 && site.owner.isEmpty {
            guard site.address >= base, let offset = Int(exactly: site.address - base), offset + 8 <= file.count else {
                throw PatcherError.invalidFormat("kernelcache null fixup is outside the collection")
            }
            file.replaceSubrange(offset ..< offset + 8, with: [UInt8](repeating: 0, count: 8))
            nulls += 1
        }
        if nulls > 0 {
            print("  [kc] left \(nulls) unbound weak pointers as null")
        }
        fixups.removeAll { $0.target == 0 && $0.owner.isEmpty }
        for index in fixups.indices {
            // Targets are still standalone addresses here. Kext addresses start
            // at 0, below the collection base, and remap moves them into place.
            guard let owner = byID[fixups[index].owner], let moved = remap(fixups[index].target, in: owner) else {
                throw PatcherError.invalidFormat("kernelcache rebase to 0x\(String(fixups[index].target, radix: 16)) is outside \(fixups[index].owner)")
            }
            guard moved >= base else {
                throw PatcherError.invalidFormat("kernelcache rebase to 0x\(String(moved, radix: 16)) landed below the collection")
            }
            fixups[index].target = moved
        }

        let info = try prelinkBlob(prelink)
        guard info.count <= infoReserve else {
            throw PatcherError.invalidFormat("the mixed kernelcache prelink info outgrew its reserved segment")
        }
        let infoOffset = infoAddress - base
        if Int(infoOffset) + infoReserve > file.count {
            file += [UInt8](repeating: 0, count: Int(infoOffset) + infoReserve - file.count)
        }
        file.replaceSubrange(Int(infoOffset) ..< Int(infoOffset) + infoReserve, with: [UInt8](repeating: 0, count: infoReserve))
        file.replaceSubrange(Int(infoOffset) ..< Int(infoOffset) + info.count, with: info)

        let fixupBlob = try chainedFixups(fixups, base: base, segments: collectionSegments(placed, base: base, infoAddress: infoAddress, infoSize: UInt64(infoReserve), original: original))
        let fixupAddress = align(base + UInt64(file.count), 8)
        let fixupOffset = fixupAddress - base
        if Int(fixupOffset) + fixupBlob.count > file.count {
            file += [UInt8](repeating: 0, count: Int(fixupOffset) + fixupBlob.count - file.count)
        }
        file.replaceSubrange(Int(fixupOffset) ..< Int(fixupOffset) + fixupBlob.count, with: fixupBlob)
        // Pointer slots hold the chain encoding, which the collection fixup walk reads.
        try encodeChains(&file, fixups: fixups, base: base)

        let segments = collectionSegments(placed, base: base, infoAddress: infoAddress, infoSize: UInt64(infoReserve), original: original, linkeditEnd: fixupOffset + UInt64(fixupBlob.count))
        let header = collectionHeader(
            placed: placed, base: base, segments: segments, original: original,
            fixupOffset: fixupOffset, fixupSize: UInt64(fixupBlob.count),
        )
        guard header.count <= 0x4000 else {
            throw PatcherError.invalidFormat("kernel collection header is \(header.count) bytes")
        }
        file.replaceSubrange(0 ..< header.count, with: header)
        // Export seals corecrypto before the link. Retargeting its branches
        // changes __text, so the FIPS seal has to be computed again over the
        // finished collection. Finalize refuses to rewrite stub calls when
        // that seal is stale.
        try resealFIPS(&file, placed: placed, base: base)
        return Data(file)
    }

    static func writePlaced(_ item: Placed, into file: inout [UInt8], base: UInt64, fixups: inout [(address: UInt64, target: UInt64, auth: UInt64?, owner: String)]) throws {
        let image = item.image
        for segment in image.commands.compactMap(\.segment) {
            guard let slide = item.slide[segment.name], segment.fileSize > 0 else { continue }
            let source = Int(segment.fileOffset)
            let count = Int(segment.fileSize)
            guard source + count <= image.bytes.count else {
                throw PatcherError.invalidFormat("\(image.identifier) segment \(segment.name) is truncated")
            }
            guard segment.address &+ slide >= base, let dest = Int(exactly: (segment.address &+ slide) - base),
                  dest + count <= file.count
            else {
                throw PatcherError.invalidFormat("\(image.identifier) does not fit in the collection")
            }
            file.replaceSubrange(dest ..< dest + count, with: image.bytes[source ..< source + count])
        }
        // Entry header and load commands, rewritten for the collection.
        let entryAddress = item.entryAddress
        guard entryAddress >= base, let entryOffset = Int(exactly: entryAddress - base) else {
            throw PatcherError.invalidFormat("\(image.identifier) header is outside the collection")
        }
        // A pseudo-kext's header is not inside a segment. Copy the file as one
        // piece so the header and __LINKEDIT keep the layout extraction wrote.
        if item.slide["__TEXT"] == nil, !image.commands.contains(where: { $0.segment?.name == "__TEXT" }) {
            guard entryOffset + image.bytes.count <= file.count else {
                throw PatcherError.invalidFormat("\(image.identifier) does not fit in the collection")
            }
            file.replaceSubrange(entryOffset ..< entryOffset + image.bytes.count, with: image.bytes)
        }
        var commands = image.commands
        for i in commands.indices {
            if var segment = commands[i].segment, let slide = item.slide[segment.name] {
                let oldFile = segment.fileOffset
                segment.address &+= slide
                segment.fileOffset = segment.address - base
                for s in segment.sections.indices {
                    segment.sections[s].address &+= slide
                    if segment.sections[s].offset != 0 {
                        guard UInt64(segment.sections[s].offset) >= oldFile else {
                            throw PatcherError.invalidFormat("\(image.identifier) section offset is before its segment")
                        }
                        let moved = segment.fileOffset + UInt64(segment.sections[s].offset) - oldFile
                        guard let offset = UInt32(exactly: moved) else {
                            throw PatcherError.invalidFormat("\(image.identifier) section offset does not fit")
                        }
                        segment.sections[s].offset = offset
                    }
                }
                commands[i].segment = segment
            } else {
                relocateLinkedit(&commands[i], image: image, item: item, base: base)
            }
        }
        var header = image.header
        // The kernel tests MH_DYLIB_IN_CACHE to see that it is inside a fileset.
        // Export clears that bit for the standalone image. Leaving it clear makes
        // boot take the static-cache slide path, skip the collection fixups, and
        // panic in early VM bootstrap.
        header.flags |= KDKMachO.mhDylibInCache
        var encoded = header.bytes
        for command in commands {
            if let segment = command.segment {
                KDKMachO.write(segment, to: &encoded)
            } else {
                encoded += command.bytes
            }
        }
        guard entryOffset + encoded.count <= file.count else {
            throw PatcherError.invalidFormat("\(image.identifier) header does not fit")
        }
        file.replaceSubrange(entryOffset ..< entryOffset + encoded.count, with: encoded)

        try retargetCode(&file, item: item, base: base)
        try retargetSymbols(&file, item: item, base: base)
        // Extraction clears kmod_info.address and size so kmutil can fill them.
        // The in-process link has to write the placed header and executable size
        // itself: the restore kernel reads that address as the kext Mach-O header
        // before load fills a zero, and a zero leaves corecrypto unstarted.
        if image.identifier != "com.apple.kernel",
           let kmod = image.symbols.first(where: { $0.name == "_kmod_info" && $0.isDefinedInSection && $0.value != 0 }),
           let placedKmod = remap(kmod.value, in: item),
           let text = item.segments.first(where: { $0.name == "__TEXT" })
        {
            guard placedKmod >= base, let kmodOffset = Int(exactly: placedKmod - base),
                  kmodOffset + 0xA8 <= file.count
            else {
                throw PatcherError.invalidFormat("\(image.identifier) kmod_info is outside the collection")
            }
            guard let size = UInt32(exactly: text.memorySize) else {
                throw PatcherError.invalidFormat("\(image.identifier) executable size does not fit")
            }
            file.setLE(item.entryAddress, at: kmodOffset + 0x9C)
            file.setLE(size, at: kmodOffset + 0xA4)
        }

        for (address, rebase) in image.rebases {
            guard let placedAddress = remap(address, in: item) else {
                throw PatcherError.invalidFormat("\(image.identifier) fixup at 0x\(String(address, radix: 16)) is outside the placed image")
            }
            // Targets stay at their standalone addresses until every image is placed.
            fixups.append((placedAddress, rebase.target, rebase.auth, rebase.owner))
        }
    }

    /// HMAC-SHA256 of each sealed image's placed `__text`, keyed with one zero byte.
    static func resealFIPS(_ file: inout [UInt8], placed: [Placed], base: UInt64) throws {
        for item in placed where !item.image.codeless {
            let sections = item.segments.flatMap(\.sections)
            guard let hmacs = sections.first(where: { $0.segmentName == "__TEXT" && $0.name == "__fips_hmacs" }) else { continue }
            guard let text = sections.first(where: { $0.segmentName == "__TEXT" && $0.name == "__text" })
                ?? sections.first(where: { $0.segmentName == "__TEXT_EXEC" && $0.name == "__text" }),
                hmacs.size >= 32
            else {
                throw PatcherError.invalidFormat("\(item.image.identifier) has __fips_hmacs but no __text to seal")
            }
            guard hmacs.address >= base, text.address >= base,
                  let seal = Int(exactly: hmacs.address - base),
                  let start = Int(exactly: text.address - base),
                  seal + 32 <= file.count, start >= 0, Int(text.size) <= file.count - start
            else {
                throw PatcherError.invalidFormat("\(item.image.identifier) FIPS seal is outside the collection")
            }
            let mac = HMAC<SHA256>.authenticationCode(
                for: file[start ..< start + Int(text.size)],
                using: SymmetricKey(data: [UInt8(0)]),
            )
            file.replaceSubrange(seal ..< seal + 32, with: Array(mac))
            print("  [kc] resealed \(item.image.identifier)")
        }
    }

    /// Remap a standalone address if it belongs to any placed image. Called again
    /// after all images are written, from `emitPlaced`, for cross-image targets.
    static func remapAnywhere(_ address: UInt64, placed: [Placed]) -> UInt64? {
        for item in placed {
            if let moved = remap(address, in: item) { return moved }
        }
        return nil
    }

    static func relocateLinkedit(_ command: inout KDKMachO.LoadCommand, image: Image, item: Placed, base: UInt64) {
        guard let link = image.commands.compactMap(\.segment).first(where: { $0.name == "__LINKEDIT" }),
              let slide = item.slide["__LINKEDIT"] else { return }
        let newLink = link.fileOffset &+ slide // standalone file offset plus... identity uses address
        let placedLinkFile = (link.address &+ slide) - base
        let delta = Int64(placedLinkFile) - Int64(link.fileOffset)
        func bump(_ field: Int) {
            guard field + 4 <= command.bytes.count else { return }
            let old = command.bytes.le(UInt32.self, field)
            if old != 0, let moved = UInt32(exactly: Int64(old) + delta) {
                command.bytes.setLE(moved, at: field)
            }
        }
        switch command.command {
        case KDKMachO.lcSymtab: bump(8); bump(16)
        case KDKMachO.lcDysymtab:
            for field in [32, 40, 48, 56, 64, 72] { bump(field) }
        case KDKMachO.lcDyldChainedFixups, KDKMachO.lcFunctionStarts, KDKMachO.lcDataInCode,
             KDKMachO.lcDyldExportsTrie, KDKMachO.lcCodeSignature, KDKMachO.lcSegmentSplitInfo:
            bump(8)
        default: break
        }
        _ = newLink
    }

    static func retargetCode(_ file: inout [UInt8], item: Placed, base: UInt64) throws {
        let image = item.image
        for section in image.commands.compactMap(\.segment).flatMap(\.sections) where section.size >= 4 && section.flags & 0x8000_0400 != 0 {
            var address = section.address
            let end = section.address + section.size
            while address + 4 <= end {
                guard let oldOff = fileOffsetInImage(image, address: address) else { break }
                let word = try image.bytes.u32(oldOff, image.identifier)
                guard let newPC = remap(address, in: item) else { address += 4; continue }
                guard newPC >= base, let newOff = Int(exactly: newPC - base), newOff + 4 <= file.count else {
                    throw PatcherError.invalidFormat("\(image.identifier) code at 0x\(String(address, radix: 16)) landed outside the collection")
                }
                if word & 0x9F00_0000 == 0x9000_0000 {
                    let page = KDKInstruction.adrp(word, address)
                    if let target = try pageTarget(image, adrp: address, page: page), let moved = remap(target, in: item),
                       let encoded = ARM64Encoder.encodeADRP(rd: word & 31, pc: newPC, target: moved)
                    {
                        file.replaceSubrange(newOff ..< newOff + 4, with: [UInt8](encoded))
                        if let pair = try pageOffsetInstruction(image, after: address, register: word & 31),
                           let movedPair = remap(pair.address, in: item),
                           let rewritten = ARM64Encoder.retargetPageOffset(pair.word, offset: UInt32(moved & 0xFFF))
                        {
                            guard movedPair >= base, let pairOff = Int(exactly: movedPair - base), pairOff + 4 <= file.count else {
                                throw PatcherError.invalidFormat("\(image.identifier) page offset landed outside the collection")
                            }
                            file.replaceSubrange(pairOff ..< pairOff + 4, with: [UInt8](rewritten))
                        }
                    }
                } else if let target = KDKInstruction.branch(word, address), remap(target, in: item) != nil,
                          ARM64Inst.isBorBL(word), let moved = remap(target, in: item)
                {
                    let delta = Int(Int64(bitPattern: moved) &- Int64(bitPattern: newPC))
                    let encoded = word & 0x8000_0000 == 0
                        ? ARM64Encoder.encodeB(from: 0, to: delta)
                        : ARM64Encoder.encodeBL(from: 0, to: delta)
                    if let encoded {
                        file.replaceSubrange(newOff ..< newOff + 4, with: [UInt8](encoded))
                    }
                }
                address += 4
            }
        }
    }

    static func pageTarget(_ image: Image, adrp: UInt64, page: UInt64) throws -> UInt64? {
        let adrpOff = fileOffsetInImage(image, address: adrp) ?? 0
        let register = try image.bytes.u32(adrpOff, image.identifier) & 31
        guard let pair = try pageOffsetInstruction(image, after: adrp, register: register) else {
            return contains(image, page) ? page : nil
        }
        guard let scale = pageOffsetScale(pair.word) else { return nil }
        let target = page + UInt64(((pair.word >> 10) & 0xFFF) * scale)
        return contains(image, target) ? target : nil
    }

    static func pageOffsetInstruction(_ image: Image, after adrp: UInt64, register: UInt32) throws -> (address: UInt64, word: UInt32)? {
        var address = adrp + 4
        for _ in 0 ..< 8 {
            guard let off = fileOffsetInImage(image, address: address) else { return nil }
            let word = try image.bytes.u32(off, image.identifier)
            if pageOffsetScale(word) != nil, (word >> 5) & 31 == register {
                return (address, word)
            }
            address += 4
        }
        return nil
    }

    static func pageOffsetScale(_ word: UInt32) -> UInt32? {
        // ADD/SUB immediate and unsigned LDR/STR, the forms retargetPageOffset accepts.
        // A 128-bit load or store uses size 0 and scales its immediate by 16.
        // Treating that immediate as a byte offset aims the ADRP at the wrong
        // address, and pmap_bootstrap then loads kernel_pmap bounds from the
        // wrong place.
        if word & 0x7F00_0000 == 0x1100_0000 || word & 0x7F00_0000 == 0x5100_0000 { return (word >> 22) & 1 == 1 ? 4096 : 1 }
        if word & 0x3B00_0000 == 0x3900_0000 {
            let size = (word >> 30) & 3
            if size == 0, word & 0x0480_0000 == 0x0480_0000 { return 16 }
            return 1 << size
        }
        return nil
    }

    static func retargetSymbols(_ file: inout [UInt8], item: Placed, base: UInt64) throws {
        guard let symtab = item.image.commands.first(where: { $0.command == KDKMachO.lcSymtab }),
              let link = item.image.commands.compactMap(\.segment).first(where: { $0.name == "__LINKEDIT" }),
              let slide = item.slide["__LINKEDIT"] else { return }
        guard symtab.bytes.count >= 24 else { return }
        let oldSym = Int(symtab.bytes.le(UInt32.self, 8))
        let count = Int(symtab.bytes.le(UInt32.self, 12))
        let placedSym = Int(Int64(oldSym) + Int64((link.address &+ slide) - base) - Int64(link.fileOffset))
        for index in 0 ..< count {
            let at = placedSym + index * KDKMachO.nlistSize
            guard at >= 0, at + 16 <= file.count else { break }
            let type = file[at + 4]
            let value = file.le(UInt64.self, at + 8)
            if type & 0x0E == 0x0E, value != 0, let moved = remap(value, in: item) {
                file.setLE(moved, at: at + 8)
            }
        }
    }

    // MARK: - Collection metadata

    static func collectionSegments(
        _ placed: [Placed], base: UInt64, infoAddress: UInt64, infoSize: UInt64,
        original: KDKKernelCollection?, linkeditEnd: UInt64? = nil,
    ) -> [KDKMachO.Segment] {
        var segments: [KDKMachO.Segment] = []
        for name in collectionSegmentOrder {
            if name == "__TEXT" {
                // Header only. Image __TEXT lives in __PRELINK_TEXT.
                segments.append(segment(name: name, address: base, size: 0x4000, file: 0, prot: 1, original: original))
                continue
            }
            if name == "__PRELINK_INFO" {
                segments.append(segment(name: name, address: infoAddress, size: align(infoSize, KDKMachO.pageSize), file: infoAddress - base, prot: 1, original: original))
                continue
            }
            if name == "__DATA_SPTM" {
                guard let kernel = placed.first,
                      let source = kernel.image.commands.compactMap(\.segment).first(where: { $0.name == "__DATA_SPTM" })
                else { continue }
                let size = align(max(source.memorySize, source.fileSize), KDKMachO.pageSize)
                let constParts = placed.flatMap(\.segments).filter {
                    collectionSegment(for: $0.name) == "__DATA_CONST" && ($0.memorySize > 0 || $0.fileSize > 0)
                }
                guard let last = constParts.max(by: { $0.address + $0.memorySize < $1.address + $1.memorySize }) else { continue }
                let start = align(last.address + align(max(last.memorySize, last.fileSize), KDKMachO.pageSize), KDKMachO.pageSize)
                segments.append(segment(name: name, address: start, size: size, file: start - base, prot: 1, original: original))
                continue
            }
            let parts = placed.flatMap(\.segments).filter {
                collectionSegment(for: $0.name) == name && ($0.memorySize > 0 || $0.fileSize > 0)
            }
            guard let first = parts.min(by: { $0.address < $1.address }),
                  let last = parts.max(by: { $0.address + $0.memorySize < $1.address + $1.memorySize }) else { continue }
            var start = first.address
            var file = first.fileOffset
            if name == "__TEXT" {
                start = base
                file = 0
            }
            var end = last.address + align(max(last.memorySize, last.fileSize), KDKMachO.pageSize)
            if name == "__LINKEDIT", let linkeditEnd {
                end = max(end, base + linkeditEnd)
            }
            let prot = original?.segments.first { $0.name == name }
            segments.append(segment(
                name: name, address: start, size: end - start, file: file,
                prot: prot?.initialProtection ?? (name.contains("TEXT") ? 5 : 3),
                original: original,
            ))
        }
        return segments
    }

    static func segment(name: String, address: UInt64, size: UInt64, file: UInt64, prot: UInt32, original: KDKKernelCollection?) -> KDKMachO.Segment {
        let source = original?.segments.first { $0.name == name }
        // Fileset boot reads the collection header. KLD looks up
        // __PRELINK_INFO,__info there and loads the section size with no null
        // check, so a segment written with no sections panics as soon as
        // startup extensions are read. Stock collections name __text and __info.
        let sections = collectionSections(name: name, address: address, size: size, file: file, source: source)
        return KDKMachO.Segment(
            command: KDKMachO.lcSegment64,
            commandSize: UInt32(KDKMachO.segmentCommandSize + sections.count * KDKMachO.sectionSize),
            name: name, address: address, memorySize: size, fileOffset: file, fileSize: size,
            maxProtection: source?.maxProtection ?? prot, initialProtection: source?.initialProtection ?? prot,
            sectionCount: UInt32(sections.count), flags: source?.flags ?? 0, sections: sections,
        )
    }

    /// The two sections a stock collection header carries. Every other
    /// collection segment is sectionless.
    static func collectionSections(
        name: String, address: UInt64, size: UInt64, file: UInt64, source: KDKMachO.Segment?,
    ) -> [KDKMachO.Section] {
        let sectionName: String
        let flags: UInt32
        switch name {
        case "__PRELINK_TEXT":
            sectionName = "__text"
            flags = 0x8000_0400
        case "__PRELINK_INFO":
            sectionName = "__info"
            flags = 0
        default:
            return []
        }
        let template = source?.sections.first { $0.name == sectionName }
        return [KDKMachO.Section(
            name: sectionName, segmentName: name, address: address, size: size,
            offset: UInt32(file), align: template?.align ?? 0,
            relocationOffset: 0, relocationCount: 0,
            flags: template?.flags ?? flags,
            reserved1: 0, reserved2: 0, reserved3: 0,
        )]
    }

    static func collectionHeader(
        placed: [Placed], base: UInt64, segments: [KDKMachO.Segment], original: KDKKernelCollection?,
        fixupOffset: UInt64, fixupSize: UInt64,
    ) -> [UInt8] {
        var commands: [UInt8] = []
        for segment in segments {
            KDKMachO.write(segment, to: &commands)
        }
        if let thread = original?.unixThread ?? placed.first?.image.commands.first(where: { $0.command == KDKMachO.lcUnixThread }) {
            var raw = thread.bytes
            if let kernel = placed.first, raw.count >= 280 {
                // LC_UNIXTHREAD: cmd, cmdsize, flavor, count, then the
                // arm_thread_state64. PC is the register after x0–x28, fp, lr and sp.
                let pcAt = 272
                // The staged kernel's thread was rewritten by extraction. The
                // collection thread still names the stock entry, which is not
                // an address in that standalone kernel once export packed it.
                let staged = kernel.image.commands.first { $0.command == KDKMachO.lcUnixThread }
                let old = (staged?.bytes.count ?? 0) >= 280 ? staged!.bytes.le(UInt64.self, pcAt) : raw.le(UInt64.self, pcAt)
                if let moved = remap(old, in: kernel) {
                    raw.setLE(moved, at: pcAt)
                } else if let boot = kernel.segments.first(where: { $0.name == "__TEXT_BOOT_EXEC" }) {
                    raw.setLE(boot.address, at: pcAt)
                }
            }
            commands += raw
        }
        for item in placed where !item.image.codeless {
            let address = item.entryAddress
            commands += filesetEntry(identifier: item.image.identifier, address: address, fileOffset: address - base)
        }
        var fixup: [UInt8] = []
        for word: UInt32 in [KDKMachO.lcDyldChainedFixups, 16, UInt32(fixupOffset), UInt32(fixupSize)] {
            fixup.appendLE(word)
        }
        commands += fixup
        let cpu = original?.header.cpuSubtype ?? placed.first?.image.header.cpuSubtype ?? 2
        var header = KDKMachO.Header(
            magic: KDKMachO.magic64, cpuType: 0x0100_000C, cpuSubtype: cpu,
            fileType: KDKMachO.mhFileset, commandCount: UInt32(segments.count + 1 + placed.filter { !$0.image.codeless }.count + 1),
            commandsSize: UInt32(commands.count), flags: original?.header.flags ?? 0x0020_0085, reserved: 0,
        )
        // Recount commands from the bytes actually written.
        header.commandCount = UInt32(segments.count + (original?.unixThread != nil || placed.first?.image.commands.contains { $0.command == KDKMachO.lcUnixThread } == true ? 1 : 0) + placed.filter { !$0.image.codeless }.count + 1)
        return header.bytes + commands
    }

    static func filesetEntry(identifier: String, address: UInt64, fileOffset: UInt64) -> [UInt8] {
        var name = Array(identifier.utf8) + [0]
        let size = align(UInt64(32 + name.count), 8)
        name += [UInt8](repeating: 0, count: Int(size) - 32 - name.count)
        var raw: [UInt8] = []
        raw.appendLE(KDKMachO.lcFilesetEntry)
        raw.appendLE(UInt32(size))
        raw.appendLE(address)
        raw.appendLE(fileOffset)
        raw.appendLE(UInt32(32))
        raw.appendLE(UInt32(0))
        raw += name
        return raw
    }

    /// Codeless kexts and the KPI interfaces use this load address. The kernel
    /// skips the executable path for it, and those entries have no kmod_info.
    static let codelessLoadAddress: UInt64 = 0x7fff_ffff_ffff_ffff

    /// `placedKmod` is false while the blob size is only an estimate: `__DATA`
    /// is not placed yet, so `_kmod_info` cannot be remapped. The estimate still
    /// writes an address of the same width.
    static func prelinkInfo(_ item: Placed, placedKmod: Bool) throws -> [String: Any] {
        // A cached KDK can still carry the prelink addresses of the collection
        // it was extracted from. Those addresses are not in this mix.
        var info = item.image.info.filter { !$0.key.hasPrefix("_Prelink") }
        info["CFBundleIdentifier"] = item.image.identifier
        if !item.image.path.isEmpty {
            info["_PrelinkBundlePath"] = "/System/Library/Extensions/\(item.image.path)"
        }
        let executable = info["CFBundleExecutable"] as? String ?? ""
        let resource = isKernelResource(info, identifier: item.image.identifier)
        let kmod = item.image.symbols.first { $0.name == "_kmod_info" && $0.isDefinedInSection && $0.value != 0 }
        let text = item.segments.first(where: { $0.name == "__TEXT" })
        // Codeless kexts and KPI interfaces use the sentinel load address and
        // have no kmod_info. The kernel still calls setVMAttributes for them.
        // An interface returns before it reads kmod_info. Any other kext that
        // declares an executable reaches that read with a null pointer and panics.
        if resource || item.image.codeless || text == nil {
            if !resource, !executable.isEmpty {
                throw PatcherError.invalidFormat("\(item.image.identifier) declares an executable and has no placed image")
            }
            if resource {
                info["OSKernelResource"] = true
            }
            info["_PrelinkExecutableLoadAddr"] = codelessLoadAddress
            info["_PrelinkExecutableSourceAddr"] = codelessLoadAddress
            return info
        }
        if !executable.isEmpty {
            info["_PrelinkExecutableRelativePath"] = executable
        }
        guard let kmod, let text else {
            throw PatcherError.invalidFormat("\(item.image.identifier) has no _kmod_info")
        }
        info["_PrelinkExecutableLoadAddr"] = text.address
        // Stock prelink size is the kext __TEXT vmsize, the span that starts at
        // the load address. The other segments are mapped by their own vmaddrs.
        info["_PrelinkExecutableSize"] = text.memorySize
        info["_PrelinkExecutableSourceAddr"] = text.address
        if let address = remap(kmod.value, in: item) {
            info["_PrelinkKmodInfo"] = address
        } else if !placedKmod {
            info["_PrelinkKmodInfo"] = text.address
        } else {
            throw PatcherError.invalidFormat("\(item.image.identifier) _kmod_info is outside the placed segments")
        }
        return info
    }

    static func prelinkBlob(_ infos: [[String: Any]]) throws -> [UInt8] {
        // Kernel addresses do not fit in a signed 64-bit integer. Apple's own
        // prelink XML stores them as the same bits written negative.
        let plist = ["_PrelinkInfoDictionary": infos.map { plistSafe($0) }]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        return [UInt8](data)
    }

    static func plistSafe(_ value: Any) -> Any {
        if let number = value as? UInt64 {
            return NSNumber(value: Int64(bitPattern: number))
        }
        if let dict = value as? [String: Any] {
            return dict.mapValues { plistSafe($0) }
        }
        if let array = value as? [Any] {
            return array.map { plistSafe($0) }
        }
        return value
    }

    // MARK: - Collection fixups

    /// DYLD_CHAINED_PTR_64_KERNEL_CACHE: 16 KiB pages, 4-byte stride, 12-bit next.
    static let collectionPageSize: UInt64 = 0x4000
    static let collectionPointerFormat: UInt16 = 8

    static func chainedFixups(_ fixups: [(address: UInt64, target: UInt64, auth: UInt64?, owner: String)], base: UInt64, segments: [KDKMachO.Segment]) throws -> [UInt8] {
        let sites = fixups.sorted { $0.address < $1.address }
        var starts: [UInt8] = []
        starts.appendLE(UInt32(segments.count))
        starts += [UInt8](repeating: 0, count: segments.count * 4)
        for (index, segment) in segments.enumerated() {
            let pages = Int(align(segment.memorySize, collectionPageSize) / collectionPageSize)
            let inSegment = sites.filter { $0.address >= segment.address && $0.address < segment.address + segment.memorySize }
            guard pages > 0, pages <= Int(UInt16.max), !inSegment.isEmpty else { continue }
            var pageStarts = [UInt16](repeating: 0xFFFF, count: pages)
            for page in 0 ..< pages {
                let pageAddress = segment.address + UInt64(page) * collectionPageSize
                let pageSites = inSegment.filter { $0.address >= pageAddress && $0.address < pageAddress + collectionPageSize }
                guard !pageSites.isEmpty else { continue }
                var chains: [UInt16] = []
                for i in pageSites.indices {
                    let gap = i == 0 ? 0 : pageSites[i].address - pageSites[i - 1].address
                    if i == 0 || gap % 4 != 0 || gap / 4 > 0xFFF {
                        chains.append(UInt16(pageSites[i].address - pageAddress))
                    }
                }
                if chains.count == 1 {
                    pageStarts[page] = chains[0]
                } else {
                    // This kernel's collection slide stops at a page with more
                    // than one chain start, and the caller ignores that failure.
                    throw PatcherError.invalidFormat("kernelcache fixup page needs more than one chain")
                }
            }
            starts.pad(to: 8)
            starts.setLE(UInt32(starts.count), at: 4 + index * 4)
            starts.appendLE(UInt32(22 + 2 * pageStarts.count))
            starts.appendLE(UInt16(collectionPageSize))
            starts.appendLE(collectionPointerFormat)
            starts.appendLE(segment.address - base)
            starts.appendLE(UInt32(0))
            starts.appendLE(UInt16(pageStarts.count))
            for start in pageStarts { starts.appendLE(start) }
        }
        var out: [UInt8] = []
        for word: UInt32 in [0, 32, 32 + UInt32(starts.count), 32 + UInt32(starts.count), 0, 1, 0] {
            out.appendLE(word)
        }
        out.padTo(32)
        out += starts
        out.pad(to: 8)
        return out
    }

    static func encodeChains(_ file: inout [UInt8], fixups: [(address: UInt64, target: UInt64, auth: UInt64?, owner: String)], base: UInt64) throws {
        let sites = fixups.sorted { $0.address < $1.address }
        for (index, site) in sites.enumerated() {
            guard site.address >= base, let offset = Int(exactly: site.address - base), offset + 8 <= file.count else {
                throw PatcherError.invalidFormat("kernelcache fixup at 0x\(String(site.address, radix: 16)) is outside the collection")
            }
            guard site.target >= base else {
                throw PatcherError.invalidFormat("kernelcache rebase to 0x\(String(site.target, radix: 16)) landed below the collection")
            }
            var next: UInt64 = 0
            if index + 1 < sites.count {
                let delta = sites[index + 1].address - site.address
                let samePage = (site.address & ~(collectionPageSize - 1)) == (sites[index + 1].address & ~(collectionPageSize - 1))
                if samePage, delta % 4 == 0, delta / 4 <= 0xFFF {
                    next = delta / 4
                }
            }
            // target:30, cache level 0, PAC bits 32...50, next:12, auth:1.
            // Target 0 means the collection header. Callers leave NULL slots out
            // of this list, so every site here names a real address.
            let field = site.target - base
            var word = (next & 0xFFF) << 51
            word |= field & 0x3FFF_FFFF
            if let auth = site.auth {
                word |= 1 << 63 | (auth & 0x0007_FFFF_0000_0000)
            }
            file.setLE(word, at: offset)
        }
    }

    // MARK: - Wrap

    /// The fileset rules SPTM boot reads before the first VM allocation.
    /// A kernel that misses them reaches `pmap_steal_memory` and panics when
    /// the first page cannot be mapped.
    static func validateFileset(_ collection: Data, base: UInt64) throws {
        let image = try KDKKernelCollection(collection)
        guard let entry = image.entries.first(where: { $0.identifier == "com.apple.kernel" }) else {
            throw PatcherError.invalidFormat("the mixed kernelcache has no kernel fileset entry")
        }
        let kernel = try KDKImage(entry: entry, in: image)
        guard kernel.header.flags & KDKMachO.mhDylibInCache != 0 else {
            throw PatcherError.invalidFormat("the mixed kernel is not marked as part of the fileset")
        }
        guard kernel.commands.first?.segment?.name == "__TEXT" else {
            throw PatcherError.invalidFormat("the mixed kernel's first load command is not __TEXT")
        }
        func kernelSegment(_ name: String) throws -> KDKMachO.Segment {
            guard let segment = kernel.segments.first(where: { $0.name == name }) else {
                throw PatcherError.invalidFormat("the mixed kernel has no \(name) segment")
            }
            return segment
        }
        func collectionSegment(_ name: String) throws -> KDKMachO.Segment {
            guard let segment = image.segments.first(where: { $0.name == name }) else {
                throw PatcherError.invalidFormat("the mixed kernelcache has no \(name) segment")
            }
            return segment
        }
        let last = try kernelSegment("__LAST")
        let lastConst = try kernelSegment("__LASTDATA_CONST")
        let prelinkData = try kernelSegment("__PRELINK_DATA")
        let prelinkText = try kernelSegment("__PRELINK_TEXT")
        let prelinkInfo = try kernelSegment("__PRELINK_INFO")
        let textExec = try collectionSegment("__TEXT_EXEC")
        let dataConst = try collectionSegment("__DATA_CONST")
        let data = try collectionSegment("__DATA")
        let collectionPrelinkText = try collectionSegment("__PRELINK_TEXT")
        let collectionPrelinkInfo = try collectionSegment("__PRELINK_INFO")
        guard collectionPrelinkText.sections.contains(where: { $0.name == "__text" && $0.size > 0 }) else {
            throw PatcherError.invalidFormat("the mixed kernelcache __PRELINK_TEXT has no __text section")
        }
        guard let infoSection = collectionPrelinkInfo.sections.first(where: { $0.name == "__info" }),
              infoSection.size > 0,
              infoSection.address == collectionPrelinkInfo.address
        else {
            throw PatcherError.invalidFormat("the mixed kernelcache __PRELINK_INFO has no __info section")
        }
        guard last.address >= textExec.address, last.address + last.memorySize <= textExec.address + textExec.memorySize else {
            throw PatcherError.invalidFormat("the mixed kernel __LAST is outside the collection __TEXT_EXEC")
        }
        guard lastConst.memorySize > 0,
              lastConst.address >= dataConst.address,
              lastConst.address + lastConst.memorySize <= dataConst.address + dataConst.memorySize
        else {
            throw PatcherError.invalidFormat("the mixed kernel __LASTDATA_CONST is outside the collection __DATA_CONST")
        }
        guard prelinkData.memorySize == 0, prelinkData.address >= data.address, prelinkData.address < data.address + data.memorySize else {
            throw PatcherError.invalidFormat("the mixed kernel __PRELINK_DATA is outside the collection __DATA")
        }
        guard prelinkText.memorySize == 0, prelinkInfo.memorySize == 0 else {
            throw PatcherError.invalidFormat("the mixed kernel prelink segments are not empty")
        }
        // The kernel slides _PrelinkKmodInfo and reads kmod_info.address from it
        // while the restore kernel loads its kexts. A missing or stale address
        // faults in that read.
        for info in try image.prelinkInfo() {
            guard let identifier = info["CFBundleIdentifier"] as? String else { continue }
            let load = (info["_PrelinkExecutableLoadAddr"] as? NSNumber)?.uint64Value
            if load == nil || load == codelessLoadAddress {
                let executable = info["CFBundleExecutable"] as? String ?? ""
                if !executable.isEmpty, !isKernelResource(info, identifier: identifier) {
                    throw PatcherError.invalidFormat("\(identifier) declares an executable and has no kmod_info")
                }
                if image.entries.contains(where: { $0.identifier == identifier }) {
                    throw PatcherError.invalidFormat("\(identifier) is a sentinel kext with a fileset entry")
                }
                continue
            }
            guard let kmod = (info["_PrelinkKmodInfo"] as? NSNumber)?.uint64Value, kmod != 0 else {
                throw PatcherError.invalidFormat("\(identifier) has no _PrelinkKmodInfo")
            }
            guard let entry = image.entries.first(where: { $0.identifier == identifier }) else {
                throw PatcherError.invalidFormat("\(identifier) has prelink info and no fileset entry")
            }
            let loaded = try KDKImage(entry: entry, in: image)
            guard loaded.segments.contains(where: { kmod >= $0.address && kmod < $0.address + $0.memorySize }) else {
                throw PatcherError.invalidFormat("\(identifier) _PrelinkKmodInfo is outside the kext")
            }
            guard kmod >= base, let kmodOffset = Int(exactly: kmod - base), kmodOffset + 0xA8 <= image.bytes.count else {
                throw PatcherError.invalidFormat("\(identifier) _PrelinkKmodInfo is outside the collection")
            }
            let recorded = try image.bytes.u64(kmodOffset + 0x9C)
            let recordedSize = try image.bytes.u32(kmodOffset + 0xA4)
            guard recorded == entry.address, recordedSize != 0 else {
                throw PatcherError.invalidFormat("\(identifier) kmod_info address or size was not filled")
            }
        }
        for item in image.entries {
            let loaded = try KDKImage(entry: item, in: image)
            guard loaded.header.flags & KDKMachO.mhDylibInCache != 0 else {
                throw PatcherError.invalidFormat("\(item.identifier) is not marked as part of the fileset")
            }
            if let link = loaded.segments.first(where: { $0.name == "__LINKEDIT" }), link.fileOffset != 0 || link.memorySize != 0 {
                guard link.address >= link.fileOffset, link.address - link.fileOffset == base else {
                    throw PatcherError.invalidFormat("\(item.identifier) __LINKEDIT does not share the collection base")
                }
            }
        }
    }

    static func wrap(_ payload: Data, original: Data) throws -> Data {
        let container: Data
        if let im4p = try? IM4P(original) {
            container = try IM4P(
                fourcc: im4p.fourcc,
                description: im4p.description,
                payload: payload,
                compression: nil,
            ).data
        } else {
            container = try IM4P(fourcc: "krnl", description: "KernelCacheBuilder", payload: payload, compression: nil).data
        }
        // The stock PAYP describes the shipped kernel. The mix has its own layout.
        return try KernelCachePAYP.replacing(in: container)
    }

    static func payload(of data: Data) throws -> Data {
        if let im4p = try? IM4P(data) { return try im4p.payload() }
        return data
    }

    static func collectionBase(_ payload: Data) throws -> UInt64 {
        if let collection = try? KDKKernelCollection(payload) {
            return collection.baseAddress
        }
        return 0xFFFF_FFF0_0700_4000
    }

    // MARK: - Helpers

    static func fileOffsetInImage(_ image: Image, address: UInt64) -> Int? {
        for segment in image.commands.compactMap(\.segment) where segment.contains(address) {
            return Int(segment.fileOffset + (address - segment.address))
        }
        return nil
    }

    static func contains(_ image: Image, _ address: UInt64) -> Bool {
        image.commands.compactMap(\.segment).contains { $0.contains(address) }
    }

    static func align(_ value: UInt64, _ alignment: UInt64) -> UInt64 {
        (value + alignment - 1) / alignment * alignment
    }

    static func cstring(_ bytes: [UInt8], _ offset: Int) -> String {
        guard offset >= 0, offset < bytes.count else { return "" }
        let end = bytes[offset...].firstIndex(of: 0) ?? bytes.endIndex
        return String(decoding: bytes[offset ..< end], as: UTF8.self)
    }

    static func signExtend(_ value: UInt64, bits: Int) -> Int64 {
        let shift = 64 - bits
        return Int64(bitPattern: value << shift) >> shift
    }
}

private extension [UInt8] {
    func u16(_ offset: Int, _ image: String) throws -> UInt16 {
        guard offset >= 0, offset + 2 <= count else {
            throw PatcherError.invalidFormat("\(image) chained fixups read past the end")
        }
        return le(UInt16.self, offset)
    }

    func u32(_ offset: Int, _ image: String) throws -> UInt32 {
        guard offset >= 0, offset + 4 <= count else {
            throw PatcherError.invalidFormat("\(image) read of 4 bytes at \(offset) is past the end")
        }
        return le(UInt32.self, offset)
    }

    func u64(_ offset: Int, _ image: String) throws -> UInt64 {
        guard offset >= 0, offset + 8 <= count else {
            throw PatcherError.invalidFormat("\(image) read of 8 bytes at \(offset) is past the end")
        }
        return le(UInt64.self, offset)
    }
}
