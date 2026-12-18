import Foundation

// URLSession's async download convenience method can suppress didWriteData.
// Use a delegate-only task and deliver its events in order to the main actor.
final class UpdateDownload: NSObject, URLSessionDownloadDelegate {
    final class Archive: Sendable {
        let url: URL
        let response: URLResponse

        init(temporary: URL, response: URLResponse) throws {
            self.response = response
            url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            // The session removes its temporary file when the delegate returns.
            try FileManager.default.moveItem(at: temporary, to: url)
        }

        deinit { try? FileManager.default.removeItem(at: url) }
    }

    private enum Event: Sendable {
        case received(Int64)
        case downloaded(Archive)
    }

    private let total: Int64
    private let events: AsyncThrowingStream<Event, Error>.Continuation

    private init(total: Int64, events: AsyncThrowingStream<Event, Error>.Continuation) {
        self.total = total
        self.events = events
    }

    @MainActor
    static func fetch(_ url: URL, bytes: Int64, configuration: URLSessionConfiguration = .ephemeral,
                      report: (Int64) -> Void) async throws -> Archive {
        try Task.checkCancellation()
        let (stream, continuation) = AsyncThrowingStream<Event, Error>.makeStream()
        let delegate = UpdateDownload(total: bytes, events: continuation)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        session.downloadTask(with: url).resume()
        for try await event in stream {
            try Task.checkCancellation()
            switch event {
            case .received(let count): report(count)
            case .downloaded(let archive): return archive
            }
        }
        try Task.checkCancellation()
        throw URLError(.badServerResponse)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesWritten <= total else {
            events.finish(throwing: URLError(.dataLengthExceedsMaximum))
            downloadTask.cancel()
            return
        }
        events.yield(.received(totalBytesWritten))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        do {
            guard let response = downloadTask.response else { throw URLError(.badServerResponse) }
            events.yield(.downloaded(try Archive(temporary: location, response: response)))
        } catch { events.finish(throwing: error) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        events.finish(throwing: error)
    }
}
