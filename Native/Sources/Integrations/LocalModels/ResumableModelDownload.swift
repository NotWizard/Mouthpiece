import CryptoKit
import Foundation

/// Native URLSession resume data stays local and is keyed by the pinned asset
/// URL. A cancelled attempt finishes only after its resume callback is saved.
final class ResumableModelDownload: @unchecked Sendable {
    private let lock = NSLock()
    private let resumeURL: URL
    private let temporaryURL: URL
    private var task: URLSessionDownloadTask?
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
    private var cancelled = false
    private var resumeReturned = false
    private var finished = false
    private var pendingFailure: Error?
    private var progressObservation: NSKeyValueObservation?

    private init(directory: URL, asset: URL) {
        let hash = SHA256.hash(data: Data(asset.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        resumeURL = directory.appendingPathComponent(hash + ".resume")
        temporaryURL = directory.appendingPathComponent(UUID().uuidString + ".download")
    }

    static func download(_ url: URL, session: URLSession,
                         progress: @escaping @Sendable (Double?) -> Void) async throws -> (URL, URLResponse) {
        let directory = AppPaths.cacheDirectory.appendingPathComponent("model-downloads")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let attempt = ResumableModelDownload(directory: directory, asset: url)
        var resumeData: Data?
        if let size = try? attempt.resumeURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 2_097_152,
           let data = try? Data(contentsOf: attempt.resumeURL),
           (try? PropertyListSerialization.propertyList(from: data, format: nil)) is [String: Any] {
            resumeData = data
        } else { try? FileManager.default.removeItem(at: attempt.resumeURL) }
        do {
            return try await attempt.perform(url, session: session, progress: progress, resumeData: resumeData)
        } catch let error as URLError where resumeData != nil && [
            URLError.Code.cancelled, .badURL, .badServerResponse,
            .cannotDecodeContentData, .resourceUnavailable, .cannotOpenFile,
        ].contains(error.code) {
            // Expired redirect URLs or unusable resume state are retried once
            // from the pinned source. A cancelled operation never restarts.
            try Task.checkCancellation()
            try? FileManager.default.removeItem(at: attempt.resumeURL)
            return try await ResumableModelDownload(directory: directory, asset: url)
                .perform(url, session: session, progress: progress, resumeData: nil)
        }
    }

    private func perform(_ url: URL, session: URLSession,
                         progress: @escaping @Sendable (Double?) -> Void,
                         resumeData: Data?) async throws -> (URL, URLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock(); self.continuation = continuation; lock.unlock()
                let handler: @Sendable (URL?, URLResponse?, Error?) -> Void = { [self] location, response, error in
                    completed(location: location, response: response, error: error)
                }
                let task = resumeData.map { session.downloadTask(withResumeData: $0, completionHandler: handler) }
                    ?? session.downloadTask(with: url, completionHandler: handler)
                progressObservation = task.progress.observe(\.fractionCompleted, options: [.initial, .new]) { value, _ in
                    progress(value.totalUnitCount > 0 ? min(1, value.fractionCompleted) : nil)
                }
                lock.lock(); self.task = task; let shouldCancel = cancelled; lock.unlock()
                task.resume()
                if shouldCancel { cancelTask(task) }
            }
        } onCancel: { self.cancel() }
    }

    private func cancel() {
        lock.lock()
        guard !finished, !cancelled else { lock.unlock(); return }
        cancelled = true
        let task = task
        lock.unlock()
        if let task { cancelTask(task) }
    }

    private func cancelTask(_ task: URLSessionDownloadTask) {
        task.cancel { [self] data in
            if let data { try? data.write(to: resumeURL, options: .atomic) }
            lock.lock(); resumeReturned = true
            let shouldFinish = pendingFailure != nil
            lock.unlock()
            if shouldFinish { finish(.failure(CancellationError())) }
        }
    }

    private func completed(location: URL?, response: URLResponse?, error: Error?) {
        lock.lock()
        if cancelled, !resumeReturned {
            pendingFailure = CancellationError()
            lock.unlock()
            return
        }
        let cancelled = cancelled
        lock.unlock()
        if cancelled { finish(.failure(CancellationError())); return }
        if let error {
            if let resume = (error as NSError).userInfo["NSURLSessionDownloadTaskResumeData"] as? Data {
                try? resume.write(to: resumeURL, options: .atomic)
            }
            finish(.failure(error)); return
        }
        guard let location, let response else { finish(.failure(URLError(.badServerResponse))); return }
        do {
            // URLSession removes its callback URL when this method returns.
            // Move it onto the destination volume before resuming the caller.
            try FileManager.default.moveItem(at: location, to: temporaryURL)
            try? FileManager.default.removeItem(at: resumeURL)
            finish(.success((temporaryURL, response)))
        } catch { finish(.failure(error)) }
    }

    private func finish(_ result: Result<(URL, URLResponse), Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = continuation
        self.continuation = nil
        task = nil
        progressObservation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}
