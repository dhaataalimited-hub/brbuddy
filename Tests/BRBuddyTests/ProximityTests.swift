@testable import BRBuddyCore
import Foundation
import Testing

struct ProximityTrackerTests {
    let t0 = Date(timeIntervalSince1970: 1_000)
    func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }

    @Test func becomesNearThenAwayAfterStayingWeak() {
        var tracker = ProximityTracker(range: .room)  // threshold -74
        #expect(tracker.add(rssi: -50, at: at(0)) == .near)
        // Walks away: weak readings every 2 s.
        for s in stride(from: 2.0, through: 10, by: 2) { tracker.add(rssi: -88, at: at(s)) }
        #expect(tracker.state == .near)  // weak, but not for 10 s yet (median only turned weak at ~6 s)
        var left: ProximityTracker.State?
        for s in stride(from: 12.0, through: 20, by: 2) { left = tracker.add(rssi: -88, at: at(s)) ?? left }
        #expect(left == .away && tracker.state == .away)
    }

    @Test func ignoresBriefDipsAndBadReadings() {
        var tracker = ProximityTracker(range: .room)
        tracker.add(rssi: -50, at: at(0))
        tracker.add(rssi: -95, at: at(2))  // one bad reading: the median stays strong
        tracker.add(rssi: -52, at: at(4))
        tracker.add(rssi: 127, at: at(5))  // "unavailable"
        for s in stride(from: 6.0, through: 30, by: 2) { tracker.add(rssi: -55, at: at(s)) }
        #expect(tracker.state == .near)
    }

    @Test func goesAwayWhenSilentAndComesBackOnlyWhenClearlyStronger() {
        var tracker = ProximityTracker(range: .room)
        tracker.add(rssi: -60, at: at(0))
        #expect(tracker.tick(now: at(59)) == nil)
        #expect(tracker.tick(now: at(60)) == .away)
        // Back at the edge of range: not enough (needs -74 + 6 = -68).
        tracker.add(rssi: -72, at: at(70))
        #expect(tracker.state == .away)
        #expect(tracker.add(rssi: -60, at: at(80)) == .near)
    }

    @Test func sleepingIsNotLeaving() {
        // Seen in 0.1.7-test logs: on waking, the first tick saw minutes without a reading and called the phone away.
        var tracker = ProximityTracker(range: .room)
        tracker.add(rssi: -50, at: at(0))
        for s in stride(from: 1.0, through: 5, by: 1) { #expect(tracker.tick(now: at(s)) == nil) }
        // The Mac sleeps for 20 minutes: no ticks, no readings. Waking isn't leaving.
        #expect(tracker.tick(now: at(1205)) == nil)
        #expect(tracker.state == .near)
        // Bluetooth is back within the minute and the phone is still there.
        for s in stride(from: 1206.0, through: 1230, by: 1) { #expect(tracker.tick(now: at(s)) == nil) }
        tracker.add(rssi: -52, at: at(1231))
        #expect(tracker.state == .near)
    }

    @Test func aPhoneThatReallyLeftWhileAsleepIsAwayAMinuteAfterWaking() {
        var tracker = ProximityTracker(range: .room)
        tracker.add(rssi: -50, at: at(0))
        tracker.tick(now: at(1))
        tracker.tick(now: at(1201))  // wakes; restarts the silence clock
        var left: ProximityTracker.State?
        for s in stride(from: 1202.0, through: 1259, by: 1) { left = tracker.tick(now: at(s)) ?? left }
        #expect(left == nil)
        #expect(tracker.tick(now: at(1261)) == .away)
    }

    @Test func noHearingWhileBluetoothIsOffDoesNotCount() {
        var tracker = ProximityTracker(range: .room)
        tracker.add(rssi: -50, at: at(0))
        // Bluetooth off for 5 minutes: the monitor resumes the tracker each second instead of ticking.
        for s in stride(from: 1.0, through: 300, by: 1) { tracker.resumeAfterGap(at: at(s)) }
        #expect(tracker.state == .near)
        #expect(tracker.tick(now: at(301)) == nil)
        #expect(tracker.tick(now: at(302)) == nil)
    }

    @Test func aFreshTrackerResumingStaysUnknown() {
        var tracker = ProximityTracker(range: .room)
        tracker.resumeAfterGap(at: at(0))
        #expect(tracker.state == .unknown)
        #expect(tracker.tick(now: at(100)) == nil)
    }

    @Test func rangesAreOrderedAndResetForgets() {
        #expect(ProximityTracker.Range.near.threshold > ProximityTracker.Range.room.threshold)
        #expect(ProximityTracker.Range.room.threshold > ProximityTracker.Range.far.threshold)
        var tracker = ProximityTracker(range: .near)
        tracker.add(rssi: -40, at: at(0))
        tracker.reset()
        #expect(tracker.state == .unknown && tracker.smoothed == nil)
        #expect(tracker.tick(now: at(500)) == nil)  // no device heard since reset: stays unknown
    }

    @Test func settingsRoundTrip() throws {
        let store = try #require(UserDefaults(suiteName: "brbuddy.tests.\(UUID().uuidString)"))
        #expect(ProximitySettings.load(from: store) == ProximitySettings())
        #expect(!ProximitySettings().isActive)
        var s = ProximitySettings()
        s.enabled = true; s.deviceID = "ABC"; s.deviceName = "Phone"; s.range = .near; s.action = .lockMac
        s.save(to: store)
        #expect(ProximitySettings.load(from: store) == s)
        #expect(s.isActive)
    }
}

struct AppleDeviceInfoTests {
    @Test func readsContinuityMessageTypes() {
        // Apple company ID, then Nearby Info (0x10, 5 bytes) and Handoff (0x0C, 2 bytes).
        let phone = Data([0x4C, 0x00, 0x10, 0x05, 1, 2, 3, 4, 5, 0x0C, 0x02, 9, 9])
        #expect(AppleDeviceInfo.messageTypes(manufacturerData: phone) == [0x10, 0x0C])
        #expect(AppleDeviceInfo.isPersonalDevice(manufacturerData: phone))
    }

    @Test func skipsAccessoriesAndOtherMakers() {
        let airpods = Data([0x4C, 0x00, 0x07, 0x03, 1, 2, 3])
        let airtag = Data([0x4C, 0x00, 0x12, 0x02, 0, 0])
        let other = Data([0x06, 0x00, 0x10, 0x01, 0])
        #expect(!AppleDeviceInfo.isPersonalDevice(manufacturerData: airpods))
        #expect(!AppleDeviceInfo.isPersonalDevice(manufacturerData: airtag))
        #expect(!AppleDeviceInfo.isPersonalDevice(manufacturerData: other))
        #expect(AppleDeviceInfo.messageTypes(manufacturerData: Data([0x4C])) == nil)
        // A length running past the end stops cleanly.
        #expect(AppleDeviceInfo.messageTypes(manufacturerData: Data([0x4C, 0x00, 0x10, 0xFF, 1])) == [0x10])
    }

    @Test func classifiesModelNumbers() {
        #expect(AppleDeviceInfo.kind(model: "iPhone15,2") == .iPhone)
        #expect(AppleDeviceInfo.kind(model: "Watch6,1") == .watch)
        #expect(AppleDeviceInfo.kind(model: "MacBookPro18,3") == .mac)
        #expect(AppleDeviceInfo.kind(model: "iPad13,1") == .iPad)
        #expect(AppleDeviceInfo.kind(model: "AppleTV14,1") == .other)
        #expect(AppleDeviceInfo.Kind.iPhone.isCarried && !AppleDeviceInfo.Kind.mac.isCarried)
    }
}

struct WalkAwayTestTests {
    @Test func ticksOffCloseAwayAndBackInOrder() {
        var test = WalkAwayTest()
        test.observe(smoothed: -70, state: .near)
        #expect(!test.sawClose && !test.sawAway)
        test.observe(smoothed: -42, state: .near)
        #expect(test.sawClose)
        test.observe(smoothed: -50, state: .near)
        #expect(!test.sawBack)  // being near before going away doesn't count as coming back
        test.observe(smoothed: -90, state: .away)
        #expect(test.sawAway && !test.isComplete)
        test.observe(smoothed: -60, state: .near)
        #expect(test.sawBack && test.isComplete)
    }

    @Test func noReadingsMeansNothingTicks() {
        var test = WalkAwayTest()
        test.observe(smoothed: nil, state: .unknown)
        #expect(test == WalkAwayTest())
    }
}


struct WalkAwayPairingTests {
    @Test func onlyAPairedPhoneWithItsOwnNameCounts() {
        let paired: Set<String> = ["...:::iPhone:::...", "iPhone"]
        #expect(WalkAwayPairing.status(name: "...:::iPhone:::...", pairedNames: paired) == .paired)
        #expect(WalkAwayPairing.status(name: "Sam's iPhone", pairedNames: paired) == .notPaired)
        #expect(WalkAwayPairing.status(name: nil, pairedNames: paired) == .notPaired)
        // Paired but named "iPhone": strangers' unpaired iPhones report the same name.
        #expect(WalkAwayPairing.status(name: "iPhone", pairedNames: paired) == .genericName)
        #expect(WalkAwayPairing.status(name: "iPhone", pairedNames: []) == .notPaired)
    }

    @Test func readsTheNameBackFromASavedTitle() {
        #expect(WalkAwayPairing.baseName(ofTitle: "...:::iPhone:::... · 2EDA") == "...:::iPhone:::...")
        #expect(WalkAwayPairing.baseName(ofTitle: "Andy · Work iPhone · 2EDA") == "Andy · Work iPhone")
        #expect(WalkAwayPairing.baseName(ofTitle: "iPhone") == "iPhone")
    }
}
