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
    if sources.isEmpty {
      watch(directory.deletingLastPathComponent(), flags: O_DIRECTORY)
      return
    }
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
    let index = sources.count
    source.setEventHandler { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.sources.indices.contains(index) else { return }
        let events = self.sources[index].data
        // A directory write can create a missing child. Ordinary appends keep all
        // descriptors, including the one following the current log, in place.
        if !events.isDisjoint(with: [.delete, .rename, .revoke])
          || (flags == O_DIRECTORY && self.sources.count < 3)
        {
          self.arm()
        }
        self.changed()
      }
    }
    sources.append(source)
    source.resume()
  }
}
