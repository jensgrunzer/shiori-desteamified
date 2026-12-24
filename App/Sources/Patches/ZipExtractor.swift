// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/

import Compression
import CoreFoundation
import Darwin
import Foundation

/// Unpacks a .zip into a folder using pure POSIX pread/write streaming (~2 MiB RAM
/// regardless of archive size; no full-file mmap). Handles Stored/Deflate, ZIP64,
/// and Shift-JIS names when UTF-8 flag bit 11 is unset.
enum ZipExtractor {
    enum Error: Swift.Error, LocalizedError {
        case notZip
        case corrupt
        case encrypted
        case unsupportedMethod(UInt16)
        case unsafePath(String)
        case ioError(String)

        var errorDescription: String? {
            switch self {
            case .notZip: "That file isn't a zip archive."
            case .corrupt: "The zip archive is damaged."
            case .encrypted: "Password-protected zip archives aren't supported."
            case let .unsupportedMethod(method): "The zip uses a compression method Shiori can't read (\(method))."
            case let .unsafePath(path): "The zip contains an invalid path: \(path)."
            case let .ioError(msg): msg
            }
        }
    }

    struct Entry {
        var path: String
        var method: UInt16
        var flags: UInt16
        var compressedSize: UInt64
        var uncompressedSize: UInt64
        var localHeaderOffset: UInt64
        var isDirectory: Bool { path.hasSuffix("/") }
    }

    typealias Progress = (_ written: UInt64, _ total: UInt64, _ file: String) -> Void

