import CoreGraphics
import Foundation
import XCTest
@testable import ToolBoxCore

final class OCRWorkerClientTests: XCTestCase {
    func testRunsBundledProtocolExecutableAndProjectsDocumentResult() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ocr-worker-client-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let script = root.appendingPathComponent("worker.sh")
        let contents = """
        #!/bin/sh
        test "$HF_HUB_OFFLINE" = "1" || exit 41
        test "$TRANSFORMERS_OFFLINE" = "1" || exit 42
        test "$PADDLE_PDX_DISABLE_MODEL_SOURCE_CHECK" = "True" || exit 43
        test -n "$PADDLE_PDX_CACHE_HOME" || exit 44
        read request
        task=$(printf '%s' "$request" | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["taskID"])')
        printf '{\"type\":\"result\",\"schemaVersion\":1,\"taskID\":\"%s\",\"pipeline\":\"paddleOCRVL\",\"variantID\":\"v1.6\",\"result\":{\"kind\":\"document\",\"markdown\":\"# Result\",\"blocks\":[]}}\\n' "$task"
        """
        try Data(contents.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        let worker = try OCRWorkerRunning(
            executable: OCRWorkerExecutable(
                executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: [script.path]
            ),
            timeout: .seconds(5)
        )
        let image = try XCTUnwrap(makeImage())
        let source = CGImageScreenshotSource(image: image)
        let modelDirectory = root.appendingPathComponent("models", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDirectory, withIntermediateDirectories: true)

        let result = try await worker.run(
            source: source,
            selection: OCRModelSelection(pipeline: .paddleOCRVL, variantID: "v1.6"),
            modelDirectory: modelDirectory
        )

        guard case let .document(document) = result else {
            return XCTFail("expected document result")
        }
        XCTAssertEqual(document.markdown, "# Result")
    }

    /// The real worker reads stdin until EOF before it exits, so the client
    /// must close stdin after sending its single request. This fake has the
    /// same contract; before the fix the client waited for an exit that never
    /// came and threw `timedOut`.
    func testClosesStdinSoEOFDrivenWorkerExits() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("worker.py")
        try Data("""
        import json, sys
        task = json.loads(sys.stdin.readline())["taskID"]
        sys.stdin.read()
        print(json.dumps({"type": "result", "schemaVersion": 1, "taskID": task,
                          "pipeline": "paddleOCRVL", "variantID": "v1.6",
                          "result": {"kind": "document", "markdown": "# EOF", "blocks": []}}))
        """.utf8).write(to: script)

        let result = try await runWorker(script: script, root: root)

        guard case let .document(document) = result else {
            return XCTFail("expected document result")
        }
        XCTAssertEqual(document.markdown, "# EOF")
    }

    /// Runs the bundled `toolbox_ocr_worker.py` end to end with `PIL` and
    /// `paddleocr` stubbed, so the host/worker process lifecycle is exercised
    /// without the Paddle runtime.
    func testBundledPythonWorkerReturnsResultAndExits() async throws {
        let workerDirectory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/ToolBoxOCRWorker", isDirectory: true)
        try XCTSkipUnless(
            FileManager.default.fileExists(
                atPath: workerDirectory.appendingPathComponent("toolbox_ocr_worker.py").path
            ),
            "worker source not found next to the test sources"
        )
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("stubbed_worker.py")
        try Data("""
        import sys, types
        pil = types.ModuleType("PIL")
        image_module = types.ModuleType("PIL.Image")
        class _Image:
            size = (4, 4)
            def __enter__(self): return self
            def __exit__(self, *args): return False
        image_module.open = lambda path: _Image()
        pil.Image = image_module
        sys.modules["PIL"] = pil
        sys.modules["PIL.Image"] = image_module
        paddleocr = types.ModuleType("paddleocr")
        class PaddleOCRVL:
            def __init__(self, **kwargs): pass
            def predict(self, path):
                return [{"markdown": {"markdown_texts": "# Stubbed"}}]
        paddleocr.PaddleOCRVL = PaddleOCRVL
        sys.modules["paddleocr"] = paddleocr
        sys.path.insert(0, \(String(reflecting: workerDirectory.path)))
        import toolbox_ocr_worker
        sys.exit(toolbox_ocr_worker.main())
        """.utf8).write(to: script)
        let modelDirectory = root.appendingPathComponent("models", isDirectory: true)
        for component in ["vl", "layout"] {
            try FileManager.default.createDirectory(
                at: modelDirectory.appendingPathComponent(component, isDirectory: true),
                withIntermediateDirectories: true
            )
        }

        let result = try await runWorker(script: script, root: root)

        guard case let .document(document) = result else {
            return XCTFail("expected document result")
        }
        XCTAssertEqual(document.markdown, "# Stubbed")
    }

    /// A worker that ignores SIGTERM and never exits must not hold the
    /// client past its timeout: previously the task group waited on a
    /// blocking `waitUntilExit()` until the SIGKILL five seconds later (or
    /// forever, if that wait missed the exit).
    func testTimeoutReturnsPromptlyWhenWorkerIgnoresTermination() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("stubborn.sh")
        try Data("#!/bin/sh\ntrap '' TERM\nwhile :; do sleep 1; done\n".utf8).write(to: script)

        let worker = try OCRWorkerRunning(
            executable: OCRWorkerExecutable(
                executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: [script.path]
            ),
            timeout: .milliseconds(500)
        )
        let image = try XCTUnwrap(makeImage())
        let modelDirectory = root.appendingPathComponent("models", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDirectory, withIntermediateDirectories: true)

        let started = Date()
        do {
            _ = try await worker.run(
                source: CGImageScreenshotSource(image: image),
                selection: OCRModelSelection(pipeline: .paddleOCRVL, variantID: "v1.6"),
                modelDirectory: modelDirectory
            )
            XCTFail("expected timeout")
        } catch OCRWorkerClientError.timedOut {
            XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        }
    }

    /// Workers that exit immediately race the exit observer; every run must
    /// still complete.
    func testRepeatedFastExitingWorkersAllComplete() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("fast.py")
        try Data("""
        import json, sys
        task = json.loads(sys.stdin.readline())["taskID"]
        print(json.dumps({"type": "result", "schemaVersion": 1, "taskID": task,
                          "pipeline": "paddleOCRVL", "variantID": "v1.6",
                          "result": {"kind": "document", "markdown": "ok", "blocks": []}}))
        """.utf8).write(to: script)

        for _ in 0..<20 {
            let result = try await runWorker(script: script, root: root)
            guard case let .document(document) = result else {
                return XCTFail("expected document result")
            }
            XCTAssertEqual(document.markdown, "ok")
        }
    }

    private func makeTemporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ocr-worker-client-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func runWorker(script: URL, root: URL) async throws -> OCRResult {
        let worker = try OCRWorkerRunning(
            executable: OCRWorkerExecutable(
                executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
                arguments: [script.path]
            ),
            timeout: .seconds(10)
        )
        let image = try XCTUnwrap(makeImage())
        let modelDirectory = root.appendingPathComponent("models", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDirectory, withIntermediateDirectories: true)
        return try await worker.run(
            source: CGImageScreenshotSource(image: image),
            selection: OCRModelSelection(pipeline: .paddleOCRVL, variantID: "v1.6"),
            modelDirectory: modelDirectory
        )
    }

    private func makeImage() -> CGImage? {
        let context = CGContext(
            data: nil,
            width: 4,
            height: 4,
            bitsPerComponent: 8,
            bytesPerRow: 16,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        return context?.makeImage()
    }
}
