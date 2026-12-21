import Foundation
import XCTest
@testable import DocSCore

final class TrashServiceTests: XCTestCase {

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("docs-trash-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testListsRestoresAndEmptiesTrash() throws {
        let trashURL = try makeTempDirectory()
        let destinationURL = try makeTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: trashURL)
            try? FileManager.default.removeItem(at: destinationURL)
        }

        try Data("a".utf8).write(to: trashURL.appendingPathComponent("alpha.txt"))
        try Data("b".utf8).write(to: trashURL.appendingPathComponent("beta.txt"))
        try Data("junk".utf8).write(to: trashURL.appendingPathComponent(".DS_Store"))

        let service = TrashService(folder: trashURL)
        let entries = try service.entries()
        XCTAssertEqual(Set(entries.map(\.name)), ["alpha.txt", "beta.txt"])

        let restored = try service.restore(name: "alpha.txt", toDirectory: destinationURL)
        XCTAssertEqual(restored.lastPathComponent, "alpha.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: destinationURL
            .appendingPathComponent("alpha.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: trashURL
            .appendingPathComponent("alpha.txt").path))

        let removed = try service.empty()
        XCTAssertEqual(removed, 1)
        let left = try FileManager.default.contentsOfDirectory(atPath: trashURL.path)
        XCTAssertTrue(left.isEmpty)
    }

    func testReadsPutBackOriginsFromDSStore() throws {
        let trashURL = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: trashURL) }

        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/trash_dsstore.bin")
        try FileManager.default.copyItem(at: fixture, to: trashURL.appendingPathComponent(".DS_Store"))
        try Data().write(to: trashURL.appendingPathComponent("report.txt"))
        try Data().write(to: trashURL.appendingPathComponent("notes 2.md"))

        let entries = try TrashService(folder: trashURL).entries()
        let report = try XCTUnwrap(entries.first(where: { $0.name == "report.txt" }))
        XCTAssertEqual(report.originalPath, "/Users/me/Documents/report.txt")
        XCTAssertEqual(report.originalName, "report.txt")

        let notes = try XCTUnwrap(entries.first(where: { $0.name == "notes 2.md" }))
        XCTAssertEqual(notes.originalPath, "/Users/me/Desktop/notes.md")
        XCTAssertEqual(notes.originalName, "notes.md")
    }

    func testRestoreRefusesToOverwrite() throws {
        let trashURL = try makeTempDirectory()
        let destinationURL = try makeTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: trashURL)
            try? FileManager.default.removeItem(at: destinationURL)
        }

        try Data("new".utf8).write(to: trashURL.appendingPathComponent("alpha.txt"))
        try Data("old".utf8).write(to: destinationURL.appendingPathComponent("alpha.txt"))

        let service = TrashService(folder: trashURL)
        XCTAssertThrowsError(try service.restore(name: "alpha.txt", toDirectory: destinationURL)) { error in
            guard case TrashServiceError.destinationExists = error else {
                return XCTFail("expected destinationExists, got \(error)")
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: trashURL
            .appendingPathComponent("alpha.txt").path))
    }
}
