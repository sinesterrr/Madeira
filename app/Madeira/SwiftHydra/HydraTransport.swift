// SPDX-License-Identifier: GPL-3.0-or-later
// Fork-only Hydra store: streaming HTTP downloads. Direct (non-torrent) files
// use the configured number of parallel HTTP Range workers; TorBox links use
// one stream per file so TorBox's own limits stay happy. Every byte goes
// straight to disk; nothing is held in memory as a whole file.

import Foundation

private enum HydraHTTPError: Error {
    case rangeUnsupported
    case badStatus(Int)
    case writeFailed
}

/// Serial writer over one pre-created file. Each worker has its own logical
/// offset, so concurrent Range segments write at the right place without
/// loading the file into memory.
private final class HydraFileWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "madeira.hydra.writer")

    init(url: URL, truncateTo size: UInt64?, preserveExisting: Bool = false) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if preserveExisting, fm.fileExists(atPath: url.path) {
            let handle = try FileHandle(forUpdating: url)
            if let size, size > 0 {
                let end = try handle.seekToEnd()
                if end != size { try handle.truncate(atOffset: size) }
            }
            self.handle = handle
            return
        }
        try? fm.removeItem(at: url)
        guard fm.createFile(atPath: url.path, contents: nil) else { throw HydraError.message("Could not create the download file.") }
        let handle = try FileHandle(forUpdating: url)
        if let size, size > 0 { try handle.truncate(atOffset: size) }
        self.handle = handle
    }

    func write(_ data: Data, at offset: Int64) -> Bool {
        queue.sync {
            do {
                try handle.seek(toOffset: UInt64(max(0, offset)))
                try handle.write(contentsOf: data)
                return true
            } catch {
                return false
            }
        }
    }

    func close() {
        queue.sync { try? handle.close() }
    }
}

private final class HydraProgress: @unchecked Sendable {
    private let lock = NSLock()
    private let total: Int64
    private let report: (Int64, Int64) -> Void
    private var done: Int64 = 0
    private var lastReport = Date.distantPast

    init(total: Int64, initial: Int64 = 0, report: @escaping (Int64, Int64) -> Void) {
        self.total = total
        self.report = report
        self.done = initial
        if initial > 0 { report(initial, total > 0 ? max(total, initial) : 0) }
    }

    func add(_ bytes: Int64, force: Bool = false) {
        lock.lock()
        done += bytes
        let now = Date()
        let elapsed = now.timeIntervalSince(lastReport)
        let shouldReport = force || elapsed >= 0.25
        if elapsed > 0.25 { lastReport = now }
        let snapshot = done
        lock.unlock()
        if shouldReport { report(snapshot, total > 0 ? max(total, snapshot) : 0) }
    }

    func totalBytes() -> Int64 {
        lock.lock(); defer { lock.unlock() }
        return max(total, done)
    }
}

/// Persisted per-segment progress for a paused direct download. The file
/// sits beside the .part file inside the job's temporary folder, so normal
/// cleanup removes it too.
private final class HydraRangeResumeState: @unchecked Sendable {
    struct Payload: Codable {
        var total: Int64
        var segments: [Int64]
    }

    let stateURL: URL
    let total: Int64
    let count: Int
    private let lock = NSLock()
    private var segments: [Int64]
    private var lastWrite = Date.distantPast
    private(set) var loaded = false

    init(destination: URL, total: Int64, segments: Int, allowResume: Bool) {
        self.stateURL = destination.appendingPathExtension("hydra-resume")
        self.total = total
        self.count = segments
        self.segments = Array(repeating: 0, count: segments)
        if allowResume, let data = try? Data(contentsOf: stateURL),
           let payload = try? JSONDecoder().decode(Payload.self, from: data),
           payload.total == total, payload.segments.count == segments {
            self.segments = payload.segments.map { max(0, $0) }
            self.loaded = true
        }
    }

