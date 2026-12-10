import Foundation
import MacusAppCore
import Testing

// add-native-app task 4.3: data reaches the app as pushes and file-system events, never from a
// repeating timer. The only sleeps in MacusAppCore are the channel protocol's heartbeat and the
// reconnect backoff, both in ChannelClient's injected sleep.

private let sources = URL(fileURLWithPath: #filePath)
  .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
  .appendingPathComponent("Sources/MacusAppCore")

@Test func macusAppCoreSchedulesNoRepeatingTimerForData() throws {
  let files = try FileManager.default.contentsOfDirectory(atPath: sources.path)
    .filter { $0.hasSuffix(".swift") }
  #expect(files.contains("EndpointWatcher.swift"))
  #expect(files.contains("ConnectionModel.swift"))

  let timers = [
    "Timer", "makeTimerSource", "DispatchSourceTimer", "asyncAfter", "RunLoop",
    "AsyncTimerSequence", "publish(every", "CADisplayLink", "perform(_:with:afterDelay",
  ]
  for file in files {
    let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
    for timer in timers {
      #expect(!text.contains(timer), "\(file) uses \(timer)")
    }
    let sleeps = text.components(separatedBy: "Task.sleep").count - 1
    if file == "ChannelClient.swift" {
      #expect(sleeps == 1, "ChannelClient sleeps only through its injected default")
    } else {
      #expect(sleeps == 0, "\(file) sleeps")
    }
  }
}
