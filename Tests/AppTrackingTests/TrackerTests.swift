import XCTest
@testable import AppTracking

@MainActor
final class TrackerTests: XCTestCase {
    private func makeTracker() -> Tracker {
        let suite = "AppTrackingTests.\(UUID().uuidString)"
        let dir = FileManager.default.temporaryDirectory.appending(path: suite)
        return Tracker(defaults: UserDefaults(suiteName: suite)!, directory: dir)
    }

    func testEventNames() {
        XCTAssertTrue(Tracker.validName("play_added"))
        XCTAssertTrue(Tracker.validName("screen_ready"))
        XCTAssertFalse(Tracker.validName("Play Added"))
        XCTAssertFalse(Tracker.validName("1play"))
        XCTAssertFalse(Tracker.validName(String(repeating: "a", count: 49)))
    }

    func testInstallIDIsStableUntilReset() {
        let t = makeTracker()
        let first = t.installID
        XCTAssertEqual(first, t.installID)
        t.resetInstallID()
        XCTAssertNotEqual(first, t.installID)
    }

    func testBodyCarriesNoPersonalFields() throws {
        let e = Tracker.Event(name: "tab_open", screen: "home", value: 12, props: ["kind": "pull"], at: Date())
        let data = try Tracker.body([e], install: UUID(), appVersion: "1.0", os: "iOS 17.0")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["install", "app_version", "os", "events"])
        let events = try XCTUnwrap(json["events"] as? [[String: Any]])
        XCTAssertEqual(events.first?["name"] as? String, "tab_open")
        XCTAssertEqual(events.first?["screen"] as? String, "home")
    }

    func testOffUntilTurnedOn() {
        let t = makeTracker()
        XCTAssertFalse(t.isEnabled)
        t.isEnabled = true
        XCTAssertTrue(t.isEnabled)
    }

    func testTurningOffStopsTracking() {
        let t = makeTracker()
        t.isEnabled = false
        t.track("tab_open")
        XCTAssertFalse(t.isEnabled)
    }
}
