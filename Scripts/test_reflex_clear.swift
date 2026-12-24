import Foundation

@main
struct TestReflexClear {
    static func main() async {
        let router = LiveReflexRouter()
        var passed = 0
        var failed = 0

        func assertCase(
            _ label: String,
            input: String,
            visibleParts: [String] = [],
            hasCanvasContent: Bool = true,
            expectedKind: ReflexAction.CommandKind?,
            expectedRemainderEmpty: Bool? = nil,
            expectedRemainderContains: String? = nil
        ) async {
            await router.resetSession()
            let eval = await router.evaluate(
                in: input,
                includeTrailingClause: true,
                visiblePartNames: visibleParts,
                hasCanvasContent: hasCanvasContent
            )
            let actualKind = eval.matchedActions.first?.commandKind
            var ok = (actualKind == expectedKind)
            if let expectedRemainderEmpty {
                ok = ok && (eval.unhandledRemainder.isEmpty == expectedRemainderEmpty)
            }
            if let needle = expectedRemainderContains {
                ok = ok && eval.unhandledRemainder.lowercased().contains(needle.lowercased())
            }

            if ok {
                passed += 1
                print("[PASS] \(label) -> kind=\(String(describing: actualKind)) remainder=\"\(eval.unhandledRemainder)\"")
            } else {
                failed += 1
                print("[FAIL] \(label)")
                print("       input:     \"\(input)\"")
                print("       expected:  kind=\(String(describing: expectedKind))")
                print("       actual:    kind=\(String(describing: actualKind)) remainder=\"\(eval.unhandledRemainder)\"")
            }
        }

        await assertCase(
            "Okay, clear the canvas.",
            input: "Okay, clear the canvas.",
            expectedKind: .canvasClear,
            expectedRemainderEmpty: true
        )
        await assertCase(
            "You didn't clear it, clear the drawing.",
            input: "You didn't clear it, clear the drawing.",
            expectedKind: .canvasClear,
            expectedRemainderEmpty: true
        )
        await assertCase(
            "Nope, you didn't clear yet. Cleared the drawing from my screen.",
            input: "Nope, you didn't clear yet. Cleared the drawing from my screen.",
            expectedKind: .canvasClear,
            expectedRemainderEmpty: true
        )
        await assertCase(
            "Remove the circle from my screen. (no Circle part)",
            input: "Remove the circle from my screen.",
            visibleParts: ["Frame", "Front Wheel"],
            expectedKind: .canvasClear,
            expectedRemainderEmpty: true
        )
        await assertCase(
            "Remove the circle from my screen. (with Circle part)",
            input: "Remove the circle from my screen.",
            visibleParts: ["Circle", "Label"],
            expectedKind: .canvasRemovePart(partName: "Circle"),
            expectedRemainderEmpty: true
        )
        await assertCase(
            "Compound clear + draw basketball",
            input: "All right, can you clear the canvas and instead draw a basketball?",
            expectedKind: .canvasClear,
            expectedRemainderEmpty: false,
            expectedRemainderContains: "draw a basketball"
        )

        print("\nSummary: \(passed) passed, \(failed) failed")
        if failed > 0 { exit(1) }
    }
}
