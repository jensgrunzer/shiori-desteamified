// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/

import CoreFoundation
import Darwin
import Foundation

/// Pure-Swift streaming reader and extractor for optical disc images using POSIX
/// pread/write with reused buffers (~2.5 MiB constant RAM for multi-GB DVDs):
/// - Alcohol 120% `.mds` + `.mdf` (single or split `.md0`/`.m00` volumes)
/// - Standalone `.mdf` (auto-probed sector stride: 2048/2336/2352/2368/2448)
/// - `.iso` (ISO 9660, Joliet UCS-2BE, and UDF 1.02-2.60)
/// - `.bin` + `.cue`
enum DiscImageExtractor {
    typealias Progress = (_ written: UInt64, _ total: UInt64, _ file: String) -> Void

    enum Failure: LocalizedError {
        case missingDataFile(String)
        case unreadableImage(String)
        case unsupportedFilesystem(String)
        case unsafePath(String)

        var errorDescription: String? {
            switch self {
            case let .missingDataFile(name): "Missing disc data file: \(name). Select .mds and .mdf together."
            case let .unreadableImage(msg): "Could not read disc image: \(msg)"
            case let .unsupportedFilesystem(msg): "Unsupported disc format: \(msg)"
            case let .unsafePath(path): "Disc image contains an invalid path: \(path)"
            }
        }
    }

    struct ExtractionSummary: Sendable {
        let filesystem: String
        let fileCount: Int
        let totalBytes: UInt64
    }

    static let supportedExtensions: Set<String> = ["mds", "mdf", "iso", "bin", "cue"]

    @discardableResult
    static func extract(
        primaryURL: URL,
        companions: [URL] = [],
        to destination: URL,
        progress: Progress? = nil
    ) throws -> ExtractionSummary {
        let ext = primaryURL.pathExtension.lowercased()
        let allInputs = ([primaryURL] + companions).uniquedByStandardizedPath()

        let dataFiles: [URL]
        let mdsURL: URL?
        let cueURL: URL?

        if ext == "mds" {
            mdsURL = primaryURL
            cueURL = nil
            dataFiles = resolveMDFVolumes(stemFrom: primaryURL, candidates: allInputs)
            guard !dataFiles.isEmpty else {
                let expected = primaryURL.deletingPathExtension().lastPathComponent + ".mdf"
                throw Failure.missingDataFile(expected)
            }
        } else if ext == "cue" {
            mdsURL = nil
            cueURL = primaryURL
            dataFiles = resolveCueDataFiles(cueURL: primaryURL, candidates: allInputs)
            guard !dataFiles.isEmpty else {
                throw Failure.missingDataFile(primaryURL.deletingPathExtension().lastPathComponent + ".bin")
            }
        } else if ext == "mdf" {
            mdsURL = allInputs.first { $0.pathExtension.lowercased() == "mds" }
                ?? siblingWithExtension("mds", for: primaryURL)
            cueURL = nil
            dataFiles = resolveMDFVolumes(stemFrom: primaryURL, candidates: allInputs)
        } else if ext == "bin" {
            mdsURL = nil
            cueURL = allInputs.first { $0.pathExtension.lowercased() == "cue" }
                ?? siblingWithExtension("cue", for: primaryURL)
            let bins = allInputs.filter { $0.pathExtension.lowercased() == "bin" }
            dataFiles = bins.isEmpty ? [primaryURL] : bins
        } else {
            mdsURL = nil
            cueURL = nil
            dataFiles = resolveISOVolumes(stemFrom: primaryURL, candidates: allInputs)
        }

        let multi = try MultiFileReader(urls: dataFiles)
        defer { multi.close() }

        let hints = collectTrackHints(mdsURL: mdsURL, cueURL: cueURL, totalSize: multi.totalSize)
        guard let layout = DiscSectorReader.detectLayout(reader: multi, hints: hints) else {
            throw Failure.unsupportedFilesystem("No ISO 9660, Joliet, or UDF filesystem found. Compressed/encrypted MDX or audio-only discs aren't supported.")
        }

        let sectorReader = DiscSectorReader(reader: multi, layout: layout)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        if let udfSummary = try? UDFReader.extract(from: sectorReader, to: destination, progress: progress),
           udfSummary.fileCount > 0 {
            return udfSummary
        }

        return try ISO9660Reader.extract(from: sectorReader, to: destination, progress: progress)
    }

    private static func resolveMDFVolumes(stemFrom primary: URL, candidates: [URL]) -> [URL] {
        let stem = primary.deletingPathExtension().lastPathComponent.lowercased()
        let fm = FileManager.default
        var pool = candidates
        let dir = primary.deletingLastPathComponent()
        if let names = try? fm.contentsOfDirectory(atPath: dir.path) {
            for n in names { pool.append(dir.appendingPathComponent(n)) }
        }
        let matching = pool.uniquedByStandardizedPath().filter { url in
            let s = url.deletingPathExtension().lastPathComponent.lowercased()
            let e = url.pathExtension.lowercased()
            guard s == stem else { return false }
            if e == "mdf" { return true }
            if e.hasPrefix("md"), e.count >= 3, e.dropFirst(2).allSatisfy(\.isNumber) { return true }
            if e.hasPrefix("m"), e.count >= 3, e.dropFirst(1).allSatisfy(\.isNumber) { return true }
            return false
        }.filter { fm.fileExists(atPath: $0.path) }

        return matching.sorted { a, b in
            let ea = a.pathExtension.lowercased()
            let eb = b.pathExtension.lowercased()
            if ea == "mdf" && eb != "mdf" { return true }
            if eb == "mdf" && ea != "mdf" { return false }
            return a.lastPathComponent.localizedStandardCompare(b.lastPathComponent) == .orderedAscending
        }
    }

