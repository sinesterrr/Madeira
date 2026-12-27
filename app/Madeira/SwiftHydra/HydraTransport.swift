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

    init(url: URL, truncateTo size: UInt64?) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: url)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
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

    init(total: Int64, report: @escaping (Int64, Int64) -> Void) {
        self.total = total
        self.report = report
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

/// One HTTP GET, either a Range segment (start/end set) or a whole file.
private final class HydraSegmentTask: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let url: URL
    private let start: Int64
    private let end: Int64?
    private let expectsRange: Bool
    private let headers: [String: String]
    private let writer: HydraFileWriter
    private let progress: HydraProgress
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<Void, Error>?
    private var offset: Int64
    private var finished = false
    private var failure: Error?
    private var lock = NSLock()

    init(url: URL, start: Int64, end: Int64?, expectsRange: Bool, headers: [String: String],
         writer: HydraFileWriter, progress: HydraProgress) {
        self.url = url
        self.start = start
        self.end = end
        self.expectsRange = expectsRange
        self.headers = headers
        self.writer = writer
        self.progress = progress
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
        progress.add(Int64(data.count))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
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
        progress.add(0, force: true)
        finish(.success(()))
    }
}

enum HydraHTTP {
    /// Downloads `url` to `destination`. `workers` > 1 asks for parallel Range
    /// segments when the server advertises byte ranges; otherwise one stream is
    /// used. `expectedSize` comes from a manifest when the server sends no
    /// Content-Length.
    static func download(url: URL, to destination: URL, workers: Int, expectedSize: Int64? = nil,
                         headers: [String: String] = [:],
                         progress: @escaping (Int64, Int64) -> Void) async throws {
        try Task.checkCancellation()
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let requestedWorkers = min(32, max(1, workers))
        var total = max(0, expectedSize ?? 0)
        var canRange = false

        if requestedWorkers > 1 {
            let info = await probe(url: url, headers: headers)
            if let size = info.total, size > 0 { total = size }
            canRange = info.ranges && total >= 2 * 1_048_576
        }

        if requestedWorkers > 1, canRange, total > 0 {
            let segmentCount = min(requestedWorkers, max(1, Int(total / 1_000_000)))
            if segmentCount > 1 {
                do {
                    try await ranged(url: url, to: destination, total: total, segments: segmentCount,
                                     headers: headers, progress: progress)
                    return
                } catch let error as HydraHTTPError {
                    if case .rangeUnsupported = error {
                        HydraLog.event("range unsupported, falling back to one stream")
                    } else {
                        throw error
                    }
                } catch {
                    // A failed range transfer (not cancellation) can still be
                    // retried as one stream; cancellation must stay cancelled.
                    if error is CancellationError || Task.isCancelled { throw error }
                    try? fm.removeItem(at: destination)
                    HydraLog.event("range transfer failed, retrying one stream")
                }
            }
        }
        try await singleStream(url: url, to: destination, total: total, headers: headers, progress: progress)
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

    private static func ranged(url: URL, to destination: URL, total: Int64, segments: Int,
                               headers: [String: String],
                               progress: @escaping (Int64, Int64) -> Void) async throws {
        let writer = try HydraFileWriter(url: destination, truncateTo: UInt64(total))
        defer { writer.close() }
        let reporter = HydraProgress(total: total, report: progress)
        let workers = max(1, segments)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<workers {
                let start = total * Int64(index) / Int64(workers)
                let end = total * Int64(index + 1) / Int64(workers) - 1
                let segmentStart = start
                let segmentEnd = end
                group.addTask {
                    var lastError: Error = HydraHTTPError.rangeUnsupported
                    for attempt in 0..<3 {
                        try Task.checkCancellation()
                        let segment = HydraSegmentTask(
                            url: url, start: segmentStart, end: segmentEnd, expectsRange: true,
                            headers: headers, writer: writer, progress: reporter
                        )
                        do {
                            try await segment.run()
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
        let size = ((try? FileManager.default.attributesOfItem(atPath: destination.path))?[.size] as? NSNumber)?.int64Value ?? 0
        guard size == total else {
            throw HydraError.message("The download ended with the wrong size (\(HydraFormat.displayBytes(size)) instead of \(HydraFormat.displayBytes(total))).")
        }
        progress(total, total)
    }

    private static func singleStream(url: URL, to destination: URL, total: Int64,
                                     headers: [String: String],
                                     progress: @escaping (Int64, Int64) -> Void) async throws {
        let writer = try HydraFileWriter(url: destination, truncateTo: nil)
        defer { writer.close() }
        let reporter = HydraProgress(total: total, report: progress)
        let task = HydraSegmentTask(
            url: url, start: 0, end: nil, expectsRange: false,
            headers: headers, writer: writer, progress: reporter
        )
        try await task.run()
        let size = ((try? FileManager.default.attributesOfItem(atPath: destination.path))?[.size] as? NSNumber)?.int64Value ?? 0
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
