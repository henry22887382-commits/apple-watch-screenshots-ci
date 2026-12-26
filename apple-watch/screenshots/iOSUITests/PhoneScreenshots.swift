import XCTest

/// Drives the unmodified app against the stand-in server. P0012 is a made-up label.
final class PhoneScreenshots: XCTestCase {
    func testScreens() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-participant.label", "P0012",
                               "-AppleLanguages", "(zh-Hant-TW)", "-AppleLocale", "zh_TW"]
        app.launch()

        // If the HealthKit sheet appears on launch, answer it before tapping pairing.
        sleep(2)
        if healthSheet(app) {
            for _ in 0..<10 where healthSheet(app) {
                answerHealthSheet(app)
            }
        }

        let getCode = app.buttons["取得配對碼"]
        XCTAssertTrue(getCode.waitForExistence(timeout: 30), app.debugDescription)
        getCode.tap()
        XCTAssertTrue(app.staticTexts["請工作人員在伺服器輸入這組配對碼："].waitForExistence(timeout: 20), app.debugDescription)
        sleep(2)
        save("iphone-1-pairing-code")

        let done = app.staticTexts["同步完成"]
        var tappedManualSync = false
        var lastHealthPromptRound = -8
        for round in 0..<60 {
            if healthSheet(app) {
                answerHealthSheet(app)
                sleep(1)
                continue
            }
            let allowHealth = app.buttons["允許讀取健康資料"]
            if app.staticTexts["已配對"].exists && done.exists && !allowHealth.exists && !healthSheet(app) {
                break
            }
            if app.staticTexts["已配對"].exists && !tappedManualSync {
                let syncBtn = app.buttons["立即同步"]
                if syncBtn.exists && syncBtn.isHittable {
                    syncBtn.tap()
                    tappedManualSync = true
                }
            } else if app.staticTexts["已配對"].exists && allowHealth.exists && allowHealth.isHittable && (round - lastHealthPromptRound >= 8) {
                print("PHONE_SHEET tapping 允許讀取健康資料 (round \(round))")
                allowHealth.tap()
                lastHealthPromptRound = round
                sleep(2)
                continue
            }
            sleep(1)
        }
        sleep(2)
        save("iphone-2-paired-synced")
        let labels = app.debugDescription.split(separator: "\n").filter { $0.contains("StaticText") || $0.contains("Button") }
        print("PHONE_TEXTS \(labels.compactMap { $0.components(separatedBy: "label: ").last })")
        XCTAssertTrue(app.staticTexts["已配對"].exists, app.debugDescription)
        XCTAssertTrue(done.exists, app.debugDescription)
        XCTAssertFalse(app.buttons["允許讀取健康資料"].exists, app.debugDescription)
    }

    private func healthSheet(_ app: XCUIApplication) -> Bool {
        allowButton(app).exists || allCategoryButton(app).exists
    }

    private func allowButton(_ app: XCUIApplication) -> XCUIElement {
        let pred = NSPredicate(format: "identifier == 'UIA.Health.Allow.Button' OR label IN {'Allow', '允許', 'Continue', '繼續', 'Next', '下一步', 'Done', '完成'}")
        let button = app.buttons.matching(pred).firstMatch
        if button.exists { return button }
        return app.staticTexts.matching(pred).firstMatch
    }

    private func allCategoryButton(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'UIA.Health.AuthSheet.AllCategoryButton' OR label CONTAINS '選取全部' OR label IN {'Turn On All', '全部開啟', '開啟全部', '打開所有類別'}")).firstMatch
    }

    private func answerHealthSheet(_ app: XCUIApplication) {
        let all = allCategoryButton(app)
        if all.exists {
            let anySwitchOff = app.switches.allElementsBoundByIndex.contains { ($0.value as? String) == "0" }
            let label = all.label
            let looksUnselected = label.contains("選取全部") || label.contains("開啟") || label.contains("打開") || label == "Turn On All"
            if anySwitchOff || looksUnselected {
                print("PHONE_SHEET tapping AllCategoryButton: \(label)")
                all.tap()
                sleep(1)
            }
        }

        let allow = allowButton(app)
        guard allow.exists else { return }

        // On iOS 26/27, the Allow/Continue element can sit below the fold inside a Table.
        for _ in 0..<4 {
            if allow.isHittable { break }
            if app.tables.firstMatch.exists {
                app.tables.firstMatch.swipeUp()
            } else {
                app.swipeUp()
            }
            sleep(1)
        }

        if !allow.isEnabled && !all.exists {
            print("PHONE_SHEET page 2 date range tap")
            // Second page: choose the first range, "past 30 days and future data".
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.53)).tap()
            sleep(1)
        }

        if allow.exists && allow.isHittable {
            print("PHONE_SHEET tapping Allow (label=\(allow.label), enabled=\(allow.isEnabled))")
            allow.tap()
            sleep(2)
        }
    }

    private func save(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot(), quality: .original)
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
