import XCTest
@testable import GiroCrabUI
import GiroCrabCore

/// #383: the split flow behind „Umsatz aufteilen (Splitbuchung)“ saves and reads back.
@MainActor
final class SplitBookingTests: XCTestCase {
    func testSplitSavesInvalidateTotalsOnlyOnSuccess() throws {
        let model = AppModel(options: LaunchOptions(arguments: ["--demo-seed"], environment: [:]))
        let booking = try XCTUnwrap(model.bookings.first { $0.amountCents < 0 && !$0.isPending && $0.splitCount == 0 })
        let half = booking.amountCents / 2
        let parts = [
            TransactionSplitInput(uuid: nil, categoryId: booking.categoryId, amountCents: half, note: "a"),
            TransactionSplitInput(uuid: nil, categoryId: nil, amountCents: booking.amountCents - half, note: "b"),
        ]
        var version = model.totalsVersion
        XCTAssertNil(model.saveSplits(parts, for: booking))
        XCTAssertGreaterThan(model.totalsVersion, version)
        version = model.totalsVersion
        XCTAssertNotNil(model.saveSplits([parts[0]], for: booking))
        XCTAssertEqual(model.totalsVersion, version)
        XCTAssertNil(model.saveSplits([], for: booking))
        XCTAssertGreaterThan(model.totalsVersion, version)
    }

    func testNewPartsCanInheritOrClearTagsInOneSave() throws {
        let model = AppModel(options: LaunchOptions(arguments: ["--demo-seed"], environment: [:]))
        let vault = try XCTUnwrap(model.vault)
        let booking = try XCTUnwrap(model.bookings.first { $0.amountCents < -1 && !$0.isPending && $0.splitCount == 0 })
        let tag = try vault.createTag(name: "Split-Test", colorHex: "").id
        try vault.setBookingTags(bookingId: booking.id, tagIds: [tag])
        let first = booking.amountCents / 2
        let rows = [first, booking.amountCents - first].map {
            TransactionSplitInput(uuid: nil, categoryId: nil, amountCents: $0, note: "")
        }
        XCTAssertNil(model.saveSplits(rows, for: booking, tagEdits: [1: []]))
        let saved = try vault.splitEditorState(transactionId: booking.id)
        let firstID = try XCTUnwrap(saved.parts.first?.uuid)
        let lastID = try XCTUnwrap(saved.parts.last?.uuid)
        XCTAssertNotEqual(firstID, lastID)
        XCTAssertEqual(saved.tagsByUuid[firstID], [tag])
        XCTAssertTrue(saved.tagsByUuid[lastID, default: []].isEmpty)
    }

    func testSaveSplitsRoundTrips() async throws {
        let model = AppModel(options: LaunchOptions(arguments: ["--demo-seed"], environment: [:]))
        let booking = try XCTUnwrap(model.bookings.first { $0.amountCents < 0 && !$0.isPending && $0.splitCount == 0 })
        let half = booking.amountCents / 2
        let parts = [
            TransactionSplitInput(uuid: nil, categoryId: booking.categoryId, amountCents: half, note: "a"),
            TransactionSplitInput(uuid: nil, categoryId: nil, amountCents: booking.amountCents - half, note: "b"),
        ]
        XCTAssertNil(model.saveSplits(parts, for: booking))
        let stored = await model.splits(for: booking)
        XCTAssertEqual(stored?.count, 2)
        XCTAssertEqual(stored?.reduce(0) { $0 + $1.amountCents }, booking.amountCents)
    }

    /// #427: +59 EUR split into +200 EUR and a counter part of -141 EUR.
    func testMixedSignSplitIsValidAndRoundTrips() async throws {
        let model = AppModel(options: LaunchOptions(arguments: ["--demo-seed"], environment: [:]))
        let booking = try XCTUnwrap(model.bookings.first { $0.amountCents < 0 && !$0.isPending && $0.splitCount == 0 })
        let big = booking.amountCents * 3
        let parts = [
            TransactionSplitInput(uuid: nil, categoryId: booking.categoryId, amountCents: big, note: "a"),
            TransactionSplitInput(uuid: nil, categoryId: nil, amountCents: booking.amountCents - big, note: "b"),
        ]
        XCTAssertNil(model.saveSplits(parts, for: booking))
        let stored = await model.splits(for: booking)
        XCTAssertEqual(stored?.map(\.amountCents).sorted(), [big, booking.amountCents - big].sorted())
    }

