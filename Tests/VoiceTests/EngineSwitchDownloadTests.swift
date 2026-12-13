import XCTest
@testable import Voice

/// Switching engine must never cancel a model download.
final class EngineSwitchDownloadTests: XCTestCase {
    @MainActor
    func testEngineSwitchesLeaveRunningDownloadsAlone() throws {
        let suite = "murmur.engineswitch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let manager = ModelManager(loadDiskState: false)
        let store = SettingsStore(defaults: defaults, profileDirectory: directory, apiKeyLookup: { _ in nil })
        store.modelManager = manager

        let models: [LocalModel] = [.cohereTranscribe2, .cohereTranscribe2Nano]
        let tasks = models.map { _ in Task<Void, Never> { try? await Task.sleep(nanoseconds: 60_000_000_000) } }
        defer { tasks.forEach { $0.cancel() } }
        for (model, task) in zip(models, tasks) {
            manager.adoptDownloadTaskForTesting(task, model: model)
        }

        store.useCloudEngine = true
        store.useCloudEngine = false
        store.useCloudEngine = true
        defaults.set(true, forKey: SelfHostedConnection.useKey)
        store.applySelfHostedSettings()
        defaults.set(false, forKey: SelfHostedConnection.useKey)
        store.applySelfHostedSettings()

        for (model, task) in zip(models, tasks) {
            XCTAssertFalse(task.isCancelled, "\(model) download was cancelled by an engine switch")
            XCTAssertFalse(manager.isDownloadTaskCancelledForTesting(model))
            XCTAssertEqual(manager.state[model], .downloading)
        }
        XCTAssertEqual(Set(manager.activeDownloads), Set(models))
    }
}
