import Foundation

/// Reads the library once and runs every enabled plan. A failing plan stops at its first error (its
/// `InProgress` folder stays); the following plans still run, and the result reports every failure.
public struct ExportRunner {
    private let log = Log("Runner")
    public var executorOptions: ExecutorOptions

    public init(executorOptions: ExecutorOptions = ExecutorOptions()) {
        self.executorOptions = executorOptions
    }

    public struct Failure: Sendable {
        public var plan: String
        public var error: String
    }

    @discardableResult
    public func run(config: Config, reader: PhotoLibraryReader, libraryPath: String) async throws -> [Failure] {
        let plans = config.plans.filter(\.enabled)
        for plan in config.plans where !plan.enabled {
            log.info("Plan \(plan.name) is disabled, skipped")
        }
        guard !plans.isEmpty else {
            log.warn("No enabled plan")
            return []
        }

        let timer = StageTimer()
        let library = try await timer.measure("read library") { try await reader.read() }
        var failures: [Failure] = []
        for plan in plans {
            log.info("===== Plan \(plan.name) =====")
            let planTimer = StageTimer()
            do {
                try ExportEngine(libraryPath: libraryPath, executorOptions: executorOptions)
                    .run(try plan.job(), library: library, timer: planTimer)
            } catch {
                log.error("Plan \(plan.name) failed: \(error)")
                failures.append(Failure(plan: plan.name, error: "\(error)"))
            }
            planTimer.logSummary()
        }
        timer.logSummary()
        if !failures.isEmpty {
            log.error("\(failures.count) of \(plans.count) plans failed: \(failures.map(\.plan).joined(separator: ", "))")
        }
        return failures
    }
}