    /// Quick picks display the share in the booking's direction.
    func testPresetTextKeepsTheOddCentInTheRemainder() {
        XCTAssertEqual(SplitMath.presetText(50, bookingCents: 8_743), Money.plain(4_371))
        XCTAssertEqual(SplitMath.presetText(50, bookingCents: -8_743), Money.plain(4_371))
        XCTAssertEqual(SplitMath.presetText(50, bookingCents: .min), Money.plain(4_611_686_018_427_387_904))
    }

    /// #1663: „Umsatz aufteilen“ › „19 %“ hands the share to the sheet; closing it drops the share.
    func testRowMenuShareReachesTheSheet() throws {
        let model = AppModel(options: LaunchOptions(arguments: ["--demo-seed"], environment: [:]))
        let booking = try XCTUnwrap(model.bookings.first { $0.amountCents < 0 && !$0.isPending && $0.splitCount == 0 })
        model.openSplit(booking, percent: 19)
        XCTAssertEqual(model.splitBooking?.id, booking.id)
        XCTAssertEqual(model.splitPresetPercent, 19)
        model.splitBooking = nil
        XCTAssertNil(model.splitPresetPercent)
        model.openSplit(booking)
        XCTAssertNil(model.splitPresetPercent)
    }

    /// #1663: plain shares of the amount (not the VAT contained in it), labelled with the number.
    func testSharesArePlainSharesOfTheAmount() {
        XCTAssertEqual(SplitMath.shares, [7, 19, 50])
        XCTAssertEqual(splitShareCents(totalCents: 8_743, numerator: 19, denominator: 100), 1_661)
        XCTAssertEqual(splitShareCents(totalCents: 8_743, numerator: 7, denominator: 100), 612)
        for percent in SplitMath.shares {
            let label = SplitMath.label(percent)
            // the sign's position follows the locale ("19 %", "19%", "%19")
            XCTAssertTrue(label.contains("\(percent)") && label.contains("%"), label)
        }
    }

    /// #1663: an unsplit booking opens with the menu share in the second part; a split one with its
    /// stored parts in the booking's direction, the share not applied, and a changed amount noticed.
    func testOpeningPutsThePresetInPartTwoAndLoadsStoredParts() {
        let fresh = SplitMath.opening(bookingCents: -8_743, stored: [], presetPercent: 19)
        XCTAssertEqual(fresh.amounts, ["", Money.plain(1_661)])
        XCTAssertFalse(fresh.storedPartsDiffer)
        XCTAssertNil(fresh.ignoredShare)
        XCTAssertEqual(SplitMath.opening(bookingCents: -8_743, stored: [], presetPercent: nil).amounts, ["", ""])

        // expense −87,43 € stored as −50,00 € and −37,43 €
        let split = SplitMath.opening(bookingCents: -8_743, stored: [-5_000, -3_743], presetPercent: 19)
        XCTAssertEqual(split.amounts, [Money.plain(5_000), Money.plain(3_743)])
        XCTAssertFalse(split.storedPartsDiffer)
        XCTAssertEqual(split.ignoredShare, SplitMath.label(19))
        // #427 counter part comes back negative in the booking's direction
        XCTAssertEqual(SplitMath.opening(bookingCents: 5_900, stored: [20_000, -14_100], presetPercent: nil).amounts,
                       [Money.plain(20_000), Money.plain(-14_100)])
        // the booking became −89,00 € after the parts were saved
        XCTAssertTrue(SplitMath.opening(bookingCents: -8_900, stored: [-5_000, -3_743], presetPercent: nil).storedPartsDiffer)
    }

