import AppKit
import XCTest

final class D18TranscriptUITests: XCTestCase {
    @MainActor
    func testCopyDialogueFromLegacyHistory() throws {
        continueAfterFailure = false
        let id = UUID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("GolosokUITest-\(id)")
        let audio = root.appendingPathComponent("Audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        let app = XCUIApplication()
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: root)
        }
        let history = """
        [{"id":"\(id.uuidString)","date":"18.12.2026, 10:30","text":"Проверочный диалог. Ответ.","duration":"2 с"}]
        """
        let timings = """
        {"schemaVersion":2,"duration":2,"speakerNames":{"1":"Анна"},"words":[
          {"text":"Проверочный","start":0,"end":0.3,"speaker":1},
          {"text":"диалог.","start":0.3,"end":0.8,"speaker":1},
          {"text":"Ответ.","start":1.2,"end":1.6,"speaker":2}
        ]}
        """
        try Data(history.utf8).write(to: root.appendingPathComponent("history.json"))
        try Data(timings.utf8).write(to: audio.appendingPathComponent("\(id.uuidString).segments.json"))
        app.launchEnvironment["GOLOSOK_UI_TEST_LIBRARY"] = root.path
        app.launchArguments += ["-AppleLanguages", "(ru)"]
        app.launch()

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10), app.debugDescription)
        let card = window.descendants(matching: .any).matching(identifier: "library.note.\(id.uuidString)").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 5), window.debugDescription)
        card.click()

        let options = app.descendants(matching: .any).matching(identifier: "transcript.copy.options").firstMatch
        XCTAssertTrue(options.waitForExistence(timeout: 5), window.debugDescription)
        options.click()
        let copy = options.menuItems.firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 5), window.debugDescription)
        copy.click()

        let expected = ["Анна: Проверочный диалог.\nУчастник 2: Ответ.", "Анна: Проверочный диалог.\nSpeaker 2: Ответ."]
        let clipboard = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            expected.contains(NSPasteboard.general.string(forType: .string) ?? "")
        }, object: nil)
        wait(for: [clipboard], timeout: 5)
    }
}