    private static func resolveISOVolumes(stemFrom primary: URL, candidates: [URL]) -> [URL] {
        let stem = primary.deletingPathExtension().lastPathComponent.lowercased()
        let fm = FileManager.default
        var pool = candidates
        let dir = primary.deletingLastPathComponent()
        if let names = try? fm.contentsOfDirectory(atPath: dir.path) {
            for n in names { pool.append(dir.appendingPathComponent(n)) }
        }
        let matching = pool.uniquedByStandardizedPath().filter { url in
            let s = url.deletingPathExtension().lastPathComponent.lowercased()
            let e = url.pathExtension.lowercased()
            guard s == stem else { return false }
            return e == "iso" || (e.hasPrefix("i") && e.count >= 3 && e.dropFirst(1).allSatisfy(\.isNumber))
        }.filter { fm.fileExists(atPath: $0.path) }
        if matching.isEmpty { return [primary] }
        return matching.sorted { a, b in
            let ea = a.pathExtension.lowercased()
            let eb = b.pathExtension.lowercased()
            if ea == "iso" && eb != "iso" { return true }
            if eb == "iso" && ea != "iso" { return false }
            return a.lastPathComponent.localizedStandardCompare(b.lastPathComponent) == .orderedAscending
        }
    }

    private static func resolveCueDataFiles(cueURL: URL, candidates: [URL]) -> [URL] {
        let fm = FileManager.default
        let dir = cueURL.deletingLastPathComponent()
        var found: [URL] = []
        if let data = try? Data(contentsOf: cueURL) {
            let text = WebDAVBrowserClient.decodeTextBestEffort(data)
            for ref in WebDAVBrowserClient.parseCueReferencedFiles(text) {
                let leaf = (ref.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent.lowercased()
                if let match = candidates.first(where: { $0.lastPathComponent.lowercased() == leaf && fm.fileExists(atPath: $0.path) }) {
                    found.append(match)
                } else {
                    let sib = dir.appendingPathComponent((ref.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent)
                    if fm.fileExists(atPath: sib.path) { found.append(sib) }
                }
            }
        }
        if !found.isEmpty { return found.uniquedByStandardizedPath() }
        let stem = cueURL.deletingPathExtension().lastPathComponent.lowercased()
        return candidates.filter {
            $0.pathExtension.lowercased() == "bin" &&
            $0.deletingPathExtension().lastPathComponent.lowercased() == stem &&
            fm.fileExists(atPath: $0.path)
        }.uniquedByStandardizedPath()
    }

    private static func siblingWithExtension(_ ext: String, for url: URL) -> URL? {
        let dir = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent.lowercased()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return nil }
        guard let hit = names.first(where: {
            ($0 as NSString).deletingPathExtension.lowercased() == stem &&
            ($0 as NSString).pathExtension.lowercased() == ext
        }) else { return nil }
        return dir.appendingPathComponent(hit)
    }

    fileprivate struct TrackLayout: Equatable {
        let baseOffset: UInt64
        let sectorStride: UInt64
        let dataOffset: UInt64
    }

    private static func collectTrackHints(mdsURL: URL?, cueURL: URL?, totalSize: UInt64) -> [TrackLayout] {
        var hints: [TrackLayout] = []
        if let mdsURL, let mdsHints = parseMDSHints(url: mdsURL, totalSize: totalSize) {
            hints.append(contentsOf: mdsHints)
        }
        if let cueURL, let data = try? Data(contentsOf: cueURL) {
            let text = WebDAVBrowserClient.decodeTextBestEffort(data).uppercased()
            if text.contains("MODE2/2352") { hints.append(.init(baseOffset: 0, sectorStride: 2352, dataOffset: 24)) }
            if text.contains("MODE1/2352") { hints.append(.init(baseOffset: 0, sectorStride: 2352, dataOffset: 16)) }
            if text.contains("MODE1/2048") { hints.append(.init(baseOffset: 0, sectorStride: 2048, dataOffset: 0)) }
            if text.contains("MODE2/2336") { hints.append(.init(baseOffset: 0, sectorStride: 2336, dataOffset: 8)) }
        }
        return hints
    }

    private static func parseMDSHints(url: URL, totalSize: UInt64) -> [TrackLayout]? {
        guard let data = try? Data(contentsOf: url), data.count >= 88 else { return nil }
        let magic = String(decoding: data.sliceSafe(0, 16) ?? Data(), as: UTF8.self)
        guard magic == "MEDIA DESCRIPTOR" else { return nil }
        guard let versionMajor = data.u8Safe(16), versionMajor == 1 else { return nil }
        guard let mediumType = data.u16LE(18),
              let numSessions = data.u16LE(20),
              let sessionsOffset = data.u32LE(80) else { return nil }

        var layouts: [TrackLayout] = []
        let isDVD = mediumType >= 0x10

        for sIdx in 0 ..< Int(numSessions) {
            let sOff = Int(sessionsOffset) + sIdx * 24
            guard let numAllBlocks = data.u8Safe(sOff + 10),
                  let tracksOffset = data.u32LE(sOff + 20) else { continue }
            for tIdx in 0 ..< Int(numAllBlocks) {
                let tOff = Int(tracksOffset) + tIdx * 80
                guard let modeRaw = data.u8Safe(tOff),
                      let point = data.u8Safe(tOff + 4),
                      let sectorSize = data.u16LE(tOff + 16),
                      let startOffset = data.u64LE(tOff + 40) else { continue }
                guard point >= 1 && point <= 99 else { continue }
                let lowMode = modeRaw & 0x0F
                if !isDVD && (lowMode == 0x01 || lowMode == 0x09) { continue }
                guard startOffset < totalSize else { continue }
                let stride = UInt64(sectorSize == 0 ? 2048 : sectorSize)
                if stride == 2048 {
                    layouts.append(.init(baseOffset: startOffset, sectorStride: 2048, dataOffset: 0))
                } else if stride == 2336 {
                    layouts.append(.init(baseOffset: startOffset, sectorStride: 2336, dataOffset: 8))
                } else {
                    let isMode2 = (lowMode == 0x03 || lowMode == 0x04 || lowMode == 0x05 || lowMode == 0x07 || lowMode == 0x08 || lowMode == 0x0B || lowMode == 0x0C || lowMode == 0x0D || lowMode == 0x0F)
                    layouts.append(.init(baseOffset: startOffset, sectorStride: stride, dataOffset: isMode2 ? 24 : 16))
                    layouts.append(.init(baseOffset: startOffset, sectorStride: stride, dataOffset: isMode2 ? 16 : 24))
                }
            }
        }
        return layouts.reversed()
    }

    fileprivate static func safeTargetURL(_ relativeComponents: [String], under root: URL) throws -> URL {
        var target = root
        for raw in relativeComponents {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.isEmpty || clean == "." { continue }
            if clean == ".." || clean.contains("/") || clean.contains("\\") {
                throw Failure.unsafePath(relativeComponents.joined(separator: "/"))
            }
            target.appendPathComponent(clean)
        }
        return target
    }

    fileprivate static func openOutput(_ url: URL, relPath: String) throws -> Int32 {
        let fd = url.withUnsafeFileSystemRepresentation { p -> Int32 in
            guard let p else { return -1 }
            return Darwin.open(p, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        }
        guard fd >= 0 else {
            throw Failure.unreadableImage("Cannot create \(relPath): \(String(cString: strerror(errno)))")
        }
        return fd
    }

    fileprivate static func writeExact(fd: Int32, src: UnsafePointer<UInt8>, count: Int) throws {
        var sent = 0
        while sent < count {
            let n = Darwin.write(fd, src.advanced(by: sent), count - sent)
            if n > 0 {
                sent += n
            } else if n < 0 && errno != EINTR {
                if errno == ENOSPC {
                    throw Failure.unreadableImage("Not enough storage space on device to finish unpacking.")
                }
                throw Failure.unreadableImage("Write error: \(String(cString: strerror(errno)))")
            }
        }
    }
}

private final class MultiFileReader {
    struct Segment {
        let fd: Int32
        let start: UInt64
        let length: UInt64
    }

    private let segments: [Segment]
    let totalSize: UInt64

    init(urls: [URL]) throws {
        var built: [Segment] = []
        var offset: UInt64 = 0
        for url in urls {
            let fd = url.withUnsafeFileSystemRepresentation { p -> Int32 in
                guard let p else { return -1 }
                return Darwin.open(p, O_RDONLY)
            }
            guard fd >= 0 else {
                for s in built { Darwin.close(s.fd) }
                throw DiscImageExtractor.Failure.unreadableImage("Cannot open \(url.lastPathComponent): \(String(cString: strerror(errno)))")
            }
            var st = stat()
            guard fstat(fd, &st) == 0, st.st_size >= 0 else {
                Darwin.close(fd)
                for s in built { Darwin.close(s.fd) }
                throw DiscImageExtractor.Failure.unreadableImage("Cannot stat \(url.lastPathComponent)")
            }
            let len = UInt64(st.st_size)
            built.append(Segment(fd: fd, start: offset, length: len))
            offset += len
        }
        segments = built
        totalSize = offset
    }

    func close() {
        for seg in segments { Darwin.close(seg.fd) }
    }

    /// Reads directly into caller-owned buffer with zero Objective-C autorelease churn.
    func readInto(offset: UInt64, dst: UnsafeMutablePointer<UInt8>, count: Int) throws -> Int {
        guard count > 0, offset < totalSize else { return 0 }
        let clamped = Int(min(UInt64(count), totalSize - offset))
        var totalGot = 0
        var cursor = offset

        while totalGot < clamped {
            guard let seg = segments.first(where: { cursor >= $0.start && cursor < $0.start + $0.length }) else {
                break
            }
            let localOffset = cursor - seg.start
            let want = Int(min(UInt64(clamped - totalGot), seg.length - localOffset))
            var segGot = 0
            while segGot < want {
                let n = pread(seg.fd, dst.advanced(by: totalGot + segGot), want - segGot, off_t(localOffset + UInt64(segGot)))
                if n > 0 {
                    segGot += n
                } else if n == 0 {
                    return totalGot + segGot
                } else if errno != EINTR {
                    throw DiscImageExtractor.Failure.unreadableImage("Read error: \(String(cString: strerror(errno)))")
                }
            }
            totalGot += segGot
            cursor += UInt64(segGot)
        }
        return totalGot
    }

    func read(at offset: UInt64, count: Int) throws -> Data {
        guard count > 0, offset < totalSize else { return Data() }
        let clamped = Int(min(UInt64(count), totalSize - offset))
        var data = Data(count: clamped)
        let got = try data.withUnsafeMutableBytes { raw in
            try readInto(offset: offset, dst: raw.baseAddress!.assumingMemoryBound(to: UInt8.self), count: clamped)
        }
        if got < clamped { data.count = got }
        return data
    }
}

private final class DiscSectorReader {
    private static let cdSync: [UInt8] = [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]

    private let reader: MultiFileReader
    let layout: DiscImageExtractor.TrackLayout
    let sectorCount: UInt64

    init(reader: MultiFileReader, layout: DiscImageExtractor.TrackLayout) {
        self.reader = reader
        self.layout = layout
        if reader.totalSize > layout.baseOffset && layout.sectorStride > 0 {
            self.sectorCount = (reader.totalSize - layout.baseOffset) / layout.sectorStride
        } else {
            self.sectorCount = 0
        }
    }

    static func detectLayout(reader: MultiFileReader, hints: [DiscImageExtractor.TrackLayout]) -> DiscImageExtractor.TrackLayout? {
        var candidates = hints
        let defaults: [DiscImageExtractor.TrackLayout] = [
            .init(baseOffset: 0, sectorStride: 2048, dataOffset: 0),
            .init(baseOffset: 0, sectorStride: 2352, dataOffset: 16),
            .init(baseOffset: 0, sectorStride: 2352, dataOffset: 24),
            .init(baseOffset: 0, sectorStride: 2448, dataOffset: 16),
            .init(baseOffset: 0, sectorStride: 2448, dataOffset: 24),
            .init(baseOffset: 0, sectorStride: 2368, dataOffset: 16),
            .init(baseOffset: 0, sectorStride: 2368, dataOffset: 24),
            .init(baseOffset: 0, sectorStride: 2336, dataOffset: 8)
        ]
        for d in defaults where !candidates.contains(d) {
            candidates.append(d)
        }
        return candidates.first { matchesSignature(reader: reader, layout: $0) }
    }

    private static func matchesSignature(reader: MultiFileReader, layout: DiscImageExtractor.TrackLayout) -> Bool {
        let signatures = ["CD001", "BEA01", "NSR02", "NSR03", "CDW02"]
        for sector in 16 ... 20 {
            let off = layout.baseOffset + UInt64(sector) * layout.sectorStride + layout.dataOffset
            guard let head = try? reader.read(at: off, count: 8), head.count >= 6 else { continue }
            let id = String(decoding: head[head.startIndex + 1 ..< head.startIndex + 6], as: UTF8.self)
            if signatures.contains(id) { return true }
        }
        return false
    }

    func readSector(_ lba: UInt64) throws -> Data {
        try readSectors(start: lba, count: 1)
    }

    /// Reads cooked 2048-byte user sectors directly into reused caller buffers.
    func readSectorsInto(
        start lba: UInt64,
        count: Int,
        rawBuf: UnsafeMutablePointer<UInt8>,
        outBuf: UnsafeMutablePointer<UInt8>
    ) throws -> Int {
        guard count > 0 else { return 0 }
        if layout.sectorStride == 2048 && layout.dataOffset == 0 {
            return try reader.readInto(offset: layout.baseOffset + lba * 2048, dst: outBuf, count: count * 2048)
        }
        let stride = Int(layout.sectorStride)
        let dataOff = Int(layout.dataOffset)
        let rawGot = try reader.readInto(offset: layout.baseOffset + lba * layout.sectorStride, dst: rawBuf, count: count * stride)
        let available = rawGot / stride
        var outBytes = 0
        for i in 0 ..< available {
            let sBase = i * stride
            var actualOff = dataOff
            if stride >= 2352 && sBase + 24 <= rawGot {
                var isSync = true
                for b in 0 ..< 12 {
                    if rawBuf[sBase + b] != Self.cdSync[b] { isSync = false; break }
                }
                if isSync {
                    let mode = rawBuf[sBase + 15]
                    if mode == 1 { actualOff = 16 }
                    else if mode == 2 { actualOff = 24 }
                }
            }
            guard sBase + actualOff + 2048 <= rawGot else { break }
            memcpy(outBuf.advanced(by: outBytes), rawBuf.advanced(by: sBase + actualOff), 2048)
            outBytes += 2048
        }
        return outBytes
    }

    func readSectors(start lba: UInt64, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        if layout.sectorStride == 2048 && layout.dataOffset == 0 {
            return try reader.read(at: layout.baseOffset + lba * 2048, count: count * 2048)
        }
        let stride = Int(layout.sectorStride)
        let rawBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: count * stride)
        let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: count * 2048)
        defer {
            rawBuf.deallocate()
            outBuf.deallocate()
        }
        let got = try readSectorsInto(start: lba, count: count, rawBuf: rawBuf, outBuf: outBuf)
        return Data(bytes: outBuf, count: got)
    }
}