    func done(index: Int) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        guard index >= 0, index < segments.count else { return 0 }
        return segments[index]
    }

    func totalDone() -> Int64 {
        lock.lock(); defer { lock.unlock() }
        return segments.reduce(0, +)
    }

    func setDone(index: Int, offset: Int64, segmentStart: Int64, length: Int64, force: Bool) {
        lock.lock()
        guard index >= 0, index < segments.count else { lock.unlock(); return }
        let value = min(max(offset - segmentStart, 0), max(0, length))
        segments[index] = max(segments[index], value)
        let now = Date()
        let shouldWrite = force || now.timeIntervalSince(lastWrite) >= 0.5
        if shouldWrite { lastWrite = now; writeLocked() }
        lock.unlock()
    }

    func saveNow() {
        lock.lock(); writeLocked(); lock.unlock()
    }

    private func writeLocked() {
        let payload = Payload(total: total, segments: segments)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? data.write(to: stateURL, options: .atomic)
    }

    func remove() {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.removeItem(at: stateURL)
    }
}

/// One GET Range probe that cancels as soon as the response headers arrive,
/// so a server ignoring Range can never stream the whole file into memory.
private final class HydraRangeProbe: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var session: URLSession?
    private var continuation: CheckedContinuation<(Int64?, Bool), Never>?
    private var status = 0
    private var contentRange: String?
    private var finished = false

    func run(_ request: URLRequest) async -> (Int64?, Bool) {
        return await withCheckedContinuation { (continuation: CheckedContinuation<(Int64?, Bool), Never>) in
            lock.lock()
            self.continuation = continuation
            lock.unlock()
            let config = URLSessionConfiguration.ephemeral
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.timeoutIntervalForRequest = 20
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            self.session = session
            session.dataTask(with: request).resume()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse {
            lock.lock()
            status = http.statusCode
            contentRange = http.value(forHTTPHeaderField: "Content-Range")
            lock.unlock()
        }
        completionHandler(.cancel)
        finish()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish()
    }

    private func finish() {
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        let status = self.status
        let contentRange = self.contentRange
        lock.unlock()
        let session = self.session
        self.session = nil
        session?.finishTasksAndInvalidate()
        var total: Int64?
        if status == 206, let contentRange, let slash = contentRange.lastIndex(of: "/") {
            let raw = contentRange[contentRange.index(after: slash)...].trimmingCharacters(in: .whitespaces)
            if let value = Int64(raw), value > 0 { total = value }
        }
        continuation?.resume(returning: (total, status == 206))
    }
}