    /// #1663: the share buttons fill the part typed in last, else the last part, never the rest.
    func testShareButtonsFallBackToTheLastPart() {
        XCTAssertEqual(SplitMath.pickIndex(ids: ["rest", "a", "b"], target: "a"), 1)
        XCTAssertEqual(SplitMath.pickIndex(ids: ["rest", "a", "b"], target: nil), 2)
        XCTAssertEqual(SplitMath.pickIndex(ids: ["rest", "a", "b"], target: "removed"), 2)
        XCTAssertEqual(SplitMath.pickIndex(ids: ["rest", "a", "b"], target: "rest"), 2)
        XCTAssertNil(SplitMath.pickIndex(ids: ["rest"], target: nil))
    }

    func testEditorUsesTheCoreRemainderAndSignedSaveAmounts() {
        let draft = calculateSplitDraft(bookingCents: -8_743, splitOffTexts: ["50 %"])
        XCTAssertEqual(draft.restCents.map { SplitMath.amountText($0, bookingCents: -8_743) }, Money.plain(4_372))
        XCTAssertEqual(draft.amountsToSave, [-4_372, -4_371])
        XCTAssertNil(draft.problem)
        XCTAssertFalse(draft.restIsNegative)

        let counter = calculateSplitDraft(bookingCents: -5_900, splitOffTexts: ["200"])
        XCTAssertTrue(counter.restIsNegative)
        XCTAssertEqual(counter.amountsToSave, [14_100, -20_000])
    }

    /// #3807: the split category picker filters over the full path: contiguous substring,
    /// case- and diacritic-insensitive, across every hierarchy level; never fuzzy.
    func testSplitCategoryFilterMatchesFullPathContiguous() {
        XCTAssertTrue(SplitCategoryFilter.matches(path: "Lebensmittel › Ernährung", query: ""))
        XCTAssertTrue(SplitCategoryFilter.matches(path: "Lebensmittel › Ernährung", query: "ern"))
        XCTAssertTrue(SplitCategoryFilter.matches(path: "Lebensmittel › Ernährung", query: "ERNÄHRUNG"))
        XCTAssertTrue(SplitCategoryFilter.matches(path: "Lebensmittel › Ernährung", query: "ernahrung"))
        XCTAssertTrue(SplitCategoryFilter.matches(path: "Haushalt › Energie › Strom", query: "halt › en"))
        XCTAssertTrue(SplitCategoryFilter.matches(path: "Lebensmittel › Ernährung", query: "  ern  "))
        XCTAssertFalse(SplitCategoryFilter.matches(path: "Reisen › Nebenkosten", query: "ern"))
        XCTAssertFalse(SplitCategoryFilter.matches(path: "Einzahlung › Reise › Nebenkosten", query: "ern"))
        XCTAssertFalse(SplitCategoryFilter.matches(path: "Lebensmittel › Ernährung", query: "e r n"))
    }

    /// Bookings the core lets split (#1662): not pending, no loan link made by hand, not yet split,
    /// not on a loan account.
    private func splittable(in model: AppModel) throws -> [Booking] {
        model.reloadLoansNow()
        return model.bookings.filter {
            $0.amountCents < -1_000 && !$0.isPending && model.loanLink(for: $0) == nil
                && $0.splitCount == 0 && $0.accountKind != .loan
        }
    }

    /// Splits `booking` in half: its own category and none.
    private func split(_ booking: Booking, in model: AppModel) throws -> Booking {
        let half = booking.amountCents / 2
        XCTAssertNil(model.saveSplits([
            TransactionSplitInput(uuid: nil, categoryId: booking.categoryId, amountCents: half, note: ""),
            TransactionSplitInput(uuid: nil, categoryId: nil, amountCents: booking.amountCents - half, note: ""),
        ], for: booking))
        return try XCTUnwrap(model.bookings.first { $0.id == booking.id })
    }

