import CryptoKit
import Foundation
import RecorderCore

/// One file of a pinned revision.
struct CohereFile: Sendable, Equatable {
    /// Path in the repository.
    let name: String
    let size: Int64
    /// Lowercase hex.
    let sha256: String

    static let processorConfig = CohereFile(name: "processor_config.json", size: 1_187,
                                            sha256: "c6b8badb39b4621af0348edf9c2fca088ff178d8b6e664933c5023ced493b773")
    static let tokenizer = CohereFile(name: "tokenizer.json", size: 1_816_684,
                                      sha256: "e1d0e811976d86979b8d4320d26b52c626b45588b1d9bb39846613bdb054fee5")

    /// Whether `url` holds exactly this file. Reads it whole, a block at a time.
    func matches(_ url: URL) throws -> Bool {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values?.isRegularFile == true, Int64(values?.fileSize ?? -1) == size else { return false }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        var more = true
        while more {
            try Task.checkCancellation()
            // Each block is autoreleased: without a pool per block, hashing the 2B checkpoint would hold all 4 GB.
            more = try autoreleasepool {
                guard let block = try handle.read(upToCount: 4 << 20), !block.isEmpty else { return false }
                hash.update(data: block)
                return true
            }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined() == sha256
    }
}

/// HTTPS download into `destination` with byte progress. Cancelling the calling task cancels the transfer.
enum CohereDownload {
    static func fetch(_ source: URL, to destination: URL, received: @escaping @Sendable (Int64) -> Void) async throws {
        let transfer = Transfer(destination: destination, received: received)
        let session = URLSession(configuration: .ephemeral, delegate: transfer, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                transfer.start(session.downloadTask(with: source), continuation: continuation)
            }
        } onCancel: { transfer.cancel() }
    }

    private final class Transfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let destination: URL
        private let received: @Sendable (Int64) -> Void
        private let lock = NSLock()
        private var task: URLSessionDownloadTask?
        private var continuation: CheckedContinuation<Void, any Error>?
        private var cancelled = false
        private var moveError: (any Error)?

        init(destination: URL, received: @escaping @Sendable (Int64) -> Void) {
            self.destination = destination; self.received = received
        }

        func start(_ task: URLSessionDownloadTask, continuation: CheckedContinuation<Void, any Error>) {
            let cancelled = lock.withLock {
                self.task = task; self.continuation = continuation
                return self.cancelled
            }
            if cancelled { task.cancel() } else { task.resume() }
        }

        func cancel() {
            let task = lock.withLock { cancelled = true; return self.task }
            task?.cancel()
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            received(totalBytesWritten)
        }

        // The temporary file is deleted when this returns, so it is moved here.
        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
            do {
                guard status == 200 else { throw TranscriberError.engine("Download failed with HTTP \(status)") }
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: location, to: destination)
            } catch { lock.withLock { moveError = error } }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            let (continuation, moveError, cancelled) = lock.withLock {
                defer { self.continuation = nil }
                return (self.continuation, self.moveError, self.cancelled)
            }
            if cancelled { continuation?.resume(throwing: CancellationError()) }
            else if let error { continuation?.resume(throwing: error) }
            else if let moveError { continuation?.resume(throwing: moveError) }
            else { continuation?.resume() }
        }
    }
}
