import Foundation
import XCTest
@testable import Mouthpiece

final class LearningBatchPackingTests: XCTestCase {
    private func sample(_ id: Int64, original: String = "打开 Mouth peace", corrected: String? = "打开 Mouthpiece") -> CorrectionSample {
        CorrectionSample(id: id, original: original, corrected: corrected, timestamp: .now, application: "Fixture")
    }

    private func payload(_ samples: [CorrectionSample], excluded: [String] = []) throws -> (Data, [[String: Any]]) {
        let prompt = try CorrectionBatch.prompt(samples: samples, excludedTerms: excluded)
        let range = try XCTUnwrap(prompt.range(of: "INPUT JSON:\n"))
        let data = Data(prompt[range.upperBound...].utf8)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return (data, try XCTUnwrap(json["records"] as? [[String: Any]]))
    }

    func testFiftyLongRecordsStayTogetherAfterContextCompression() throws {
        let before = "已有 Mouthpiece。" + String(repeating: "甲", count: 300) + "Mouth peace" + String(repeating: "乙", count: 300)
        let after = before.replacingOccurrences(of: "Mouth peace", with: "Mouthpiece")
        let original = (1...50).map { sample(Int64($0), original: before, corrected: after) }
        let plan = CorrectionBatch.prepare(original, excludedTerms: [])
        XCTAssertEqual(plan.samples, original, "Packing must keep original evidence unchanged")
        XCTAssertTrue(plan.oversized.isEmpty)
        let (data, records) = try payload(plan.samples)
        XCTAssertEqual(records.count, 50)
        XCTAssertLessThanOrEqual(data.count, CorrectionBatch.maximumInputBytes)
        XCTAssertTrue(records.allSatisfy { ($0["original"] as? String)?.contains("Mouth peace") == true })
        let response = #"{"terms":[{"term":"Mouthpiece","category":"product","evidence":[{"sampleID":1,"before":"Mouth peace","after":"Mouthpiece"}]}]}"#
        XCTAssertEqual(try CorrectionBatch.parse(response, samples: plan.samples, excludedTerms: []).map(\.term), ["Mouthpiece"])
    }

    func testUnchangedContextIsReducedButNeverErased() throws {
        let original = String(repeating: "保留项目上下文", count: 80)
        let samples = (1...100).map { sample(Int64($0), original: original, corrected: nil) }
        let plan = CorrectionBatch.prepare(samples, excludedTerms: [])
        XCTAssertEqual(plan.samples.count, 100)
        let (data, records) = try payload(plan.samples)
        XCTAssertLessThanOrEqual(data.count, CorrectionBatch.maximumInputBytes)
        XCTAssertTrue(records.allSatisfy { ($0["original"] as? String)?.count ?? 0 >= 16 })
    }

    func testSingletonWaitsInsteadOfBeingExtractedOrQuarantined() {
        let record = sample(1)
        let plan = CorrectionBatch.prepare([record], excludedTerms: [])
        XCTAssertTrue(plan.samples.isEmpty)
        XCTAssertTrue(plan.oversized.isEmpty)
        XCTAssertTrue(plan.waitingForContext)
        XCTAssertThrowsError(try CorrectionBatch.prompt(samples: [record], excludedTerms: [])) { error in
            guard case CorrectionLearningError.insufficientContext = error else { return XCTFail("Expected contextual minimum") }
        }
    }

    func testOversizedRecordCannotForcePerRecordModelCalls() throws {
        let oversized = sample(1, original: String(repeating: "甲", count: 3_000), corrected: String(repeating: "乙", count: 3_000))
        let plan = CorrectionBatch.prepare([oversized, sample(2), sample(3)], excludedTerms: [])
        XCTAssertEqual(plan.oversized.map(\.id), [1])
        XCTAssertEqual(plan.samples.map(\.id), [2, 3])
        _ = try payload(plan.samples)
        let tail = CorrectionBatch.prepare([oversized, sample(2)], excludedTerms: [])
        XCTAssertTrue(tail.samples.isEmpty)
        XCTAssertEqual(tail.oversized.map(\.id), [1])
        XCTAssertTrue(tail.waitingForContext)
    }

    func testLargeRecordIsNotIsolatedWhenTheWholeCohortFits() throws {
        let large = sample(1, original: String(repeating: "甲", count: 2_000), corrected: String(repeating: "乙", count: 2_000))
        let cohort = [large] + (2...50).map { sample(Int64($0), original: "简短项目背景", corrected: nil) }
        let plan = CorrectionBatch.prepare(cohort, excludedTerms: [])
        XCTAssertEqual(plan.samples, cohort)
        XCTAssertTrue(plan.oversized.isEmpty)
        let (data, records) = try payload(plan.samples)
        XCTAssertEqual(records.count, 50)
        XCTAssertLessThanOrEqual(data.count, CorrectionBatch.maximumInputBytes)
    }

    func testSplitBudgetNeverProducesASingletonRequest() throws {
        let before = String(repeating: "甲", count: 700), after = String(repeating: "乙", count: 700)
        var remaining = (1...51).map { sample(Int64($0), original: before, corrected: after) }
        var processed: [Int64] = []
        while !remaining.isEmpty {
            let plan = CorrectionBatch.prepare(remaining, excludedTerms: [])
            XCTAssertGreaterThanOrEqual(plan.samples.count, 2)
            guard plan.samples.count >= 2 else { return }
            XCTAssertTrue(plan.oversized.isEmpty)
            let (data, _) = try payload(plan.samples)
            XCTAssertLessThanOrEqual(data.count, CorrectionBatch.maximumInputBytes)
            processed += plan.samples.map(\.id)
            remaining.removeFirst(plan.samples.count)
        }
        XCTAssertEqual(processed, Array(1...51).map(Int64.init))
    }

    func testEscapedExcludedTermsRespectTheActualJSONBudget() throws {
        let excluded = (0..<50).map { String($0) + String(repeating: "\u{0000}", count: 100) }
        let plan = CorrectionBatch.prepare((1...50).map { sample(Int64($0)) }, excludedTerms: excluded)
        XCTAssertEqual(plan.samples.count, 50)
        let (data, _) = try payload(plan.samples, excluded: excluded)
        XCTAssertLessThanOrEqual(data.count, CorrectionBatch.maximumInputBytes)
    }
}