    /// #1662: a category for a split booking asks first and writes only once confirmed; an unsplit one gets it at once.
    func testCategoryForASplitBookingAsksBeforeTheSplitGoes() throws {
        let model = AppModel(options: LaunchOptions(arguments: ["--demo-seed"], environment: [:]))
        let vault = try XCTUnwrap(model.vault)
        let candidates = try splittable(in: model)
        XCTAssertGreaterThanOrEqual(candidates.count, 2)
        let booking = try split(candidates[0], in: model)
        XCTAssertEqual(booking.splitCount, 2)
        let plain = candidates[1]
        let target = try XCTUnwrap(model.categories.first { $0.id != booking.categoryId && $0.id != plain.categoryId }).id

        model.setCategory(target, for: [booking])
        let request = try XCTUnwrap(model.splitCategoryRequest)
        XCTAssertEqual(request.bookings.map(\.id), [booking.id])
        XCTAssertEqual(request.categoryID, target)
        XCTAssertEqual(try vault.listTransactionSplits(transactionId: booking.id).count, 2)
        XCTAssertEqual(model.bookings.first { $0.id == booking.id }?.splitCount, 2)

        model.confirmSplitCategory(request)
        XCTAssertNil(model.splitCategoryRequest)
        XCTAssertEqual(try vault.listTransactionSplits(transactionId: booking.id).count, 0)
        let row = try XCTUnwrap(model.bookings.first { $0.id == booking.id })
        XCTAssertEqual(row.splitCount, 0)
        XCTAssertEqual(row.categoryId, target)

        model.setCategory(target, for: [plain])
        XCTAssertNil(model.splitCategoryRequest)
        XCTAssertEqual(model.bookings.first { $0.id == plain.id }?.categoryId, target)
    }

    /// #1662: with one split booking among several, the question covers all of them and confirming categorises all.
    func testCategoryForSeveralBookingsAsksOnceForAll() throws {
        let model = AppModel(options: LaunchOptions(arguments: ["--demo-seed"], environment: [:]))
        let vault = try XCTUnwrap(model.vault)
        let candidates = try splittable(in: model)
        XCTAssertGreaterThanOrEqual(candidates.count, 3)
        let booking = try split(candidates[0], in: model)
        let others = candidates[1...2].compactMap { c in model.bookings.first { $0.id == c.id } }
        let all = [others[0], booking, others[1]]
        let target = try XCTUnwrap(model.categories.first { c in !all.contains { $0.categoryId == c.id } }).id

        model.setCategory(target, for: all)
        let request = try XCTUnwrap(model.splitCategoryRequest)
        XCTAssertEqual(request.bookings.map(\.id), all.map(\.id))
        XCTAssertEqual(request.splitCount, 1)
        for b in all { XCTAssertNotEqual(model.bookings.first { $0.id == b.id }?.categoryId, target) }

        model.confirmSplitCategory(request)
        XCTAssertEqual(try vault.listTransactionSplits(transactionId: booking.id).count, 0)
        for b in all { XCTAssertEqual(model.bookings.first { $0.id == b.id }?.categoryId, target) }
    }

    /// CodeRabbit #2374: a question still open when another vault takes over (a background sync
    /// adopting the own vault) goes with the old vault; its bookings are never written into the new one.
    func testOpenQuestionsGoWhenTheVaultChanges() throws {
        let model = AppModel(options: LaunchOptions(arguments: ["--demo-seed"], environment: [:]))
        let booking = try split(XCTUnwrap(splittable(in: model).first), in: model)
        let target = try XCTUnwrap(model.categories.first { $0.id != booking.categoryId }).id
        model.setCategory(target, for: [booking])
        XCTAssertNotNil(model.splitCategoryRequest)
        model.newCategoryRequest = NewCategoryRequest(parent: nil, bookings: [booking])

        let other = AppModel(options: LaunchOptions(arguments: ["--demo-seed"], environment: [:]))
        model.useVault(try XCTUnwrap(other.vault), demo: true)
        XCTAssertNil(model.splitCategoryRequest)
        XCTAssertNil(model.newCategoryRequest)
    }