private enum ISO9660Reader {
    private struct FileExtent { let lba: UInt32; let length: UInt64 }
    private struct FileEntry {
        let components: [String]
        let extents: [FileExtent]
        var totalSize: UInt64 { extents.reduce(0) { $0 + $1.length } }
    }

    static func extract(
        from reader: DiscSectorReader,
        to destination: URL,
        progress: DiscImageExtractor.Progress?
    ) throws -> DiscImageExtractor.ExtractionSummary {
        var pvdRoot: (lba: UInt32, size: UInt32)?
        var jolietRoot: (lba: UInt32, size: UInt32)?

        for sector in 16 ..< 64 {
            let vd = try reader.readSector(UInt64(sector))
            guard vd.count >= 2048,
                  let type = vd.u8Safe(0),
                  let id = vd.sliceSafe(1, 5),
                  String(decoding: id, as: UTF8.self) == "CD001" else { break }
            if type == 255 { break }
            guard let rootLBA = vd.u32LE(156 + 2), let rootSize = vd.u32LE(156 + 10) else { continue }
            if type == 1 {
                pvdRoot = (rootLBA, rootSize)
            } else if type == 2, let esc = vd.sliceSafe(88, 32) {
                let bytes = [UInt8](esc)
                if containsEscape(bytes, [0x25, 0x2F, 0x40]) ||
                   containsEscape(bytes, [0x25, 0x2F, 0x43]) ||
                   containsEscape(bytes, [0x25, 0x2F, 0x45]) {
                    jolietRoot = (rootLBA, rootSize)
                }
            }
        }

        let isJoliet = jolietRoot != nil
        guard let root = jolietRoot ?? pvdRoot else {
            throw DiscImageExtractor.Failure.unsupportedFilesystem("Missing ISO 9660 volume descriptor.")
        }

        var files: [FileEntry] = []
        var dirs: [[String]] = []
        var visited: Set<UInt32> = []
        try walkDirectory(
            lba: root.lba, size: root.size, path: [], isJoliet: isJoliet,
            reader: reader, visited: &visited, dirs: &dirs, files: &files
        )

        let fm = FileManager.default
        for d in dirs {
            try fm.createDirectory(at: DiscImageExtractor.safeTargetURL(d, under: destination), withIntermediateDirectories: true)
        }

        let totalBytes = files.reduce(UInt64(0)) { $0 + $1.totalSize }
        var written: UInt64 = 0
        let batchSectors = 512 // 1 MiB
        let rawCap = batchSectors * max(2048, Int(reader.layout.sectorStride))
        let rawBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: rawCap)
        let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: batchSectors * 2048)
        defer {
            rawBuf.deallocate()
            outBuf.deallocate()
        }
        var lastReport: CFAbsoluteTime = 0

        for file in files {
            let targetURL = try DiscImageExtractor.safeTargetURL(file.components, under: destination)
            let relPath = file.components.joined(separator: "/")
            try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let outFD = try DiscImageExtractor.openOutput(targetURL, relPath: relPath)
            defer { Darwin.close(outFD) }

            for ext in file.extents {
                var remaining = ext.length
                var curLBA = UInt64(ext.lba)
                while remaining > 0 {
                    let wantSectors = min(batchSectors, Int((remaining + 2047) / 2048))
                    let got = try reader.readSectorsInto(start: curLBA, count: wantSectors, rawBuf: rawBuf, outBuf: outBuf)
                    if got == 0 { break }
                    let writeLen = min(Int(remaining), got)
                    try DiscImageExtractor.writeExact(fd: outFD, src: outBuf, count: writeLen)
                    written += UInt64(writeLen)
                    remaining -= UInt64(writeLen)
                    curLBA += UInt64(wantSectors)
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - lastReport >= 0.15 {
                        lastReport = now
                        progress?(written, totalBytes, relPath)
                    }
                }
            }
            progress?(written, totalBytes, relPath)
        }

        return DiscImageExtractor.ExtractionSummary(
            filesystem: isJoliet ? "ISO 9660 + Joliet" : "ISO 9660",
            fileCount: files.count,
            totalBytes: totalBytes
        )
    }

    private static func walkDirectory(
        lba: UInt32, size: UInt32, path: [String], isJoliet: Bool,
        reader: DiscSectorReader, visited: inout Set<UInt32>,
        dirs: inout [[String]], files: inout [FileEntry]
    ) throws {
        guard visited.insert(lba).inserted else { return }
        let data = try reader.readSectors(start: UInt64(lba), count: Int((UInt64(size) + 2047) / 2048))
        let limit = min(Int(size), data.count)

        var offset = 0
        var pendingMulti: (name: String, extents: [FileExtent])?

        while offset < limit {
            guard let lenDR = data.u8Safe(offset) else { break }
            if lenDR == 0 {
                let nextSector = ((offset / 2048) + 1) * 2048
                if nextSector <= offset { break }
                offset = nextSector
                continue
            }
            guard offset + Int(lenDR) <= limit else { break }
            guard let extentLBA = data.u32LE(offset + 2),
                  let dataLen = data.u32LE(offset + 10),
                  let flags = data.u8Safe(offset + 25),
                  let lenFI = data.u8Safe(offset + 32),
                  let rawName = data.sliceSafe(offset + 33, Int(lenFI)) else {
                offset += Int(lenDR)
                continue
            }
            offset += Int(lenDR)

            if lenFI == 1, let first = rawName.first, first == 0x00 || first == 0x01 { continue }
            let name = decodeName(rawName, isJoliet: isJoliet)
            guard !name.isEmpty else { continue }

            let isDir = (flags & 0x02) != 0
            let isMultiNonFinal = (flags & 0x80) != 0

            if isDir {
                let childPath = path + [name]
                dirs.append(childPath)
                try walkDirectory(
                    lba: extentLBA, size: dataLen, path: childPath, isJoliet: isJoliet,
                    reader: reader, visited: &visited, dirs: &dirs, files: &files
                )
            } else {
                let ext = FileExtent(lba: extentLBA, length: UInt64(dataLen))
                if let p = pendingMulti, p.name == name {
                    let combined = p.extents + [ext]
                    if isMultiNonFinal {
                        pendingMulti = (name, combined)
                    } else {
                        files.append(FileEntry(components: path + [name], extents: combined))
                        pendingMulti = nil
                    }
                } else if isMultiNonFinal {
                    pendingMulti = (name, [ext])
                } else {
                    files.append(FileEntry(components: path + [name], extents: [ext]))
                }
            }
        }
    }

    private static func decodeName(_ data: Data, isJoliet: Bool) -> String {
        var s: String
        if isJoliet {
            s = String(data: data, encoding: .utf16BigEndian) ?? String(decoding: data, as: UTF8.self)
        } else {
            s = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .shiftJIS)
                ?? String(data: data, encoding: .isoLatin1)
                ?? String(decoding: data, as: UTF8.self)
        }
        if let semi = s.lastIndex(of: ";"), s[s.index(after: semi)...].allSatisfy(\.isNumber) {
            s = String(s[..<semi])
        }
        if !isJoliet && s.hasSuffix(".") { s.removeLast() }
        return s.trimmingCharacters(in: .whitespaces)
    }

    private static func containsEscape(_ hay: [UInt8], _ needle: [UInt8]) -> Bool {
        guard hay.count >= needle.count else { return false }
        for i in 0 ... (hay.count - needle.count) {
            if hay[i] == needle[0] && hay[i + 1] == needle[1] && hay[i + 2] == needle[2] { return true }
        }
        return false
    }
}

