import Foundation
import Testing

@testable import Connors

@Test func appGrantExpiresAfterInactivity() {
    let now = Date()
    let grant = AppGrant(
        clientID: "client", clientName: "Test Client", bundleID: "com.example.app",
        appName: "Example", grantedAt: now.addingTimeInterval(-7200),
        lastUsedAt: now.addingTimeInterval(-3600))

    #expect(grant.isExpired(at: now, timeout: .oneHour))
    #expect(!grant.isExpired(at: now.addingTimeInterval(-1), timeout: .oneHour))
    #expect(!grant.isExpired(at: now, timeout: .fourHours))
    #expect(!grant.isExpired(at: now.addingTimeInterval(86_400 * 365), timeout: .unlimited))

    var used = grant
    used.lastUsedAt = now
    #expect(!used.isExpired(at: now, timeout: .oneHour))
}

@Test func appAccessTimeoutCoversFiveMinutesTo24HoursAndUnlimited() {
    let durations = AppAccessTimeout.allCases.compactMap(\.duration)
    #expect(durations.min() == TimeInterval(5 * 60))
    #expect(durations.max() == TimeInterval(24 * 60 * 60))
    #expect(AppAccessTimeout.unlimited.duration == nil)
    #expect(AppAccessTimeout.defaultValue == .oneHour)
    #expect(AppAccessTimeout(rawValue: AppAccessTimeout.defaultValue.rawValue) == .oneHour)
}