    /// #1662: a 0 € split booking among the selection is left out; its note comes only after the answer.
    func testZeroSplitBookingIsLeftOutAndNotedAfterTheAnswer() throws {
        let model = AppModel(options: LaunchOptions(arguments: ["--demo-seed"], environment: [:]))
        let vault = try XCTUnwrap(model.vault)
        let candidates = try splittable(in: model)
        XCTAssertGreaterThanOrEqual(candidates.count, 3)
        let booking = try split(candidates[0], in: model)
        let plain = try XCTUnwrap(model.bookings.first { $0.id == candidates[1].id })
        // the demo vault has no 0 € booking: a copy of a third one stands in (never written)
        var zero = try XCTUnwrap(model.bookings.first { $0.id == candidates[2].id })
        let zeroCategory = zero.categoryId
        zero.amountCents = 0
        zero.splitCount = 2
        let target = try XCTUnwrap(model.categories.first { c in
            ![booking, plain, zero].contains { $0.categoryId == c.id }
        }).id

        model.setCategory(target, for: [plain, zero, booking])
        let request = try XCTUnwrap(model.splitCategoryRequest)
        XCTAssertEqual(request.bookings.map(\.id), [plain.id, booking.id])
        XCTAssertEqual(request.skippedZero, 1)
        XCTAssertEqual(request.splitCount, 1)
        XCTAssertNil(model.errorMessage)

        model.confirmSplitCategory(request)
        // the note, not a failed write
        XCTAssertEqual(model.errorMessage?.contains("0 €"), true, model.errorMessage ?? "")
        XCTAssertEqual(try vault.listTransactionSplits(transactionId: booking.id).count, 0)
        for b in [plain, booking] { XCTAssertEqual(model.bookings.first { $0.id == b.id }?.categoryId, target) }
        XCTAssertEqual(model.bookings.first { $0.id == zero.id }?.categoryId, zeroCategory)
    }