private enum UDFReader {
    private struct Extent { let isSparse: Bool; let physicalLBA: UInt64; let length: UInt64 }
    private struct Partition { let isMetadata: Bool; let physicalStart: UInt32; var metadataExtents: [Extent] = [] }
    private struct LongAD { let length: UInt32; let type: UInt8; let lbNum: UInt32; let partRef: UInt16 }
    private struct FileRecord { let components: [String]; let length: UInt64; let inlineData: Data?; let extents: [Extent] }
    private struct ParsedFE { let fileType: UInt8; let infoLength: UInt64; let inlineData: Data?; let extents: [Extent] }

    static func extract(
        from reader: DiscSectorReader,
        to destination: URL,
        progress: DiscImageExtractor.Progress?
    ) throws -> DiscImageExtractor.ExtractionSummary {
        var hasUDF = false
        for sector in 16 ..< 64 {
            let s = try reader.readSector(UInt64(sector))
            guard s.count >= 6, let id = s.sliceSafe(1, 5) else { break }
            let tag = String(decoding: id, as: UTF8.self)
            if tag == "NSR02" || tag == "NSR03" { hasUDF = true; break }
            if tag == "TEA01" { break }
        }
        guard hasUDF else { throw DiscImageExtractor.Failure.unsupportedFilesystem("No UDF VRS.") }

        var avdpCandidates: [UInt64] = [256]
        if reader.sectorCount > 1 { avdpCandidates.append(reader.sectorCount - 1) }
        if reader.sectorCount > 256 { avdpCandidates.append(reader.sectorCount - 256) }

        var vdsLoc: (loc: UInt32, len: UInt32)?
        for cand in avdpCandidates {
            guard let sec = try? reader.readSector(cand),
                  sec.u16LE(0) == 2,
                  let mainLen = sec.u32LE(16),
                  let mainLoc = sec.u32LE(20),
                  mainLen >= 2048 else { continue }
            vdsLoc = (mainLoc, mainLen)
            break
        }
        guard let vds = vdsLoc else { throw DiscImageExtractor.Failure.unsupportedFilesystem("Missing UDF AVDP.") }

        var physicalStarts: [UInt16: UInt32] = [:]
        var fsdAD: LongAD?
        var blockSize: UInt32 = 2048
        var mapTableBytes = Data()
        var mapCount: UInt32 = 0

        let vdsSectors = min(128, Int((UInt64(vds.len) + 2047) / 2048))
        for i in 0 ..< vdsSectors {
            let sec = try reader.readSector(UInt64(vds.loc) + UInt64(i))
            guard let tagID = sec.u16LE(0) else { break }
            if tagID == 8 { break }
            if tagID == 5 {
                if let pNum = sec.u16LE(22), let pStart = sec.u32LE(188) { physicalStarts[pNum] = pStart }
            } else if tagID == 6 {
                if let lbs = sec.u32LE(212), lbs >= 2048 { blockSize = lbs }
                fsdAD = parseLongAD(sec, at: 248)
                let tableLen = Int(sec.u32LE(264) ?? 0)
                mapCount = sec.u32LE(268) ?? 0
                if tableLen > 0, let slice = sec.sliceSafe(440, tableLen) { mapTableBytes = slice }
            }
        }

        let blocksPerSector = UInt64(max(1, blockSize / 2048))
        var partitions: [Partition] = []
        if mapCount > 0 && !mapTableBytes.isEmpty {
            var pos = 0
            for _ in 0 ..< mapCount {
                guard let mType = mapTableBytes.u8Safe(pos),
                      let mLen = mapTableBytes.u8Safe(pos + 1),
                      mLen >= 6, pos + Int(mLen) <= mapTableBytes.count else { break }
                if mType == 1 {
                    let pNum = mapTableBytes.u16LE(pos + 4) ?? 0
                    partitions.append(Partition(isMetadata: false, physicalStart: physicalStarts[pNum] ?? 0))
                } else if mType == 2 && mLen >= 64 {
                    let typeID = String(decoding: mapTableBytes.sliceSafe(pos + 5, 23) ?? Data(), as: UTF8.self)
                    let pNum = mapTableBytes.u16LE(pos + 38) ?? 0
                    let pStart = physicalStarts[pNum] ?? 0
                    if typeID.contains("Metadata") {
                        let metaFileLoc = mapTableBytes.u32LE(pos + 40) ?? 0
                        var p = Partition(isMetadata: true, physicalStart: pStart)
                        let feData = try readLogicalBlock(sector: UInt64(pStart) + UInt64(metaFileLoc) * blocksPerSector, blockSize: blockSize, reader: reader)
                        if let parsed = try? parseFileEntry(feData, partRef: 0, partitions: [Partition(isMetadata: false, physicalStart: pStart)], blocksPerSector: blocksPerSector, blockSize: blockSize, reader: reader) {
                            p.metadataExtents = parsed.extents
                        }
                        partitions.append(p)
                    } else {
                        partitions.append(Partition(isMetadata: false, physicalStart: pStart))
                    }
                }
                pos += Int(mLen)
            }
        }
        if partitions.isEmpty, let first = physicalStarts.values.first {
            partitions.append(Partition(isMetadata: false, physicalStart: first))
        }
        guard let fsdLoc = fsdAD else { throw DiscImageExtractor.Failure.unsupportedFilesystem("Missing UDF FSD.") }

        let fsdData = try readPartitionBlock(partRef: fsdLoc.partRef, lbNum: fsdLoc.lbNum, partitions: partitions, blocksPerSector: blocksPerSector, blockSize: blockSize, reader: reader)
        guard fsdData.u16LE(0) == 256, let rootICB = parseLongAD(fsdData, at: 400) else {
            throw DiscImageExtractor.Failure.unsupportedFilesystem("Invalid UDF FSD.")
        }

        var files: [FileRecord] = []
        var dirs: [[String]] = []
        var visited: Set<String> = []
        try walkDir(icb: rootICB, path: [], partitions: partitions, blocksPerSector: blocksPerSector, blockSize: blockSize, reader: reader, visited: &visited, dirs: &dirs, files: &files)

        let fm = FileManager.default
        for d in dirs {
            try fm.createDirectory(at: DiscImageExtractor.safeTargetURL(d, under: destination), withIntermediateDirectories: true)
        }

        let totalBytes = files.reduce(UInt64(0)) { $0 + $1.length }
        var written: UInt64 = 0
        let batchSectors = 512 // 1 MiB
        let rawCap = batchSectors * max(2048, Int(reader.layout.sectorStride))
        let rawBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: rawCap)
        let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: batchSectors * 2048)
        let zeroBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64 * 1024)
        zeroBuf.initialize(repeating: 0, count: 64 * 1024)
        defer {
            rawBuf.deallocate()
            outBuf.deallocate()
            zeroBuf.deallocate()
        }
        var lastReport: CFAbsoluteTime = 0

        for file in files {
            let target = try DiscImageExtractor.safeTargetURL(file.components, under: destination)
            let relPath = file.components.joined(separator: "/")
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let outFD = try DiscImageExtractor.openOutput(target, relPath: relPath)
            defer { Darwin.close(outFD) }

            if let inline = file.inlineData {
                let take = Int(min(file.length, UInt64(inline.count)))
                if take > 0 {
                    try inline.withUnsafeBytes { raw in
                        try DiscImageExtractor.writeExact(fd: outFD, src: raw.baseAddress!.assumingMemoryBound(to: UInt8.self), count: take)
                    }
                    written += UInt64(take)
                }
                progress?(written, totalBytes, relPath)
                continue
            }

            var remainingFile = file.length
            for ext in file.extents where remainingFile > 0 {
                var remaining = min(remainingFile, ext.length)
                if ext.isSparse {
                    while remaining > 0 {
                        let n = Int(min(UInt64(64 * 1024), remaining))
                        try DiscImageExtractor.writeExact(fd: outFD, src: zeroBuf, count: n)
                        written += UInt64(n)
                        remaining -= UInt64(n)
                        remainingFile -= UInt64(n)
                    }
                    continue
                }
                var curLBA = ext.physicalLBA
                while remaining > 0 {
                    let wantSectors = min(batchSectors, Int((remaining + 2047) / 2048))
                    let got = try reader.readSectorsInto(start: curLBA, count: wantSectors, rawBuf: rawBuf, outBuf: outBuf)
                    if got == 0 { break }
                    let writeLen = min(Int(remaining), got)
                    try DiscImageExtractor.writeExact(fd: outFD, src: outBuf, count: writeLen)
                    written += UInt64(writeLen)
                    remaining -= UInt64(writeLen)
                    remainingFile -= UInt64(writeLen)
                    curLBA += UInt64(wantSectors)
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - lastReport >= 0.15 {
                        lastReport = now
                        progress?(written, totalBytes, relPath)
                    }
                }
            }
            progress?(written, totalBytes, relPath)
        }

        return DiscImageExtractor.ExtractionSummary(filesystem: "UDF", fileCount: files.count, totalBytes: totalBytes)
    }

    private static func walkDir(
        icb: LongAD, path: [String], partitions: [Partition],
        blocksPerSector: UInt64, blockSize: UInt32, reader: DiscSectorReader,
        visited: inout Set<String>, dirs: inout [[String]], files: inout [FileRecord]
    ) throws {
        guard visited.insert("\(icb.partRef):\(icb.lbNum)").inserted else { return }
        let feData = try readPartitionBlock(partRef: icb.partRef, lbNum: icb.lbNum, partitions: partitions, blocksPerSector: blocksPerSector, blockSize: blockSize, reader: reader)
        let fe = try parseFileEntry(feData, partRef: icb.partRef, partitions: partitions, blocksPerSector: blocksPerSector, blockSize: blockSize, reader: reader)
        guard fe.fileType == 4 else { return }

        let dirStream: Data
        if let inline = fe.inlineData {
            dirStream = inline
        } else {
            var buf = Data()
            var rem = fe.infoLength
            for ext in fe.extents where rem > 0 {
                let take = min(rem, ext.length)
                if ext.isSparse {
                    buf.append(Data(count: Int(take)))
                } else {
                    buf.append(try reader.readSectors(start: ext.physicalLBA, count: Int((take + 2047) / 2048)).prefix(Int(take)))
                }
                rem -= take
            }
            dirStream = buf
        }

        var offset = 0
        while offset + 38 <= dirStream.count {
            guard dirStream.u16LE(offset) == 257 else { break }
            let chars = dirStream.u8Safe(offset + 18) ?? 0
            let lenFI = Int(dirStream.u8Safe(offset + 19) ?? 0)
            let childICB = parseLongAD(dirStream, at: offset + 20)
            let lenImpl = Int(dirStream.u16LE(offset + 36) ?? 0)
            let nameStart = offset + 38 + lenImpl
            let recLen = (38 + lenImpl + lenFI + 3) & ~3
            guard recLen > 0, offset + recLen <= dirStream.count else { break }
            offset += recLen

            if (chars & 0x04) != 0 || (chars & 0x08) != 0 || lenFI == 0 { continue }
            guard let childICB, let nameBytes = dirStream.sliceSafe(nameStart, lenFI) else { continue }
            let name = decodeCS0(nameBytes)
            guard !name.isEmpty else { continue }

            let childPath = path + [name]
            if (chars & 0x02) != 0 {
                dirs.append(childPath)
                try walkDir(icb: childICB, path: childPath, partitions: partitions, blocksPerSector: blocksPerSector, blockSize: blockSize, reader: reader, visited: &visited, dirs: &dirs, files: &files)
            } else {
                let childFEData = try readPartitionBlock(partRef: childICB.partRef, lbNum: childICB.lbNum, partitions: partitions, blocksPerSector: blocksPerSector, blockSize: blockSize, reader: reader)
                let childFE = try parseFileEntry(childFEData, partRef: childICB.partRef, partitions: partitions, blocksPerSector: blocksPerSector, blockSize: blockSize, reader: reader)
                if childFE.fileType == 5 {
                    files.append(FileRecord(components: childPath, length: childFE.infoLength, inlineData: childFE.inlineData, extents: childFE.extents))
                }
            }
        }
    }

    private static func parseFileEntry(
        _ data: Data, partRef: UInt16, partitions: [Partition],
        blocksPerSector: UInt64, blockSize: UInt32, reader: DiscSectorReader
    ) throws -> ParsedFE {
        guard let tagID = data.u16LE(0), tagID == 261 || tagID == 266 else {
            throw DiscImageExtractor.Failure.unsupportedFilesystem("Invalid UDF File Entry.")
        }
        let isExt = (tagID == 266)
        let fileType = data.u8Safe(27) ?? 0
        let adType = (data.u16LE(34) ?? 0) & 0x07
        let infoLength = data.u64LE(56) ?? 0
        let extAttrLen = Int(data.u32LE(isExt ? 208 : 168) ?? 0)
        let allocDescLen = Int(data.u32LE(isExt ? 212 : 172) ?? 0)
        let adStart = (isExt ? 216 : 176) + extAttrLen

        guard let adSlice = data.sliceSafe(adStart, allocDescLen) else {
            return ParsedFE(fileType: fileType, infoLength: infoLength, inlineData: Data(), extents: [])
        }
        if adType == 3 {
            return ParsedFE(fileType: fileType, infoLength: infoLength, inlineData: adSlice, extents: [])
        }

        var extents: [Extent] = []
        var curSlice = adSlice
        var curPartRef = partRef
        var hops = 0
        while hops < 4096 {
            hops += 1
            var nextExtent: (lbNum: UInt32, partRef: UInt16)?
            if adType == 0 {
                var pos = 0
                while pos + 8 <= curSlice.count {
                    let rawLen = curSlice.u32LE(pos) ?? 0
                    let eType = UInt8(rawLen >> 30)
                    let eLen = UInt64(rawLen & 0x3FFF_FFFF)
                    let lb = curSlice.u32LE(pos + 4) ?? 0
                    pos += 8
                    if eLen == 0 { continue }
                    if eType == 3 { nextExtent = (lb, curPartRef); break }
                    extents.append(Extent(isSparse: eType != 0, physicalLBA: physicalSector(partRef: curPartRef, lbNum: lb, partitions: partitions, blocksPerSector: blocksPerSector), length: eLen))
                }
            } else if adType == 1 {
                var pos = 0
                while pos + 16 <= curSlice.count {
                    guard let lad = parseLongAD(curSlice, at: pos) else { break }
                    pos += 16
                    if lad.length == 0 { continue }
                    if lad.type == 3 { nextExtent = (lad.lbNum, lad.partRef); break }
                    extents.append(Extent(isSparse: lad.type != 0, physicalLBA: physicalSector(partRef: lad.partRef, lbNum: lad.lbNum, partitions: partitions, blocksPerSector: blocksPerSector), length: UInt64(lad.length)))
                }
            } else if adType == 2 {
                var pos = 0
                while pos + 20 <= curSlice.count {
                    let rawLen = curSlice.u32LE(pos) ?? 0
                    let eType = UInt8(rawLen >> 30)
                    let eLen = UInt64(rawLen & 0x3FFF_FFFF)
                    let lb = curSlice.u32LE(pos + 12) ?? 0
                    let pRef = curSlice.u16LE(pos + 16) ?? curPartRef
                    pos += 20
                    if eLen == 0 { continue }
                    if eType == 3 { nextExtent = (lb, pRef); break }
                    extents.append(Extent(isSparse: eType != 0, physicalLBA: physicalSector(partRef: pRef, lbNum: lb, partitions: partitions, blocksPerSector: blocksPerSector), length: eLen))
                }
            }
            guard let nxt = nextExtent else { break }
            let aed = try readPartitionBlock(partRef: nxt.partRef, lbNum: nxt.lbNum, partitions: partitions, blocksPerSector: blocksPerSector, blockSize: blockSize, reader: reader)
            guard aed.u16LE(0) == 258, let nextLen = aed.u32LE(20), let nextSlice = aed.sliceSafe(24, Int(nextLen)) else { break }
            curSlice = nextSlice
            curPartRef = nxt.partRef
        }
        return ParsedFE(fileType: fileType, infoLength: infoLength, inlineData: nil, extents: extents)
    }

    private static func physicalSector(partRef: UInt16, lbNum: UInt32, partitions: [Partition], blocksPerSector: UInt64) -> UInt64 {
        let idx = Int(partRef)
        guard idx < partitions.count else { return UInt64(lbNum) * blocksPerSector }
        let p = partitions[idx]
        if p.isMetadata {
            var remaining = UInt64(lbNum) * blocksPerSector * 2048
            for ext in p.metadataExtents {
                if remaining < ext.length { return ext.physicalLBA + (remaining / 2048) }
                remaining -= ext.length
            }
        }
        return UInt64(p.physicalStart) + UInt64(lbNum) * blocksPerSector
    }

    private static func readPartitionBlock(partRef: UInt16, lbNum: UInt32, partitions: [Partition], blocksPerSector: UInt64, blockSize: UInt32, reader: DiscSectorReader) throws -> Data {
        try readLogicalBlock(sector: physicalSector(partRef: partRef, lbNum: lbNum, partitions: partitions, blocksPerSector: blocksPerSector), blockSize: blockSize, reader: reader)
    }

    private static func readLogicalBlock(sector: UInt64, blockSize: UInt32, reader: DiscSectorReader) throws -> Data {
        try reader.readSectors(start: sector, count: Int(max(1, blockSize / 2048)))
    }

    private static func parseLongAD(_ data: Data, at offset: Int) -> LongAD? {
        guard let rawLen = data.u32LE(offset), let lb = data.u32LE(offset + 4), let pRef = data.u16LE(offset + 8) else { return nil }
        return LongAD(length: rawLen & 0x3FFF_FFFF, type: UInt8(rawLen >> 30), lbNum: lb, partRef: pRef)
    }

    private static func decodeCS0(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }
        let compID = data[data.startIndex]
        let payload = data[data.startIndex + 1 ..< data.endIndex]
        if compID == 8 { return String(decoding: payload, as: UTF8.self) }
        if compID == 16 { return String(data: Data(payload), encoding: .utf16BigEndian) ?? "" }
        return String(decoding: data, as: UTF8.self)
    }
}