    @discardableResult
    static func extract(_ archive: URL, to destination: URL, progress: Progress? = nil) throws -> Int {
        let fd = archive.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY)
        }
        guard fd >= 0 else {
            throw Error.ioError("Cannot open zip archive: \(String(cString: strerror(errno)))")
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size >= 0 else {
            throw Error.ioError("Cannot stat zip archive.")
        }
        let fileSize = UInt64(st.st_size)

        let entries = try centralDirectory(fd: fd, fileSize: fileSize)
        let fm = FileManager.default
        let total = try entries.reduce(UInt64(0)) {
            let (sum, overflow) = $0.addingReportingOverflow($1.uncompressedSize)
            guard !overflow else { throw Error.corrupt }
            return sum
        }

        let bufSize = 1 << 20 // 1 MiB
        let inBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: bufSize)
        let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: bufSize)
        defer {
            inBuf.deallocate()
            outBuf.deallocate()
        }

        var writtenCount = 0
        var done: UInt64 = 0
        var lastReport: CFAbsoluteTime = 0

        for entry in entries {
            let target = try safeURL(entry.path, under: destination)
            if entry.isDirectory {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }
            if entry.path.hasPrefix("__MACOSX/") || (entry.path as NSString).lastPathComponent == ".DS_Store" {
                continue
            }
            guard entry.flags & 1 == 0 else { throw Error.encrypted }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)

            let base = done
            try writeEntry(
                entry,
                fromFD: fd,
                fileSize: fileSize,
                to: target,
                inBuf: inBuf,
                outBuf: outBuf,
                bufSize: bufSize
            ) { entryDone in
                let now = CFAbsoluteTimeGetCurrent()
                if now - lastReport >= 0.15 {
                    lastReport = now
                    progress?(base + entryDone, total, entry.path)
                }
            }
            done += entry.uncompressedSize
            progress?(done, total, entry.path)
            writtenCount += 1
        }
        return writtenCount
    }

    private static func safeURL(_ path: String, under root: URL) throws -> URL {
        let parts = path.split(separator: "/").map(String.init)
        guard !path.hasPrefix("/"), !parts.contains(".."), !parts.isEmpty else {
            throw Error.unsafePath(path)
        }
        return parts.reduce(root) { $0.appendingPathComponent($1) }
    }

    private static func centralDirectory(fd: Int32, fileSize: UInt64) throws -> [Entry] {
        guard fileSize >= 22 else { throw Error.notZip }
        let tailLen = Int(min(fileSize, UInt64(0xFFFF + 22)))
        let tailOffset = fileSize - UInt64(tailLen)
        let tail = try preadData(fd: fd, offset: tailOffset, count: tailLen)

        guard let eocdLocal = findSignature(0x0605_4B50, in: tail, minimumSize: 22) else {
            throw Error.notZip
        }

        var count = UInt64(try tail.le16(eocdLocal + 10))
        var dirSize = UInt64(try tail.le32(eocdLocal + 12))
        var dirOffset = UInt64(try tail.le32(eocdLocal + 16))

        // ZIP64 check via locator immediately preceding EOCD.
        if (count == 0xFFFF || dirOffset == 0xFFFF_FFFF || dirSize == 0xFFFF_FFFF),
           eocdLocal >= 20,
           (try tail.le32(eocdLocal - 20)) == 0x0706_4B50 {
            let recordOff = try tail.le64(eocdLocal - 20 + 8)
            guard recordOff + 56 <= fileSize else { throw Error.corrupt }
            let rec = try preadData(fd: fd, offset: recordOff, count: 56)
            guard (try rec.le32(0)) == 0x0606_4B50 else { throw Error.corrupt }
            count = try rec.le64(32)
            dirSize = try rec.le64(40)
            dirOffset = try rec.le64(48)
        }

        guard dirOffset <= fileSize, dirSize <= fileSize - dirOffset, dirSize <= 128 * 1024 * 1024 else {
            throw Error.corrupt
        }
        let cd = try preadData(fd: fd, offset: dirOffset, count: Int(dirSize))

        var entries: [Entry] = []
        entries.reserveCapacity(Int(min(count, 100_000)))
        var offset = 0
        for _ in 0 ..< count {
            guard offset + 46 <= cd.count, (try cd.le32(offset)) == 0x0201_4B50 else {
                throw Error.corrupt
            }
            let flags = try cd.le16(offset + 8)
            let method = try cd.le16(offset + 10)
            var compressed = UInt64(try cd.le32(offset + 20))
            var uncompressed = UInt64(try cd.le32(offset + 24))
            let nameLength = Int(try cd.le16(offset + 28))
            let extraLength = Int(try cd.le16(offset + 30))
            let commentLength = Int(try cd.le16(offset + 32))
            var localOffset = UInt64(try cd.le32(offset + 42))
            let nameData = try cd.slice(offset + 46, nameLength)

            let name: String
            if flags & 0x0800 != 0 {
                name = String(decoding: nameData, as: UTF8.self)
            } else {
                name = String(data: nameData, encoding: .utf8)
                    ?? String(data: nameData, encoding: .shiftJIS)
                    ?? String(decoding: nameData, as: UTF8.self)
            }

            var extra = offset + 46 + nameLength
            let extraEnd = extra + extraLength
            guard extraEnd <= cd.count else { throw Error.corrupt }
            while extra + 4 <= extraEnd {
                let id = try cd.le16(extra)
                let size = Int(try cd.le16(extra + 2))
                if id == 0x0001 {
                    var field = extra + 4
                    if uncompressed == 0xFFFF_FFFF { uncompressed = try cd.le64(field); field += 8 }
                    if compressed == 0xFFFF_FFFF { compressed = try cd.le64(field); field += 8 }
                    if localOffset == 0xFFFF_FFFF { localOffset = try cd.le64(field) }
                }
                extra += 4 + size
            }

            guard compressed <= fileSize, localOffset < fileSize else { throw Error.corrupt }
            entries.append(Entry(
                path: name.replacingOccurrences(of: "\\", with: "/"),
                method: method,
                flags: flags,
                compressedSize: compressed,
                uncompressedSize: uncompressed,
                localHeaderOffset: localOffset
            ))
            offset = extraEnd + commentLength
        }
        return entries
    }

    private static func writeEntry(
        _ entry: Entry,
        fromFD srcFD: Int32,
        fileSize: UInt64,
        to url: URL,
        inBuf: UnsafeMutablePointer<UInt8>,
        outBuf: UnsafeMutablePointer<UInt8>,
        bufSize: Int,
        progress: (UInt64) -> Void
    ) throws {
        guard entry.localHeaderOffset + 30 <= fileSize else { throw Error.corrupt }
        let hdr = try preadData(fd: srcFD, offset: entry.localHeaderOffset, count: 30)
        guard (try hdr.le32(0)) == 0x0403_4B50 else { throw Error.corrupt }
        let localNameLen = UInt64(try hdr.le16(26))
        let localExtraLen = UInt64(try hdr.le16(28))
        let dataStart = entry.localHeaderOffset + 30 + localNameLen + localExtraLen
        guard dataStart <= fileSize, entry.compressedSize <= fileSize - dataStart else {
            throw Error.corrupt
        }

        let dstFD = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        }
        guard dstFD >= 0 else {
            throw Error.ioError(formatErrno("Cannot create \(url.lastPathComponent)"))
        }
        defer { Darwin.close(dstFD) }

        switch entry.method {
        case 0:
            var curOff = dataStart
            var remaining = entry.compressedSize
            var written: UInt64 = 0
            while remaining > 0 {
                let want = Int(min(UInt64(bufSize), remaining))
                try preadExact(fd: srcFD, offset: curOff, dst: inBuf, count: want)
                try writeExact(fd: dstFD, src: inBuf, count: want)
                curOff += UInt64(want)
                remaining -= UInt64(want)
                written += UInt64(want)
                progress(written)
            }

        case 8:
            try inflateStream(
                srcFD: srcFD,
                startOffset: dataStart,
                compressedSize: entry.compressedSize,
                dstFD: dstFD,
                inBuf: inBuf,
                outBuf: outBuf,
                bufSize: bufSize,
                progress: progress
            )

        default:
            throw Error.unsupportedMethod(entry.method)
        }
    }

    private static func inflateStream(
        srcFD: Int32,
        startOffset: UInt64,
        compressedSize: UInt64,
        dstFD: Int32,
        inBuf: UnsafeMutablePointer<UInt8>,
        outBuf: UnsafeMutablePointer<UInt8>,
        bufSize: Int,
        progress: (UInt64) -> Void
    ) throws {
        guard compressedSize > 0 else { return }

        let streamPtr = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPtr.deallocate() }
        guard compression_stream_init(streamPtr, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw Error.corrupt
        }
        defer { compression_stream_destroy(streamPtr) }

        streamPtr.pointee.src_ptr = UnsafePointer(inBuf)
        streamPtr.pointee.src_size = 0

        var curOff = startOffset
        var remaining = compressedSize
        var totalWritten: UInt64 = 0

        while true {
            if streamPtr.pointee.src_size == 0 && remaining > 0 {
                let want = Int(min(UInt64(bufSize), remaining))
                try preadExact(fd: srcFD, offset: curOff, dst: inBuf, count: want)
                curOff += UInt64(want)
                remaining -= UInt64(want)
                streamPtr.pointee.src_ptr = UnsafePointer(inBuf)
                streamPtr.pointee.src_size = want
            }

            streamPtr.pointee.dst_ptr = outBuf
            streamPtr.pointee.dst_size = bufSize
            let flags: Int32 = (remaining == 0) ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
            let status = compression_stream_process(streamPtr, flags)
            let produced = bufSize - streamPtr.pointee.dst_size

            if produced > 0 {
                try writeExact(fd: dstFD, src: outBuf, count: produced)
                totalWritten += UInt64(produced)
                progress(totalWritten)
            }

            switch status {
            case COMPRESSION_STATUS_END:
                return
            case COMPRESSION_STATUS_OK:
                if produced == 0 && streamPtr.pointee.src_size == 0 && remaining == 0 {
                    throw Error.corrupt
                }
                continue
            default:
                throw Error.corrupt
            }
        }
    }

    private static func preadData(fd: Int32, offset: UInt64, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { raw in
            try preadExact(fd: fd, offset: offset, dst: raw.baseAddress!.assumingMemoryBound(to: UInt8.self), count: count)
        }
        return data
    }

    private static func preadExact(fd: Int32, offset: UInt64, dst: UnsafeMutablePointer<UInt8>, count: Int) throws {
        var got = 0
        while got < count {
            let n = pread(fd, dst.advanced(by: got), count - got, off_t(offset + UInt64(got)))
            if n > 0 {
                got += n
            } else if n == 0 {
                throw Error.corrupt
            } else if errno != EINTR {
                throw Error.ioError(formatErrno("Read error"))
            }
        }
    }

    private static func writeExact(fd: Int32, src: UnsafePointer<UInt8>, count: Int) throws {
        var sent = 0
        while sent < count {
            let n = Darwin.write(fd, src.advanced(by: sent), count - sent)
            if n > 0 {
                sent += n
            } else if n < 0 && errno != EINTR {
                throw Error.ioError(formatErrno("Write error"))
            }
        }
    }

    private static func formatErrno(_ prefix: String) -> String {
        if errno == ENOSPC {
            return "Not enough storage space on device to finish unpacking."
        }
        return "\(prefix): \(String(cString: strerror(errno)))"
    }

    private static func findSignature(_ signature: UInt32, in data: Data, minimumSize: Int) -> Int? {
        guard data.count >= minimumSize else { return nil }
        let lowest = max(0, data.count - minimumSize - 0xFFFF)
        for offset in stride(from: data.count - minimumSize, through: lowest, by: -1)
            where (try? data.le32(offset)) == signature {
            return offset
        }
        return nil
    }
}

private extension Data {
    func slice(_ offset: Int, _ count: Int) throws -> Data {
        guard offset >= 0, count >= 0, offset <= self.count, count <= self.count - offset else {
            throw ZipExtractor.Error.corrupt
        }
        return self[(startIndex + offset) ..< (startIndex + offset + count)]
    }

    func le16(_ offset: Int) throws -> UInt16 {
        try slice(offset, 2).reversed().reduce(0) { $0 << 8 | UInt16($1) }
    }

    func le32(_ offset: Int) throws -> UInt32 {
        try slice(offset, 4).reversed().reduce(0) { $0 << 8 | UInt32($1) }
    }

    func le64(_ offset: Int) throws -> UInt64 {
        try slice(offset, 8).reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }
}