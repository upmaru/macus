import Darwin
import Dispatch
import Foundation
import Macus

/// Watch writes to the current log and moves in its parent. Directory notifications alone
/// miss appends. Open descriptors are used only for event delivery, never for reading bytes.
@MainActor
final class LogWatcher {
  private var sources: [any DispatchSourceFileSystemObject] = []
  private let directory: URL
  private let changed: @MainActor @Sendable () -> Void

  init(directory: URL, changed: @escaping @MainActor @Sendable () -> Void) {
    self.directory = directory
    self.changed = changed
    arm()
  }

  isolated deinit { stop() }

  func stop() {
    for source in sources { source.cancel() }
    sources.removeAll()
  }

  private func arm() {
    stop()
    let log = GatewayAccessLog(stateDirectory: directory)
    watch(directory, flags: O_DIRECTORY)
    guard (try? log.validate()) == true else { return }
    watch(log.logsDirectory, flags: O_DIRECTORY)
    watch(log.file, flags: 0)
  }

  private func watch(_ url: URL, flags: Int32) {
    let fd = open(url.path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW | flags)
    guard fd >= 0 else { return }
    let source = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: fd, eventMask: [.write, .delete, .rename, .revoke, .attrib], queue: .main)
    source.setCancelHandler { close(fd) }
    source.setEventHandler { [weak self] in
      MainActor.assumeIsolated {
        guard let self, !self.sources.isEmpty else { return }
        self.arm()
        self.changed()
      }
    }
    sources.append(source)
    source.resume()
  }
}
