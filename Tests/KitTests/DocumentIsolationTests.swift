import Foundation
import Testing
@testable import StudioKit

@Test func pausedFitAllowsReadsAndExportsThenCancels() throws {
    let cache = MotionCache(), other = MotionCache(), project = Project()
    let started = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        defer { finished.signal() }
        do {
            _ = try cache.read(project, train: true) { _, _, _ in
                started.signal()
                _ = resume.wait(timeout: .now() + 20)
                throw CancellationError()
            }
            Issue.record("Cancelled model was returned")
        } catch is CancellationError {} catch { Issue.record(error) }
    }
    defer { resume.signal() }
    try #require(started.wait(timeout: .now() + 10) == .success)
    let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: output) }
    _ = try Engine.stage(project, page: 1, mode: 0, time: 0.75, session: other)
    try Engine.exportChoice(project, name: "Database", to: output, session: other)
    #expect(try !Data(contentsOf: output).isEmpty)
    _ = try cache.read(project, train: false)
    #expect(finished.wait(timeout: .now()) == .timedOut)
    resume.signal()
    #expect(finished.wait(timeout: .now() + 5) == .success)
    #expect(!cache.hasCurrentFit)
    _ = try cache.read(project, train: true)
    #expect(cache.hasCurrentFit)
    #expect(!other.hasCurrentFit)
}

@Test func changedDocumentRejectsOldFitEvenAfterUndo() throws {
    let cache = MotionCache(), project = Project()
    _ = try cache.read(project, train: true) { progress, _, _ in
        guard progress == 0.03 else { return }
        var edit = project
        edit["contact"] = 0.09
        _ = try cache.read(edit, train: false)
        _ = try cache.read(project, train: false)
    }
    #expect(!cache.hasCurrentFit)
}

@Test @MainActor func latestPreviewWinsAfterScrubAndCancel() async throws {
    let queue = StagePreviewQueue()
    let (began, signal) = AsyncStream<Void>.makeStream()
    let release = DispatchSemaphore(value: 0)
    var displayed: [Int] = []
    queue.submit {
        signal.yield()
        signal.finish()
        _ = release.wait(timeout: .now() + 10)
        #expect(Task.isCancelled)
        throw CancellationError()
    } publish: { _ in Issue.record("Obsolete error reached the stage") }
    for await _ in began { break }
    for i in 1...100 {
        queue.submit {
            #expect(i == 100)
            return StageFrame(panes: [], titles: [], current: i)
        } publish: { result in
            if case .success(let frame) = result { displayed.append(frame.current) }
        }
    }
    release.signal()
    await queue.waitUntilIdle()
    #expect(displayed == [100])
    queue.submit { StageFrame(panes: [], titles: []) } publish: { _ in Issue.record("Cancelled frame published") }
    queue.cancel()
    await queue.waitUntilIdle()
}

@Test func failedExportLeavesSourceAndPriorBundleAlone() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("demo.nmotionproject")
    let original = try Project().encoded()
    try original.write(to: source)
    #expect(throws: StudioError.self) { try Engine.exportChoice(Project(), name: "Database", to: source, source: source) }
    #expect(throws: StudioError.self) { try Engine.run(["features", source.path, "--out", source.path]) }
    #expect(try Data(contentsOf: source) == original)
    let target = root.appendingPathComponent("networks")
    try writeMotionDirectory(to: target) { try original.write(to: $0.appendingPathComponent("kept")) }
    #expect(throws: CancellationError.self) {
        try writeMotionDirectory(to: target) { staging in
            try Data().write(to: staging.appendingPathComponent("unfinished"))
            throw CancellationError()
        }
    }
    #expect(try Data(contentsOf: target.appendingPathComponent("kept")) == original)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 2)
}

@Test func alternateSourcePathCannotBeReplacedByExport() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:root) }
    let file = root.appendingPathComponent("source.nmotionproject")
    let alias = root.appendingPathComponent("model.nmotion")
    try Project().encoded().write(to:file)
    try FileManager.default.linkItem(at:file,to:alias)
    #expect(throws:StudioError.self) { try Engine.checkDestination(alias,source:file) }
    try Engine.checkDestination(root.appendingPathComponent("fresh"),source:file)
}

#if os(macOS)
import Darwin

@Test @MainActor func motionCacheFollowsDocumentIdentityAndLifetime() {
    final class Owner {}
    weak var released: MotionCache?
    autoreleasepool {
        let document = Owner(), copy = Owner()
        let cache = MotionCache.forDocument(document)
        released = cache
        #expect(cache === MotionCache.forDocument(document))
        #expect(cache !== MotionCache.forDocument(copy))
    }
    #expect(released == nil)
}

/// Opt-in CPU path from the main actor through the window's preview queue and
/// back. Renderer submission and display timing have separate measurements.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOTION_INTERACTION_PATH"] != nil))
@MainActor func measuredPreviewLatency() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["MOTION_INTERACTION_PATH"])
    let project = Project(), session = MotionCache(), fitting = MotionCache()
    let requests = StagePreviewQueue()
    let clock = ContinuousClock()
    var elapsed = [Double](), released = [Double]()
    let warm = try Engine.stage(project,page:2,mode:2,time:0,session:session)
    let task = Task.detached(priority: .utility) {
        try Engine.train(project,session:fitting) { _,_,_ in try Task.checkCancellation() }
    }
    defer { task.cancel() }
    let started = clock.now
    for i in 0..<180 {
        let scrub = i % 4 == 0
        var delivered: Int?
        let start = clock.now
        for j in 0..<(scrub ? 12 : 1) {
            let position = Double((i*12+j)%warm.count) / Double(warm.count)
            requests.submit {
                try Engine.stage(project,page:scrub ? 1:2,mode:scrub ? 0:2,time:position,session:session)
            } publish: { result in
                do { delivered = try result.get().current }
                catch { Issue.record(error) }
            }
        }
        await requests.waitUntilIdle()
        let ms = (clock.now-start) / .milliseconds(1)
        if scrub {
            let position = Double((i*12+11)%warm.count) / Double(warm.count)
            #expect(delivered == min(warm.count-1,Int(position*Double(warm.count))))
            released.append(ms)
        } else {
            #expect(delivered != nil)
            elapsed.append(ms)
        }
    }
    let seconds = (clock.now-started) / .seconds(1)
    _ = try await task.value
    var usage = rusage()
    try #require(getrusage(RUSAGE_SELF,&usage) == 0)
    func p95(_ samples: [Double]) -> Double { samples.sorted()[Int(ceil(0.95*Double(samples.count)))-1] }
    let data: [String:Double] = ["playbackFrames":Double(elapsed.count), "scrubReleases":Double(released.count),
        "playbackP95MS":p95(elapsed), "scrubP95MS":p95(released), "workSeconds":seconds,
        "overFrameBudget":Double(elapsed.filter { $0 > 1000/60 }.count), "peakProcessBytes":Double(usage.ru_maxrss)]
    try JSONEncoder().encode(data).write(to:URL(fileURLWithPath:path),options:.atomic)
}
#endif
