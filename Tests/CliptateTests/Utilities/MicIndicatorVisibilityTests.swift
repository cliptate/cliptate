import Foundation
import Testing

@testable import Cliptate

@Suite("Dictation indicator visibility")
@MainActor
struct MicIndicatorVisibilityTests {
  @Test("A failed dictation indicator disappears after one second without an extra dismissal delay")
  func warningExpiresAfterOneSecond() {
    let scheduler = FakeOverlayScheduler()
    let overlay = MicIndicatorOverlay(
      configuration: AppConfiguration(),
      scheduleAfter: scheduler.schedule
    )
    defer { overlay.stopTracking() }
    overlay.showInputWarning("No text recognized")
    #expect(overlay.testPanelIsVisible)
    #expect(scheduler.scheduledDelays == [1.0])
    scheduler.advance(by: 0.99)
    #expect(overlay.testPanelIsVisible)
    #expect(overlay.testIsActive)
    scheduler.advance(by: 0.01)
    #expect(!overlay.testPanelIsVisible)
    #expect(!overlay.testIsActive)
    #expect(overlay.testInputWarning == nil)
    #expect(scheduler.scheduledDelays == [1.0])
  }

  @Test("Repeated error notifications do not extend the one-second display limit")
  func repeatedWarningKeepsOriginalDeadline() {
    let scheduler = FakeOverlayScheduler()
    let overlay = MicIndicatorOverlay(
      configuration: AppConfiguration(),
      scheduleAfter: scheduler.schedule
    )
    defer { overlay.stopTracking() }
    overlay.showInputWarning("No text recognized")
    scheduler.advance(by: 0.4)
    #expect(overlay.testPanelIsVisible)
    #expect(overlay.testIsActive)
    overlay.showInputWarning("No text recognized")
    #expect(scheduler.scheduledDelays == [1.0])
    scheduler.advance(by: 0.59)
    #expect(overlay.testPanelIsVisible)
    #expect(overlay.testIsActive)
    scheduler.advance(by: 0.01)
    #expect(!overlay.testPanelIsVisible)
    #expect(!overlay.testIsActive)
  }

  @Test("The one-second error timeout cannot dismiss a newer dictation")
  func warningTimeoutPreservesNextSession() {
    let scheduler = FakeOverlayScheduler()
    let overlay = MicIndicatorOverlay(
      configuration: AppConfiguration(),
      scheduleAfter: scheduler.schedule
    )
    defer { overlay.stopTracking() }
    overlay.showInputWarning("No text recognized")
    overlay.startTracking()
    scheduler.advance(by: 1.0)
    #expect(overlay.testPanelIsVisible)
    #expect(overlay.testIsActive)
    #expect(overlay.testOverlayStatus == .listening)
  }

  @Test("Legacy disabled settings cannot leave the indicator hidden after removing the switch")
  func legacyDisabledSettings() throws {
    let config = AppConfiguration()
    config.micIndicatorStyle = .graphite
    let snapshotData = try withLegacyDisabledSetting(
      JSONEncoder().encode(config.makeSnapshot()))
    let restored = AppConfiguration()
    restored.applySnapshot(try JSONDecoder().decode(
      AppConfiguration.Snapshot.self, from: snapshotData))
    let snapshotOverlay = MicIndicatorOverlay(configuration: restored)
    defer { snapshotOverlay.stopTracking() }
    snapshotOverlay.startTracking()
    #expect(snapshotOverlay.testPanelIsVisible)
    #expect(restored.micIndicatorStyle == .graphite)
    snapshotOverlay.stopTracking()

    let payloadData = try withLegacyDisabledSetting(
      JSONEncoder().encode(ConfigPresetStore.shared.payload(from: config)))
    ConfigPresetStore.shared.applyPayload(
      try JSONDecoder().decode(ConfigPreset.Payload.self, from: payloadData), to: restored)
    let presetOverlay = MicIndicatorOverlay(configuration: restored)
    defer { presetOverlay.stopTracking() }
    presetOverlay.startTracking()
    #expect(presetOverlay.testPanelIsVisible)
    #expect(restored.micIndicatorStyle == .graphite)
  }

  private func withLegacyDisabledSetting(_ data: Data) throws -> Data {
    var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    object["micIndicatorEnabled"] = false
    return try JSONSerialization.data(withJSONObject: object)
  }
}

@MainActor
private final class FakeOverlayScheduler {
  private struct Entry {
    let sequence: Int
    let deadline: TimeInterval
    let action: @MainActor @Sendable () -> Void
  }

  private var now: TimeInterval = 0
  private var nextSequence = 0
  private var pending: [Entry] = []
  private(set) var scheduledDelays: [TimeInterval] = []

  var schedule: MicIndicatorOverlay.DelayScheduler {
    { [weak self] delay, action in
      self?.enqueue(delay: delay, action: action)
    }
  }

  private func enqueue(delay: TimeInterval, action: @escaping @MainActor @Sendable () -> Void) {
    scheduledDelays.append(delay)
    nextSequence += 1
    pending.append(Entry(sequence: nextSequence, deadline: now + delay, action: action))
  }

  func advance(by seconds: TimeInterval) {
    now += seconds
    while true {
      let due = pending
        .enumerated()
        .filter { $0.element.deadline <= now + 1e-9 }
        .min { lhs, rhs in
          if lhs.element.deadline != rhs.element.deadline {
            return lhs.element.deadline < rhs.element.deadline
          }
          return lhs.element.sequence < rhs.element.sequence
        }
      guard let due else { break }
      pending.remove(at: due.offset)
      due.element.action()
    }
  }
}
