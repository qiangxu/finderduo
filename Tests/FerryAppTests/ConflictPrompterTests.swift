import FerryKit
import Testing
@testable import FerryApp

@MainActor
@Suite struct ConflictPrompterTests {
    @Test func applyToAllReusesChoiceWithoutPrompting() async {
        let p = ConflictPrompter()
        // "全部替换": the choice is remembered for the whole batch.
        p.resolve(.replace, applyToAll: true)
        #expect(await p.ask("/a") == .replace)
        #expect(await p.ask("/b") == .replace)
        #expect(p.pendingPath == nil)  // never surfaced a dialog
    }

    @Test func beginBatchClearsAppliedChoice() async {
        let p = ConflictPrompter()
        p.resolve(.skip, applyToAll: true)
        #expect(await p.ask("/a") == .skip)

        // A new transfer starts: the previous batch choice must not leak into it.
        p.beginBatch()
        let asking = Task { await p.ask("/b") }
        while p.pendingPath == nil { await Task.yield() }
        #expect(p.pendingPath == "/b")  // suspended for a fresh decision
        p.resolve(.keepBoth)
        #expect(await asking.value == .keepBoth)
    }
}
