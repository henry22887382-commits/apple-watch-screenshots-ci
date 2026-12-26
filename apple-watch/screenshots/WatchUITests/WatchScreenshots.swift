import XCTest

/// Drives the pre-installed, pre-launched standalone watch app.
/// Avoids calling XCUIApplication.launch() so xcodebuild does not hang waiting for simulator quiescence.
final class WatchScreenshots: XCTestCase {
    private static let bundleId = "org.example.physio.watch"

    func testPairingCode() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: Self.bundleId)
        sleep(3)
        if app.state != .runningForeground {
            app.activate()
            sleep(2)
        }
        let getCode = app.buttons["取得配對碼"]
        XCTAssertTrue(getCode.waitForExistence(timeout: 20), app.debugDescription)
        sleep(1)
        getCode.tap()

        let renew = app.buttons["重新取得配對碼"]
        XCTAssertTrue(renew.waitForExistence(timeout: 20), app.debugDescription)
        sleep(2)
        save("watch-1-pairing-code")
        print("WATCH_TEXTS_PAIRING \(app.staticTexts.allElementsBoundByIndex.map(\.label))")
    }

    func testPairedReady() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: Self.bundleId)

        sleep(3)
        answerHealthSheet(app)
        if app.state != .runningForeground {
            app.activate()
            sleep(2)
            answerHealthSheet(app)
        }

        let start = app.buttons["開始紀錄"]
        XCTAssertTrue(start.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(start.isHittable, app.debugDescription)
        sleep(3)
        XCTAssertFalse(hasHealthAlert(XCUIApplication(bundleIdentifier: "com.apple.Carousel")), "HealthKit sheet still covering watch screen")
        save("watch-2-paired-ready")
        print("WATCH_TEXTS_READY \(app.staticTexts.allElementsBoundByIndex.map(\.label))")
    }

    /// The permission sheet belongs to a system process (Carousel on watchOS 26/27), not the app's own element tree.
    private static let hosts = ["com.apple.Carousel", "com.apple.HealthPrivacyService",
                                "com.apple.Health.HealthPrivacyService", "com.apple.NanoHealthPrivacyService"]
    private var step = 0

    private func hasHealthAlert(_ host: XCUIApplication) -> Bool {
        if host.alerts.firstMatch.exists { return true }
        let nav = host.navigationBars.matching(NSPredicate(
            format: "identifier IN {'NanoHealthPrivacyAlertBundle.InitialView', '讀取權限', 'Read Access'}")).firstMatch
        return nav.exists
    }

    private func findActionElement(_ host: XCUIApplication, matching pred: NSPredicate) -> XCUIElement? {
        let candidates = [
            host.buttons.matching(pred).firstMatch,
            host.cells.matching(pred).firstMatch,
            host.staticTexts.matching(pred).firstMatch
        ]
        if let hittable = candidates.first(where: { $0.exists && $0.isHittable }) {
            return hittable
        }
        return candidates.first(where: { $0.exists })
    }

    private func answerHealthSheet(_ app: XCUIApplication) {
        let actionPred = NSPredicate(format: "label IN {'Allow', '允許', 'Continue', '繼續', 'Next', '下一步', 'Done', '完成'}")
        let rangePred = NSPredicate(format: "label IN {'過去30天及未來資料', '所有記錄的資料和未來資料', 'Past 30 Days and Future Data', 'All Recorded and Future Data'}")
        let reviewPred = NSPredicate(format: "identifier == 'UIA.Health.WatchAuthSheet.ReviewButton' OR label IN {'Review', '檢視', '檢閱', '查看'}")
        var pickedRange = false

        for round in 0..<18 {
            var activeHost: XCUIApplication?
            for id in Self.hosts {
                let host = XCUIApplication(bundleIdentifier: id)
                if host.state == .runningForeground && hasHealthAlert(host) {
                    activeHost = host
                    break
                }
            }
            guard let host = activeHost else { return }

            step += 1
            if round < 6 {
                save("step-\(step)")
                print("WATCH_TREE \(step) \(host.debugDescription.replacingOccurrences(of: "\n", with: " | ").suffix(2500))")
            }

            // Page 1: initial prompt with "檢視" (Review) button.
            let review = host.buttons.matching(reviewPred).firstMatch
            if review.exists && review.isHittable {
                print("WATCH_STATE tapping review button")
                review.tap()
                sleep(2)
                continue
            }

            // Page 2: toggle "所有下方的要求資料" (all requested data) on if currently off.
            let allCell = host.cells["UIA.Health.WatchAuthSheet.SwitchCellALL_REQUESTED_DATA"]
            if allCell.exists && (allCell.value as? String) == "0" {
                print("WATCH_STATE tapping SwitchCellALL_REQUESTED_DATA")
                allCell.tap()
                sleep(1)
            } else {
                let sw = host.switches.firstMatch
                if sw.exists && (sw.value as? String) == "0" {
                    print("WATCH_STATE tapping first switch")
                    sw.tap()
                    sleep(1)
                }
            }

            // Page 3: pick a date range option before tapping "完成" (which stays disabled until one is chosen).
            if !pickedRange, let rangeOption = findActionElement(host, matching: rangePred), rangeOption.isHittable {
                print("WATCH_STATE tapping date range option: \(rangeOption.label)")
                rangeOption.tap()
                pickedRange = true
                sleep(1)
                continue
            }

            // Action button ("允許" / "繼續" / "Allow" / "完成") sits below the fold in a lazy CollectionView and may be a Cell or StaticText on watchOS 27.
            if let action = findActionElement(host, matching: actionPred), action.isHittable {
                print("WATCH_STATE tapping action element: \(action.label) (type=\(action.elementType.rawValue))")
                action.tap()
                sleep(2)
                continue
            }

            let scrollable: XCUIElement
            if host.collectionViews.firstMatch.exists {
                scrollable = host.collectionViews.firstMatch
            } else if host.scrollViews.firstMatch.exists {
                scrollable = host.scrollViews.firstMatch
            } else {
                scrollable = host
            }
            print("WATCH_STATE scrolling health sheet down (round \(round))")
            scrollable.swipeUp()
            sleep(1)
        }
    }

    private func save(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot(), quality: .original)
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
