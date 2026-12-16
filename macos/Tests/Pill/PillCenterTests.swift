import Testing
import Combine
import SwiftUI
@testable import Ghostty

@MainActor struct PillCenterTests {
    private static let low = PillCenter.Category(name: "low", priority: .low)
    private static let normalA = PillCenter.Category(name: "normalA", priority: .normal)
    private static let normalB = PillCenter.Category(name: "normalB", priority: .normal)
    private static let high = PillCenter.Category(name: "high", priority: .high)

    private func content(_ text: String) -> PillContent {
        PillContent(text: text, tint: .accentColor)
    }

    @Test func testEmptyByDefault() {
        let center = PillCenter()
        #expect(center.entries.isEmpty)
        #expect(center.primary == nil)
    }

    @Test func testCategoriesShowTogetherByPriority() {
        let center = PillCenter()
        center.post(content("low"), category: Self.low)
        center.post(content("high"), category: Self.high)
        center.post(content("normal"), category: Self.normalA)
        #expect(center.entries.map(\.category) == [Self.high, Self.normalA, Self.low])
        #expect(center.primary?.category == Self.high)
    }

    @Test func testOldestFirstAmongEqualPriority() {
        let center = PillCenter()
        center.post(content("a"), category: Self.normalA)
        center.post(content("b"), category: Self.normalB)
        #expect(center.entries.map(\.category) == [Self.normalA, Self.normalB])
    }

    @Test func testSameCategoryReplacesInPlace() {
        let center = PillCenter()
        center.post(content("a"), category: Self.normalA)
        center.post(content("b"), category: Self.normalB)
        center.post(content("a2"), category: Self.normalA)
        #expect(center.entries.map(\.category) == [Self.normalA, Self.normalB])
        #expect(center.entries.first?.content.text == "a2")
    }

    @Test func testWithdrawPromotesNext() {
        let center = PillCenter()
        center.post(content("normal"), category: Self.normalA)
        center.post(content("high"), category: Self.high)
        center.withdraw(Self.high)
        #expect(center.primary?.category == Self.normalA)
        center.withdraw(Self.normalA)
        #expect(center.primary == nil)
    }

    @Test func testBindShowsAndDismisses() {
        let center = PillCenter()
        let subject = PassthroughSubject<PillContent?, Never>()
        center.bind(Self.normalA, to: subject)

        subject.send(content("a"))
        #expect(center.primary?.content.text == "a")

        subject.send(content("b"))
        #expect(center.entries.count == 1)
        #expect(center.primary?.content.text == "b")

        subject.send(nil)
        #expect(center.primary == nil)
    }

    @Test func testUpdatePillTakesPriority() {
        let center = PillCenter()
        let viewModel = UpdateViewModel()
        center.bind(.update, to: viewModel.$pill)
        center.post(content("other"), category: Self.normalA)
        #expect(center.primary?.category == Self.normalA)

        viewModel.state = .checking(.init(cancel: {}))
        #expect(center.primary?.category == .update)
        #expect(center.primary?.content.text == "Checking for Updates…")
        #expect(center.entries.count == 2)

        viewModel.state = .downloading(.init(cancel: {}, expectedLength: 1000, progress: 500))
        #expect(center.primary?.content.text == "Downloading: 50%")
        #expect(center.primary?.content.reservedWidthText == "Downloading: 100%")

        viewModel.state = .idle
        #expect(center.primary?.category == Self.normalA)
    }

    @Test func testUpdateNotFoundPillActionAcknowledges() {
        var acknowledged = false
        let viewModel = UpdateViewModel()
        viewModel.state = .notFound(.init(acknowledgement: { acknowledged = true }))
        #expect(viewModel.pill?.action != nil)

        viewModel.pill?.action?()
        #expect(acknowledged)
        #expect(viewModel.state == .idle)
        #expect(viewModel.pill == nil)
    }

    @Test func testBindShowsAgainAfterNil() {
       let center = PillCenter()
       let subject = PassthroughSubject<PillContent?, Never>()
       center.bind(Self.normalA, to: subject)

       subject.send(content("a"))
       #expect(center.primary?.content.text == "a")

       subject.send(nil)
       #expect(center.primary == nil)

       // The binding must survive the pill being hidden.
       subject.send(content("b"))
       #expect(center.primary?.content.text == "b")
   }

   @Test func testUpdatePillReappearsAfterIdle() {
       let center = PillCenter()
       let viewModel = UpdateViewModel()
       center.bind(.update, to: viewModel.$pill)

       // First check finds nothing and returns to idle (what the 5s
       // auto-dismiss of "No Updates Available" does).
       viewModel.state = .checking(.init(cancel: {}))
       #expect(center.primary?.category == .update)
       viewModel.state = .idle
       #expect(center.primary == nil)

       // A second check must show the pill again.
        viewModel.state = .checking(.init(cancel: {}))
       #expect(center.primary?.category == .update)
       #expect(center.primary?.content.text == "Checking for Updates…")
   }
}
