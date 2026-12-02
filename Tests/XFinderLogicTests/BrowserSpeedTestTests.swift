import XCTest
import os

final class BrowserSpeedTestTests: XCTestCase {

    private var compactConfig: BrowserSpeedTest.Configuration {
        BrowserSpeedTest.Configuration(
            listFileCount: 120,
            listPasses: 2,
            inMemoryEntryCount: 1_200,
            copyFileCount: 48,
            copySubfolderCount: 6,
            copyFileSizeBytes: 128
        )
    }

    func testRunCompletesAllBenchmarksFormatsMarkdownAndCleansTempDir() async throws {
        let parentDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("xf-speedtest-unit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parentDir) }

        let capturedBox = OSAllocatedUnfairLock<URL?>(initialState: nil)
        let observedLiveBox = OSAllocatedUnfairLock<Bool>(initialState: false)

        let report = try await BrowserSpeedTest.run(
            configuration: compactConfig,
            baseTempDirectory: parentDir,
            indexProbe: { .notActive },
            onTempDirectoryCreated: { url in
                capturedBox.withLock { $0 = url }
            },
            beforeStepHook: { step, url in
                if step == .copyAcrossSubfolders {
                    let exists = FileManager.default.fileExists(atPath: url.path)
                    observedLiveBox.withLock { $0 = exists }
                }
            }
        )

        let createdTempURL = try XCTUnwrap(capturedBox.withLock { $0 })
        XCTAssertTrue(createdTempURL.lastPathComponent.hasPrefix("xfinder-speedtest-"))
        XCTAssertTrue(observedLiveBox.withLock { $0 }, "Temp dir must exist while benchmark runs")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: createdTempURL.path),
            "Temp dir must be removed in defer after completion"
        )

        XCTAssertEqual(report.steps.count, 4)
        for kind in [BrowserSpeedTest.StepKind.listDirectory, .filterAndSort, .copyAcrossSubfolders] {
            let step = try XCTUnwrap(report.steps.first(where: { $0.kind == kind }))
            XCTAssertTrue(step.isAvailable)
            XCTAssertNotNil(step.durationMs)
            XCTAssertGreaterThan(step.itemsPerSecond ?? 0, 0)
        }

        let indexStep = try XCTUnwrap(report.steps.first(where: { $0.kind == .filenameIndexQuery }))
        XCTAssertFalse(indexStep.isAvailable)
        XCTAssertNil(indexStep.durationMs)

        let markdown = BrowserSpeedTest.formatMarkdown(report: report)
        XCTAssertTrue(markdown.contains("| Benchmark | Items | Time (ms) | Throughput |"))
        XCTAssertTrue(markdown.contains("| FilenameIndex query latency | — | N/A | N/A |"))
    }

    func testTempDirectoryAlwaysRemovedWhenErrorOccursMidRun() async throws {
        let parentDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("xf-speedtest-err-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parentDir) }

        let capturedBox = OSAllocatedUnfairLock<URL?>(initialState: nil)

        do {
            _ = try await BrowserSpeedTest.run(
                configuration: compactConfig,
                baseTempDirectory: parentDir,
                onTempDirectoryCreated: { url in
                    capturedBox.withLock { $0 = url }
                },
                beforeStepHook: { step, _ in
                    // Throw after listDirectory has already populated 120 files inside tempRoot
                    if step == .copyAcrossSubfolders {
                        throw BrowserSpeedTest.SpeedTestError.injectedFailure
                    }
                }
            )
            XCTFail("Expected injectedFailure to be thrown")
        } catch let error as BrowserSpeedTest.SpeedTestError {
            XCTAssertEqual(error, .injectedFailure)
        }

        let createdTempURL = try XCTUnwrap(capturedBox.withLock { $0 })
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: createdTempURL.path),
            "Temp directory must be cleaned up even when a step throws mid-run"
        )
    }

    func testTempDirectoryAlwaysRemovedWhenCancelledMidRun() async throws {
        let parentDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("xf-speedtest-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parentDir) }

        let capturedBox = OSAllocatedUnfairLock<URL?>(initialState: nil)
        let stepReachedSem = DispatchSemaphore(value: 0)
        let proceedSem = DispatchSemaphore(value: 0)

        let task = Task {
            try await BrowserSpeedTest.run(
                configuration: compactConfig,
                baseTempDirectory: parentDir,
                onTempDirectoryCreated: { url in
                    capturedBox.withLock { $0 = url }
                },
                beforeStepHook: { step, _ in
                    if step == .filterAndSort {
                        stepReachedSem.signal()
                        _ = proceedSem.wait(timeout: .now() + 2.0)
                    }
                }
            )
        }

        XCTAssertEqual(stepReachedSem.wait(timeout: .now() + 5.0), .success)
        let liveURL = try XCTUnwrap(capturedBox.withLock { $0 })
        XCTAssertTrue(FileManager.default.fileExists(atPath: liveURL.path))

        task.cancel()
        proceedSem.signal()

        do {
            _ = try await task.value
            XCTFail("Expected cancelled task to throw")
        } catch {
            // Expected SpeedTestError.cancelled or CancellationError
        }

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: liveURL.path),
            "Temp directory must be removed in defer when task is cancelled"
        )
    }
}
