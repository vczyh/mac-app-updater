import Foundation
import Testing
@testable import MacAppUpdater

private final class UpdateArchiveProtocol: URLProtocol {
    static let chunk = Data(repeating: 0x42, count: 64 * 1024)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    private var timer: Timer?
    private var remaining = 4

    override func startLoading() {
        guard let url = request.url, let client else { return }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Length": String(Self.chunk.count * 4)])!
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // Deliver chunks on separate run loop turns so Foundation cannot coalesce
        // the entire response into one final progress notification.
        timer = Timer.scheduledTimer(timeInterval: 0.08, target: self, selector: #selector(sendChunk),
                                     userInfo: nil, repeats: true)
    }

    @objc private func sendChunk() {
        client?.urlProtocol(self, didLoad: Self.chunk)
        remaining -= 1
        if remaining == 0 {
            timer?.invalidate()
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        timer?.invalidate()
        timer = nil
    }
}

@MainActor
struct UpdateDownloadTests {
    private let url = URL(string: "https://update.invalid/Sample.zip")!
    private var configuration: URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UpdateArchiveProtocol.self]
        return config
    }

    @Test func reportsBytesBeforeCompletionAndKeepsArchiveReadable() async throws {
        let total = Int64(UpdateArchiveProtocol.chunk.count * 4)
        var counts = [Int64]()
        let archive = try await UpdateDownload.fetch(url, bytes: total, configuration: configuration) {
            counts.append($0)
        }
        #expect(counts.contains { $0 > 0 && $0 < total })
        #expect(counts == counts.sorted())
        #expect(counts.last == total)
        #expect(try Data(contentsOf: archive.url).count == Int(total))
    }

    @Test func cancellingDuringTransferDoesNotReturnAnArchive() async {
        let task = Task {
            try await UpdateDownload.fetch(url, bytes: Int64(UpdateArchiveProtocol.chunk.count * 4),
                                           configuration: configuration) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            _ = try await task.value
            Issue.record("Cancelled transfer returned an archive")
        } catch {
            #expect(error is CancellationError)
        }
    }

    @Test func rejectsOversizedDownload() async {
        do {
            _ = try await UpdateDownload.fetch(url, bytes: 500, configuration: configuration) { _ in }
            Issue.record("Expected download to stop at the signed size limit")
        } catch {
            #expect((error as? URLError)?.code == .dataLengthExceedsMaximum)
        }
    }
}