    /// #1662: „Neue Kategorie …“ for a menu's bookings: a split one the list dropped meanwhile still
    /// asks first, and cancelling leaves every booking as it was.
    func testNewCategoryAsksForASplitBookingTheListDropped() throws {
        let model = AppModel(options: LaunchOptions(arguments: ["--demo-seed"], environment: [:]))
        let vault = try XCTUnwrap(model.vault)
        let candidates = try splittable(in: model)
        let plain = try XCTUnwrap(candidates.first)
        let away = try split(XCTUnwrap(candidates.first { $0.accountId != plain.accountId }), in: model)
        model.sidebarSelection = .account(plain.accountId)
        XCTAssertNotNil(model.booking(withID: plain.id))
        XCTAssertNil(model.booking(withID: away.id))

        model.createCategory(name: "Neu aus Auswahl", parent: nil, symbol: "tag", color: "#123456",
                             assigning: [plain, away])
        let request = try XCTUnwrap(model.splitCategoryRequest)
        XCTAssertEqual(request.bookings.map(\.id), [plain.id, away.id])
        XCTAssertEqual(request.splitCount, 1)
        let target = try XCTUnwrap(request.categoryID)

        model.splitCategoryRequest = nil // cancelled
        model.sidebarSelection = .allAccounts
        XCTAssertEqual(model.bookings.first { $0.id == plain.id }?.categoryId, plain.categoryId)
        XCTAssertEqual(try vault.listTransactionSplits(transactionId: away.id).count, 2)

        model.confirmSplitCategory(request)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try vault.listTransactionSplits(transactionId: away.id).count, 0)
        for id in [plain.id, away.id] { XCTAssertEqual(model.bookings.first { $0.id == id }?.categoryId, target) }
    }

    /// #1662: pending bookings and loan payments linked by hand can't be split; a link a rule made doesn't block.
    func testSplitBlockReasonForPendingAndHandLinkedBookings() throws {
        let model = AppModel(options: LaunchOptions(arguments: ["--demo-seed"], environment: [:]))
        model.period = .all
        model.reloadLoansNow()
        let byRule = try XCTUnwrap(model.bookings.first { model.loanLink(for: $0)?.byRule == true })
        XCTAssertNil(model.splitBlockReason(for: byRule))

        // both halves non-zero, so only the hand-made link can make the core refuse
        var booking = try XCTUnwrap(model.bookings.first { $0.amountCents <= -2 && !$0.isPending && $0.splitCount == 0 && model.loanLink(for: $0) == nil })
        XCTAssertNil(model.splitBlockReason(for: booking))
        booking.isPending = true
        XCTAssertNotNil(model.splitBlockReason(for: booking))
        booking.isPending = false

        let loan = try XCTUnwrap(model.loanLink(for: byRule)).loanAccountId
        model.assignLoan(loan, to: booking)
        XCTAssertEqual(model.loanLink(for: booking)?.byRule, false)
        XCTAssertNotNil(model.splitBlockReason(for: booking))
        // the core refuses the same
        let half = booking.amountCents / 2
        XCTAssertNotNil(model.saveSplits([
            TransactionSplitInput(uuid: nil, categoryId: nil, amountCents: half, note: ""),
            TransactionSplitInput(uuid: nil, categoryId: nil, amountCents: booking.amountCents - half, note: ""),
        ], for: booking))
    }

    /// #1662: the day header adds the share shown in the row, else the whole booking.
    func testDaySumCountsTheShownShare() throws {
        let model = AppModel(options: LaunchOptions(arguments: ["--demo-seed"], environment: [:]))
        var split = try XCTUnwrap(model.bookings.first { $0.amountCents < -1_000 && !$0.isPending && $0.splitCount == 0 })
        let whole = try XCTUnwrap(model.bookings.first { $0.id != split.id })
        XCTAssertNil(split.shownCents)
        XCTAssertEqual(DayGroup(date: "2026-01-01", bookings: [split, whole]).sum, split.amountCents + whole.amountCents)
        split.shownCents = -1_000
        XCTAssertEqual(DayGroup(date: "2026-01-01", bookings: [split, whole]).sum, -1_000 + whole.amountCents)
    }

    /// #1662: under a category the row shows only the part that belongs there, and lists all parts.
    func testCategoryShowsTheSplitPartThatBelongsThere() throws {
        let model = AppModel(options: LaunchOptions(arguments: ["--demo-seed"], environment: [:]))
        model.reloadLoansNow()
        // splittable: not pending, not yet split, no loan link made by hand (#1662)
        let booking = try XCTUnwrap(model.bookings.first {
            $0.amountCents < -1_000 && $0.categoryId != nil && !$0.isPending && $0.splitCount == 0
                && model.loanLink(for: $0) == nil
        })
        let vault = try XCTUnwrap(model.vault)
        let neutral = try vault.createCategory(name: "Auslage", parentId: nil, sfSymbol: "arrow.left.arrow.right", colorHex: "#888888")
        try vault.setCategoryRole(categoryId: neutral, role: .neutral)
        model.reloadCategories()
        let half = booking.amountCents / 2
        let parts = [
            TransactionSplitInput(uuid: nil, categoryId: booking.categoryId, amountCents: half, note: "eigen"),
            TransactionSplitInput(uuid: nil, categoryId: neutral, amountCents: booking.amountCents - half, note: "ausgelegt"),
        ]
        XCTAssertNil(model.saveSplits(parts, for: booking))

        model.period = .all
        model.sidebarSelection = .category(neutral)
        let row = try XCTUnwrap(model.bookings.first { $0.id == booking.id })
        XCTAssertEqual(row.amountCents, booking.amountCents)
        XCTAssertEqual(row.shownCents, booking.amountCents - half)
        XCTAssertEqual(row.splitCount, 2)
        XCTAssertEqual(row.parts.map(\.categoryId), [booking.categoryId, neutral])
        XCTAssertEqual(row.parts.map(\.amountCents), [half, booking.amountCents - half])
        XCTAssertEqual(row.parts.map(\.note), ["eigen", "ausgelegt"])
        XCTAssertEqual(row.parts.last?.categoryName, "Auslage")
    }
}
