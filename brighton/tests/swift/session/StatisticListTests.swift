import XCTest
@testable import BrightonEngine

/// the counters the developer report reads are named and self describing: the same list with or without the translator,
/// distinct dotted names, and the hook counters follow the engine's own
final class StatisticListTests: XCTestCase {
    private func list(dbt: DBTEngine.Statistics?, hook: [(name: String, level: Bool, value: UInt64)] = []) -> [EmulationSession.Statistic] {
        EmulationSession.statisticList(retired: 100, virtualTime: 200, idleNanoseconds: 300, dbt: dbt, panelLit: true, hook: hook)
    }

    func testNamesAreDistinctDottedAndStableWithoutTheTranslator() {
        let with = list(dbt: DBTEngine.Statistics()), without = list(dbt: nil)
        XCTAssertEqual(with.map(\.name), without.map(\.name))
        XCTAssertEqual(Set(with.map(\.name)).count, with.count)
        for statistic in with {
            XCTAssertTrue(statistic.name.contains("."), statistic.name)
            XCTAssertFalse(statistic.name.contains(" ") || statistic.name.contains("\t") || statistic.name.contains("\n"), statistic.name)
        }
        XCTAssertTrue(without.dropFirst(3).filter { !$0.level }.allSatisfy { $0.value == 0 })
    }

    func testValuesComeFromTheirSources() {
        var stats = DBTEngine.Statistics()
        stats.blocksTranslated = 7
        stats.flushes = 2
        stats.translateNanoseconds = 9
        stats.exitReasons = [1, 2, 3, 4, 5]
        let found = Dictionary(uniqueKeysWithValues: list(dbt: stats).map { ($0.name, $0) })
        XCTAssertEqual(found["engine.retired"]?.value, 100)
        XCTAssertEqual(found["engine.virtual_time"]?.value, 200)
        XCTAssertEqual(found["engine.idle_ns"]?.value, 300)
        XCTAssertEqual(found["engine.blocks"]?.value, 7)
        XCTAssertEqual(found["engine.flushes"]?.value, 2)
        XCTAssertEqual(found["engine.translate_ns"]?.value, 9)
        XCTAssertEqual([found["engine.exit.interpreted"]?.value, found["engine.exit.limit"]?.value, found["engine.exit.tlb"]?.value,
                        found["engine.exit.table"]?.value, found["engine.exit.link"]?.value], [1, 2, 3, 4, 5])
        XCTAssertEqual(found["engine.panel_lit"]?.value, 1)
        XCTAssertEqual(found["engine.panel_lit"]?.level, true)
        XCTAssertEqual(found["engine.retired"]?.level, false)
    }

    func testHookCountersFollowTheEngineOnes() {
        let engineOnly = list(dbt: nil)
        let combined = list(dbt: nil, hook: [("hook.game_presents", false, 5), ("hook.depth", true, 2)])
        XCTAssertEqual(Array(combined.prefix(engineOnly.count)), engineOnly)
        XCTAssertEqual(combined.suffix(2).map(\.name), ["hook.game_presents", "hook.depth"])
        XCTAssertEqual(combined.suffix(2).map(\.value), [5, 2])
        XCTAssertEqual(combined.suffix(2).map(\.level), [false, true])
    }

    func testWaitAndWorkCountersHaveSeparateSources() {
        let list = EmulationSession.statisticList(retired: 0, virtualTime: 0, idleNanoseconds: 300,
            pacingNanoseconds: 100, awaitingNanoseconds: 200, busyNanoseconds: 700, dbt: nil, panelLit: false, hook: [])
        let found = Dictionary(uniqueKeysWithValues: list.map { ($0.name, $0.value) })
        XCTAssertEqual(found["engine.pacing_ns"], 100)
        XCTAssertEqual(found["engine.wfi_wait_ns"], 200)
        XCTAssertEqual(found["engine.busy_ns"], 700)
        XCTAssertEqual(found["engine.idle_ns"], 300)
    }

    func testLagForgivenessCountersComeFromTheirSource() {
        let list = EmulationSession.statisticList(retired: 0, virtualTime: 0, idleNanoseconds: 0,
            forgivenLags: 4, forgivenLagNanoseconds: 1_300_000_000, dbt: nil, panelLit: false, hook: [])
        let found = Dictionary(uniqueKeysWithValues: list.map { ($0.name, $0) })
        XCTAssertEqual(found["engine.lag_forgiven"]?.value, 4)
        XCTAssertEqual(found["engine.lag_forgiven_ns"]?.value, 1_300_000_000)
        XCTAssertEqual(found["engine.lag_forgiven"]?.level, false)
    }
}
