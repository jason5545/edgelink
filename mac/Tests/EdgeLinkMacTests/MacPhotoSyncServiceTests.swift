import CryptoKit
import Darwin
import XCTest

final class MacPhotoSyncServiceTests: XCTestCase {
    func testHashReleasesChunksBeforeReturningToTheTask() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let block = Data(repeating: 0x7b, count: 1024 * 1024)
        let tail = Data("last partial chunk".utf8)
        let writer = try FileHandle(forWritingTo: url)
        var expected = SHA256()
        for _ in 0..<64 {
            try writer.write(contentsOf: block)
            expected.update(data: block)
        }
        try writer.write(contentsOf: tail)
        try writer.close()
        expected.update(data: tail)
        let hex = expected.finalize().map { String(format: "%02x", $0) }.joined()

        // Keep the caller's pool alive, as in a detached photo import task.
        autoreleasepool {
            let before = allocatedBytes()
            let actual = MacPhotoSyncService.streamedSHA256Hex(fileURL: url)
            let growth = allocatedBytes() - before
            XCTAssertEqual(actual, hex)
            XCTAssertLessThan(growth, 16 * 1024 * 1024, "FileHandle read buffers accumulated")
        }
    }

    func testReadErrorDoesNotProduceAnEmptyDigest() {
        XCTAssertNil(MacPhotoSyncService.streamedSHA256Hex(fileURL: FileManager.default.temporaryDirectory))
    }

    private func allocatedBytes() -> Int {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return Int(stats.size_in_use)
    }
}