private extension Data {
    func sliceSafe(_ offset: Int, _ count: Int) -> Data? {
        guard offset >= 0, count >= 0, offset <= self.count, count <= self.count - offset else { return nil }
        return Data(self[self.startIndex + offset ..< self.startIndex + offset + count])
    }
    func u8Safe(_ offset: Int) -> UInt8? {
        guard offset >= 0, offset < self.count else { return nil }
        return self[self.startIndex + offset]
    }
    func u16LE(_ offset: Int) -> UInt16? {
        guard let b0 = u8Safe(offset), let b1 = u8Safe(offset + 1) else { return nil }
        return UInt16(b0) | (UInt16(b1) << 8)
    }
    func u32LE(_ offset: Int) -> UInt32? {
        guard let lo = u16LE(offset), let hi = u16LE(offset + 2) else { return nil }
        return UInt32(lo) | (UInt32(hi) << 16)
    }
    func u64LE(_ offset: Int) -> UInt64? {
        guard let lo = u32LE(offset), let hi = u32LE(offset + 4) else { return nil }
        return UInt64(lo) | (UInt64(hi) << 32)
    }
}

private extension Array where Element == URL {
    func uniquedByStandardizedPath() -> [URL] {
        var seen: Set<String> = []
        var out: [URL] = []
        for url in self {
            let key = url.standardizedFileURL.path.lowercased()
            if seen.insert(key).inserted { out.append(url) }
        }
        return out
    }
}