/// One HTTP GET, either a Range segment (start/end set) or a whole file.
private final class HydraSegmentTask: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let url: URL
    private let start: Int64
    private let end: Int64?
    private let expectsRange: Bool
    private let headers: [String: String]
    private let writer: HydraFileWriter
    private let progress: HydraProgress
    private let onOffset: ((Int64, Bool) -> Void)?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<Void, Error>?
    private var offset: Int64
    private var finished = false
    private var failure: Error?
    private var lock = NSLock()

    init(url: URL, start: Int64, end: Int64?, expectsRange: Bool, headers: [String: String],
         writer: HydraFileWriter, progress: HydraProgress,
         onOffset: ((Int64, Bool) -> Void)? = nil) {
        self.url = url
        self.start = start
        self.end = end
        self.expectsRange = expectsRange
        self.headers = headers
        self.writer = writer
        self.progress = progress
        self.onOffset = onOffset
        self.offset = start
    }

    func run() async throws {
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                self.continuation = continuation
                lock.unlock()
                var request = URLRequest(url: url)
                request.httpMethod = "GET"
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                request.setValue("Madeira-Hydra/1.0", forHTTPHeaderField: "User-Agent")
                for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
                if let end {
                    request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                }
                let config = URLSessionConfiguration.ephemeral
                config.requestCachePolicy = .reloadIgnoringLocalCacheData
                config.timeoutIntervalForRequest = 60
                config.timeoutIntervalForResource = 3600
                config.waitsForConnectivity = true
                let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
                let task = session.dataTask(with: request)
                self.session = session
                self.task = task
                if Task.isCancelled { task.cancel() }
                task.resume()
            }
        } onCancel: {
            lock.lock()
            let running = task
            lock.unlock()
            running?.cancel()
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        session?.finishTasksAndInvalidate()
        session = nil
        continuation?.resume(with: result)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            failure = HydraError.message("The server sent an invalid answer.")
            completionHandler(.cancel)
            return
        }
        let status = http.statusCode
        if expectsRange {
            guard status == 206 else {
                failure = status == 200 ? HydraHTTPError.rangeUnsupported : HydraError.http(status)
                completionHandler(.cancel)
                return
            }
            if let range = http.value(forHTTPHeaderField: "Content-Range"),
               !range.lowercased().hasPrefix("bytes \(start)-") {
                failure = HydraError.message("The server sent the wrong range.")
                completionHandler(.cancel)
                return
            }
            if let end {
                let wanted = end - start + 1
                if http.expectedContentLength > 0, http.expectedContentLength != wanted {
                    failure = HydraError.message("The server sent an incomplete range.")
                    completionHandler(.cancel)
                    return
                }
            }
        } else {
            guard (200..<300).contains(status) else {
                failure = HydraError.http(status)
                completionHandler(.cancel)
                return
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let ok = writer.write(data, at: offset)
        if !ok {
            failure = HydraHTTPError.writeFailed
            dataTask.cancel()
            return
        }
        offset += Int64(data.count)
        onOffset?(offset, false)
        progress.add(Int64(data.count))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        onOffset?(offset, true)
        if let failure = self.failure {
            finish(.failure(failure))
            return
        }
        if let error {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                finish(.failure(CancellationError()))
            } else {
                finish(.failure(error))
            }
            return
        }
        if let http = task.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            finish(.failure(HydraError.http(http.statusCode)))
            return
        }
        if expectsRange, let end, offset != end + 1 {
            finish(.failure(HydraError.message("The server sent an incomplete range.")))
            return
        }
        progress.add(0, force: true)
        finish(.success(()))
    }
}

enum HydraHTTP {
    /// Downloads `url` to `destination`. `workers` > 1 asks for parallel Range
    /// segments when the server advertises byte ranges; otherwise one stream is
    /// used. `expectedSize` comes from a manifest when the server sends no
    /// Content-Length. `resume` continues partial files/segment state left by
    /// a paused job.
    static func download(url: URL, to destination: URL, workers: Int, expectedSize: Int64? = nil,
                         headers: [String: String] = [:], resume: Bool = false,
                         progress: @escaping (Int64, Int64) -> Void) async throws {
        try Task.checkCancellation()
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if resume, let expectedSize, expectedSize > 0,
           let size = ((try? fm.attributesOfItem(atPath: destination.path))?[.size] as? NSNumber)?.int64Value,
           size == expectedSize,
           !fm.fileExists(atPath: destination.appendingPathExtension("hydra-resume").path) {
            progress(expectedSize, expectedSize)
            return
        }
        let requestedWorkers = min(32, max(1, workers))
        var total = max(0, expectedSize ?? 0)
        var canRange = false

        if requestedWorkers > 1 {
            var info = await probe(url: url, headers: headers)
            if let size = info.total, size > 0 { total = size }
            if info.total == nil || !info.ranges {
                let rangeInfo = await rangeProbe(url: url, headers: headers)
                if let size = rangeInfo.total, size > 0 {
                    total = size
                    info.total = size
                }
                info.ranges = info.ranges || rangeInfo.ranges
            }
            canRange = info.ranges && total >= 2 * 1_048_576
        }

        if requestedWorkers > 1, canRange, total > 0 {
            let segmentCount = min(requestedWorkers, max(1, Int(total / 1_000_000)))
            if segmentCount > 1 {
                do {
                    try await ranged(url: url, to: destination, total: total, segments: segmentCount,
                                     headers: headers, resume: resume, progress: progress)
                    return
                } catch let error as HydraHTTPError {
                    if case .rangeUnsupported = error {
                        HydraLog.event("range unsupported, falling back to one stream")
                        try? fm.removeItem(at: destination)
                    } else {
                        throw error
                    }
                } catch {
                    // A failed range transfer (not cancellation) can still be
                    // retried as one stream; cancellation must stay cancelled.
                    if error is CancellationError || Task.isCancelled { throw error }
                    try? fm.removeItem(at: destination)
                    try? fm.removeItem(at: destination.appendingPathExtension("hydra-resume"))
                    HydraLog.event("range transfer failed, retrying one stream")
                }
            }
        }
        try await singleStream(url: url, to: destination, total: total, headers: headers, resume: resume, progress: progress)
    }

