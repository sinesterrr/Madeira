// SPDX-License-Identifier: GPL-3.0-or-later
// Fork-only Hydra store: archive extraction. Uses the system libarchive (the
// same one ModRar wraps) so zip, rar, 7z and common tar/gzip archives all go
// through one checked path; zip/7z fall back to ItchArchive when libarchive is
// unavailable or cannot read the format. Split archive parts are handed to
// libarchive through their first volume.

import Foundation
import Darwin

enum HydraArchive {
    private typealias New = @convention(c) () -> OpaquePointer?
    private typealias Call = @convention(c) (OpaquePointer?) -> Int32
    private typealias Open = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, Int) -> Int32
    private typealias Next = @convention(c) (OpaquePointer?, UnsafeMutablePointer<OpaquePointer?>?) -> Int32
    private typealias Name = @convention(c) (OpaquePointer?) -> UnsafePointer<CChar>?
    private typealias FileType = @convention(c) (OpaquePointer?) -> mode_t
    private typealias EntrySize = @convention(c) (OpaquePointer?) -> Int64
    private typealias Read = @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?, Int) -> Int
    private typealias AddPassphrase = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> Int32

    private static let ok: Int32 = 0
    private static let eof: Int32 = 1
    private static let warn: Int32 = -20
    private static let library = dlopen("/usr/lib/libarchive.2.dylib", RTLD_NOW | RTLD_LOCAL)

    private static func symbol<T>(_ name: String, _ type: T.Type) -> T? {
        guard let library, let pointer = dlsym(library, name) else { return nil }
        return unsafeBitCast(pointer, to: type)
    }

    /// Unpack one archive or a split archive's parts into `destination`. The
    /// caller owns `destination`; on error it is removed here.
    static func extract(archives: [URL], to destination: URL, password: String?,
                        progress: @escaping (UInt64, UInt64) -> Void = { _, _ in }) throws {
        guard !archives.isEmpty else { throw HydraError.archiveDamaged("no file") }
        let fm = FileManager.default
        try? fm.removeItem(at: destination)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let primary = firstPart(archives)
        let noPassword = password?.isEmpty ?? true
        do {
            var done = false
            let single = archives.count == 1
            // zip/7z without a password: use Madeira's proven ItchArchive
            // first; libarchive is the fallback (and handles rar/tar/etc).
            if single, noPassword, ItchArchive.isZip(primary) || ItchArchive.is7z(primary) {
                if (try? ItchArchive.unpackAny(primary, to: destination, progress: progress)) != nil {
                    done = true
                } else {
                    try? fm.removeItem(at: destination)
                    try fm.createDirectory(at: destination, withIntermediateDirectories: true)
                }
            }
            if !done {
                let libDone = try unpackLibArchive(primary: primary, allParts: archives, to: destination, password: password, progress: progress)
                if !libDone {
                    guard noPassword, single else {
                        throw HydraError.archiveUnsupported("unsupported archive format")
                    }
                    try? fm.removeItem(at: destination)
                    try fm.createDirectory(at: destination, withIntermediateDirectories: true)
                    guard try ItchArchive.unpackAny(primary, to: destination, progress: progress) != nil else {
                        throw HydraError.archiveUnsupported(primary.pathExtension.lowercased().isEmpty ? "unknown format" : "." + primary.pathExtension.lowercased())
                    }
                }
            }
            try Task.checkCancellation()
            let contents = try fm.contentsOfDirectory(atPath: destination.path)
            guard !contents.isEmpty else { throw HydraError.archiveDamaged("empty archive") }
        } catch {
            try? fm.removeItem(at: destination)
            throw error
        }
    }

    /// The first volume of a split archive: `x.part1.rar`, `x.001`, `x.7z.001`,
    /// else the first naturally sorted file.
    static func firstPart(_ archives: [URL]) -> URL {
        if archives.count == 1 { return archives[0] }
        let sorted = archives.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        if let partOne = sorted.first(where: { url in
            let stem = url.deletingPathExtension().lastPathComponent.lowercased()
            if let range = stem.range(of: ".part", options: .backwards), Int(stem[range.upperBound...]) == 1 { return true }
            return url.lastPathComponent.lowercased().hasSuffix(".001")
        }) {
            return partOne
        }
        // x.rar is the first volume next to x.r00, x.r01, ...
        if let mainRar = sorted.first(where: { $0.pathExtension.lowercased() == "rar" }) {
            return mainRar
        }
        if sorted.contains(where: { $0.pathExtension.lowercased() == "zip" }),
           let mainZip = sorted.first(where: { $0.pathExtension.lowercased() == "zip" }) {
            return mainZip
        }
        return sorted[0]
    }

    /// Sum of the uncompressed regular-file sizes listed in the archive, or
    /// nil when the headers cannot be scanned. Used only for progress: the
    /// archive file's compressed size is much smaller than what is unpacked.
    private static func uncompressedTotal(primary: URL, password: String?) -> UInt64? {
        guard library != nil else { return nil }
        guard let new = symbol("archive_read_new", New.self),
              let free = symbol("archive_read_free", Call.self),
              let filterAll = symbol("archive_read_support_filter_all", Call.self),
              let formatAll = symbol("archive_read_support_format_all", Call.self),
              let open = symbol("archive_read_open_filename", Open.self),
              let next = symbol("archive_read_next_header", Next.self),
              let pathname = symbol("archive_entry_pathname", Name.self),
              let filetype = symbol("archive_entry_filetype", FileType.self),
              let entrySize = symbol("archive_entry_size", EntrySize.self) else {
            return nil
        }
        let addPassphrase = symbol("archive_read_add_passphrase", AddPassphrase.self)
        guard let reader = new() else { return nil }
        defer { _ = free(reader) }
        _ = filterAll(reader)
        _ = formatAll(reader)
        if let password, !password.isEmpty, let addPassphrase {
            _ = password.withCString { addPassphrase(reader, $0) }
        }
        guard open(reader, primary.path, 1 << 16) == ok else { return nil }
        var total: UInt64 = 0
        while true {
            var entry: OpaquePointer?
            let status = next(reader, &entry)
            if status == eof { break }
            guard status >= warn, let entry else { return nil }
            let type = UInt32(filetype(entry)) & 0o170000
            guard type == 0o100000 else { continue }
            let raw = pathname(entry).map { String(cString: $0) } ?? ""
            guard HydraFiles.safeRelativePath(raw) != nil else { continue }
            let size = entrySize(entry)
            guard size > 0 else { continue }
            let add = UInt64(size)
            total = total > UInt64.max - add ? UInt64.max : total + add
        }
        return total > 0 ? total : nil
    }

    /// Returns false when libarchive could not be loaded or did not recognise
    /// the archive (so the caller may try ItchArchive); throws for real damage,
    /// unsafe entries or a wrong password.
    private static func unpackLibArchive(primary: URL, allParts: [URL], to destination: URL,
                                         password: String?, progress: @escaping (UInt64, UInt64) -> Void) throws -> Bool {
        guard library != nil else { return false }
        guard let new = symbol("archive_read_new", New.self),
              let free = symbol("archive_read_free", Call.self),
              let filterAll = symbol("archive_read_support_filter_all", Call.self),
              let formatAll = symbol("archive_read_support_format_all", Call.self),
              let open = symbol("archive_read_open_filename", Open.self),
              let next = symbol("archive_read_next_header", Next.self),
              let pathname = symbol("archive_entry_pathname", Name.self),
              let filetype = symbol("archive_entry_filetype", FileType.self),
              let read = symbol("archive_read_data", Read.self),
              let errorString = symbol("archive_error_string", Name.self) else {
            return false
        }
        let addPassphrase = symbol("archive_read_add_passphrase", AddPassphrase.self)
        let encrypted = symbol("archive_entry_is_encrypted", Call.self)
        guard let reader = new() else { return false }
        defer { _ = free(reader) }
        _ = filterAll(reader)
        _ = formatAll(reader)
        if let password, !password.isEmpty {
            if let addPassphrase {
                _ = password.withCString { addPassphrase(reader, $0) }
            }
        }
        guard open(reader, primary.path, 1 << 16) == ok else {
            let message = errorString(reader).map { String(cString: $0) } ?? ""
            let lower = message.lowercased()
            if lower.contains("unrecognized format") || lower.contains("unknown format") || lower.contains("empty file") {
                return false
            }
            if lower.contains("passphrase") || lower.contains("password") || lower.contains("encrypted") {
                throw HydraError.archiveUnsupported(password?.isEmpty == false ? "wrong archive password" : "encrypted archive")
            }
            if allParts.count > 1 {
                throw HydraError.archiveUnsupported("split archive volume is missing or unreadable")
            }
            return false
        }
        let fm = FileManager.default
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        var done: UInt64 = 0
        var reported: UInt64 = 0
        let compressedTotal = (try? fm.attributesOfItem(atPath: primary.path)[.size] as? UInt64) ?? 0
        let uncompressed = uncompressedTotal(primary: primary, password: password)
        let total = uncompressed ?? compressedTotal
        let hasAccurateTotal = uncompressed != nil
        if total > 0 { progress(0, total) }
        var seen = Set<String>()
        var files = 0
        func failure(_ fallback: String) -> HydraError {
            let message = errorString(reader).map { String(cString: $0) } ?? fallback
            let lower = message.lowercased()
            if lower.contains("passphrase") || lower.contains("password") || lower.contains("encrypted") {
                return HydraError.archiveUnsupported(password?.isEmpty == false ? "wrong archive password" : "encrypted archive (password required)")
            }
            return HydraError.archiveDamaged(message)
        }
        while true {
            try Task.checkCancellation()
            var entry: OpaquePointer?
            let status = next(reader, &entry)
            if status == eof { break }
            guard status >= warn, let entry else {
                let message = (errorString(reader).map { String(cString: $0) } ?? "").lowercased()
                if message.contains("recognized as") && message.contains("zip") || message.contains("rar") || message.contains("7-zip") {
                    // A damaged archive libarchive did recognise: do not fall back silently.
                    throw failure("it is damaged")
                }
                if message.contains("unrecognized") || message.contains("unknown format") { return false }
                throw failure("it is damaged")
            }
            if let encrypted, encrypted(entry) > 0, password?.isEmpty ?? true {
                throw HydraError.archiveUnsupported("encrypted archive (password required)")
            }
            let raw = pathname(entry).map { String(cString: $0) } ?? ""
            let type = UInt32(filetype(entry)) & 0o170000
            guard type != 0o120000, let name = HydraFiles.safeRelativePath(raw) else {
                throw HydraError.unsafePath(raw)
            }
            let target = destination.appendingPathComponent(name)
            if type == 0o040000 {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }
            guard type == 0o100000 else { continue }
            guard seen.insert(name.lowercased()).inserted else { throw HydraError.unsafePath(name) }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard fm.createFile(atPath: target.path, contents: nil) else {
                throw HydraError.message("Could not write \(name) while unpacking.")
            }
            let output = try FileHandle(forWritingTo: target)
            defer { try? output.close() }
            while true {
                try Task.checkCancellation()
                let count = buffer.withUnsafeMutableBytes { read(reader, $0.baseAddress, $0.count) }
                if count == 0 { break }
                guard count > 0 else { throw failure("it is damaged") }
                try output.write(contentsOf: Data(buffer[0..<count]))
                done += UInt64(count)
                if done - reported >= 4 << 20 {
                    reported = done
                    if hasAccurateTotal {
                        progress(min(done, total), total)
                    } else {
                        progress(done, max(compressedTotal, done))
                    }
                }
            }
            files += 1
        }
        guard files > 0 else { throw HydraError.archiveDamaged("empty archive") }
        if hasAccurateTotal { progress(total, total) } else { progress(done, max(done, 1)) }
        return true
    }
}
