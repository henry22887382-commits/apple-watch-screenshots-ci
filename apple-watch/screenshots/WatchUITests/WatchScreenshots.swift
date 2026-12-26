import XCTest

/// Drives the unmodified watch app. The status that normally comes from the iPhone is given as a launch argument,
/// which UserDefaults reads in place of the last status the app saved.
/// Note: watchOS Simulator does not provide CoreMotion hardware (CMMotionManager.isAccelerometerAvailable == false),
/// so we capture the paired-ready and unpaired screens without modifying shipped app code.
final class WatchScreenshots: XCTestCase {
    func testScreens() {
        continueAfterFailure = false
        let now = Date()
        let pairedStatus = """
        {"paired":true,"participantLabel":"P0012","pendingChunks":0,"lastMessage":"同步完成",\
        "lastStoredAt":\(now.timeIntervalSinceReferenceDate),"pairedAtSec":\(Int(now.timeIntervalSince1970) - 600)}
        """
        let pairedHex = Data(pairedStatus.utf8).map { String(format: "%02x", $0) }.joined()
        let app = XCUIApplication()
        app.launchArguments = ["-companion.status", "<\(pairedHex)>", "-AppleLanguages", "(zh-Hant-TW)", "-AppleLocale", "zh_TW"]
        app.launch()

        sleep(5)
        answerHealthSheet(app)
        let start = app.buttons["開始紀錄"]
        XCTAssertTrue(start.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(start.isHittable, app.debugDescription)
        sleep(2)
        save("watch-1-paired-ready")
        print("WATCH_TEXTS_READY \(app.staticTexts.allElementsBoundByIndex.map(\.label))")

        // Second clean watch screenshot: unpaired state waiting for iPhone pairing.
        app.terminate()
        let unpairedStatus = """
        {"paired":false,"participantLabel":"P0012","pendingChunks":0,"lastMessage":"請先在手機完成配對",\
        "lastStoredAt":\(now.timeIntervalSinceReferenceDate)}
        """
        let unpairedHex = Data(unpairedStatus.utf8).map { String(format: "%02x", $0) }.joined()
        app.launchArguments = ["-companion.status", "<\(unpairedHex)>", "-AppleLanguages", "(zh-Hant-TW)", "-AppleLocale", "zh_TW"]
        app.launch()

        sleep(3)
        answerHealthSheet(app)
        XCTAssertTrue(app.staticTexts["尚未配對，請看手機"].waitForExistence(timeout: 15), app.debugDescription)
        sleep(2)
        save("watch-2-unpaired")
        print("WATCH_TEXTS_UNPAIRED \(app.staticTexts.allElementsBoundByIndex.map(\.label))")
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
        let reviewPred = NSPredicate(format: "identifier == 'UIA.Health.WatchAuthSheet.ReviewButton' OR label IN {'Review', '檢視', '檢閱', '查看'}")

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