    private static func probe(url: URL, headers: [String: String]) async -> (total: Int64?, ranges: Bool) {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "HEAD"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("Madeira-Hydra/1.0", forHTTPHeaderField: "User-Agent")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            return (nil, false)
        }
        var total: Int64?
        if http.expectedContentLength > 0 {
            total = http.expectedContentLength
        } else if let raw = http.value(forHTTPHeaderField: "Content-Length"), let value = Int64(raw), value > 0 {
            total = value
        }
        let accept = http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() ?? ""
        return (total, accept.contains("bytes"))
    }

    /// Some servers reject HEAD but still honor Range. A 1-byte GET detects
    /// workers support and the total size from Content-Range; the response is
    /// cancelled as soon as headers arrive so no body is downloaded.
    private static func rangeProbe(url: URL, headers: [String: String]) async -> (total: Int64?, ranges: Bool) {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "GET"
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("Madeira-Hydra/1.0", forHTTPHeaderField: "User-Agent")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        return await HydraRangeProbe().run(request)
    }

    private static func ranged(url: URL, to destination: URL, total: Int64, segments: Int,
                               headers: [String: String], resume: Bool,
                               progress: @escaping (Int64, Int64) -> Void) async throws {
        let fm = FileManager.default
        let existingSize = ((try? fm.attributesOfItem(atPath: destination.path))?[.size] as? NSNumber)?.int64Value ?? 0
        let stateURL = destination.appendingPathExtension("hydra-resume")
        if resume, existingSize == total, !fm.fileExists(atPath: stateURL.path) {
            progress(total, total)
            return
        }
        let state = HydraRangeResumeState(destination: destination, total: total, segments: segments,
                                         allowResume: resume && existingSize == total)
        if !state.loaded {
            try? fm.removeItem(at: destination)
            state.remove()
            state.saveNow()
        }
        let writer = try HydraFileWriter(url: destination, truncateTo: UInt64(total), preserveExisting: state.loaded)
        defer { writer.close() }
        let initial = state.loaded ? state.totalDone() : 0
        let reporter = HydraProgress(total: total, initial: initial, report: progress)
        let workers = max(1, segments)
        if initial < total {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for index in 0..<workers {
                    let fullStart = total * Int64(index) / Int64(workers)
                    let fullEnd = total * Int64(index + 1) / Int64(workers) - 1
                    let length = fullEnd - fullStart + 1
                    group.addTask {
                        var lastError: Error = HydraHTTPError.rangeUnsupported
                        for attempt in 0..<3 {
                            try Task.checkCancellation()
                            let done = min(state.done(index: index), length)
                            if done >= length { return }
                            let segmentStart = fullStart + done
                            let segment = HydraSegmentTask(
                                url: url, start: segmentStart, end: fullEnd, expectsRange: true,
                                headers: headers, writer: writer, progress: reporter,
                                onOffset: { offset, force in
                                    state.setDone(index: index, offset: offset, segmentStart: fullStart,
                                                  length: length, force: force)
                                }
                            )
                            do {
                                try await segment.run()
                                state.setDone(index: index, offset: fullEnd + 1, segmentStart: fullStart,
                                              length: length, force: true)
                                return
                            } catch let error as HydraHTTPError {
                                if case .rangeUnsupported = error { throw error }
                                lastError = error
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                lastError = error
                            }
                            if attempt < 2 {
                                try await Task.sleep(nanoseconds: UInt64(1 + attempt) * 1_000_000_000)
                            }
                        }
                        throw lastError
                    }
                }
                try await group.waitForAll()
            }
        }
        let size = ((try? fm.attributesOfItem(atPath: destination.path))?[.size] as? NSNumber)?.int64Value ?? 0
        guard size == total else {
            throw HydraError.message("The download ended with the wrong size (\(HydraFormat.displayBytes(size)) instead of \(HydraFormat.displayBytes(total))).")
        }
        state.remove()
        progress(total, total)
    }

    private static func singleStream(url: URL, to destination: URL, total: Int64,
                                     headers: [String: String], resume: Bool,
                                     progress: @escaping (Int64, Int64) -> Void) async throws {
        var lastError: Error = HydraHTTPError.rangeUnsupported
        for attempt in 0..<3 {
            try Task.checkCancellation()
            do {
                try await singleStreamOnce(url: url, to: destination, total: total, headers: headers,
                                           resume: resume || attempt > 0, progress: progress)
                return
            } catch let error as CancellationError {
                throw error
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                lastError = error
                if attempt < 2 {
                    try await Task.sleep(nanoseconds: UInt64(1 + attempt) * 1_000_000_000)
                }
            }
        }
        throw lastError
    }

    private static func singleStreamOnce(url: URL, to destination: URL, total: Int64,
                                         headers: [String: String], resume: Bool,
                                         progress: @escaping (Int64, Int64) -> Void) async throws {
        let fm = FileManager.default
        let existing = resume && fm.fileExists(atPath: destination.path)
            ? (((try? fm.attributesOfItem(atPath: destination.path))?[.size] as? NSNumber)?.int64Value ?? 0)
            : 0
        if total > 0, existing >= total {
            progress(total, total)
            return
        }
        if existing > 0 {
            let writer = try HydraFileWriter(url: destination, truncateTo: nil, preserveExisting: true)
            let reporter = HydraProgress(total: total, initial: existing, report: progress)
            let task = HydraSegmentTask(
                url: url, start: existing, end: nil, expectsRange: true,
                headers: headers, writer: writer, progress: reporter
            )
            do {
                try await task.run()
                let size = ((try? fm.attributesOfItem(atPath: destination.path))?[.size] as? NSNumber)?.int64Value ?? 0
                writer.close()
                guard size > existing else { throw HydraError.message("The download was empty.") }
                progress(size, total > 0 ? max(total, size) : 0)
                return
            } catch let error as HydraHTTPError {
                writer.close()
                if case .rangeUnsupported = error {
                    // Server does not resume partial files: start over below.
                    try? fm.removeItem(at: destination)
                } else {
                    throw error
                }
            } catch {
                writer.close()
                throw error
            }
        }
        let writer = try HydraFileWriter(url: destination, truncateTo: nil, preserveExisting: false)
        defer { writer.close() }
        let reporter = HydraProgress(total: total, report: progress)
        let task = HydraSegmentTask(
            url: url, start: 0, end: nil, expectsRange: false,
            headers: headers, writer: writer, progress: reporter
        )
        try await task.run()
        let size = ((try? fm.attributesOfItem(atPath: destination.path))?[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else { throw HydraError.message("The download was empty.") }
        progress(size, total > 0 ? max(total, size) : 0)
    }
}

/// Parses Content-Disposition filenames for direct links that hide the name in
/// a header. Returns a safe file name or nil.
enum HydraContentDisposition {
    static func filename(_ response: HTTPURLResponse?) -> String? {
        guard let raw = response?.value(forHTTPHeaderField: "Content-Disposition") else { return nil }
        // filename*=UTF-8''... first, then filename="...".
        if let range = raw.range(of: "filename*=", options: .caseInsensitive) {
            let tail = raw[range.upperBound...].split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
            let value = tail.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            if let encoded = value.split(separator: "'", maxSplits: 2).last.map(String.init) {
                let decoded = encoded.removingPercentEncoding ?? encoded
                let name = HydraFiles.safeName((decoded as NSString).lastPathComponent, fallback: "")
                if !name.isEmpty { return name }
            }
        }
        if let range = raw.range(of: "filename=", options: .caseInsensitive) {
            var tail = raw[range.upperBound...].split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
            tail = tail.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            let name = HydraFiles.safeName((tail as NSString).lastPathComponent, fallback: "")
            if !name.isEmpty { return name }
        }
        return nil
    }
}
