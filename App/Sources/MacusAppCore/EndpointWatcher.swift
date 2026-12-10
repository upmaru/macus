import Darwin
import Dispatch
import Foundation

/// Tells its owner when a state directory's published endpoint may have changed, from file-system
/// events and never from a timer (add-native-app, decision 3, "Reconnecting without a timer").
///
/// The server atomically replaces `STATE/server/endpoint.json` each time it starts listening, and
/// a stopped server leaves its last metadata in place, so a change to the `server` directory's
/// entries is the signal that a server has (re)published. While `server` or the state directory
/// itself does not exist yet, the watcher follows the nearest existing directory of
/// `STATE/server`, `STATE` and `STATE`'s parent, and moves down as they appear.
///
/// It only opens directories for event notification (`O_EVTONLY`); it reads no file and changes
/// nothing.
public final class EndpointWatcher: @unchecked Sendable {
  /// Called on an arbitrary queue after each change to a watched directory's entries.
  public typealias Handler = @Sendable () -> Void

  private let directory: URL
  private let handler: Handler
  private let queue = DispatchQueue(label: "com.upmaru.macus.app.endpoint-watcher")
  private let lock = NSLock()
  private var source: (any DispatchSourceFileSystemObject)?
  private var watching: URL?
  private var stopped = false

  /// Starts watching the state directory `directory`.
  public init(stateDirectory directory: URL, handler: @escaping Handler) {
    self.directory = directory.absoluteURL
    self.handler = handler
    queue.async { self.arm() }
  }

  deinit { source?.cancel() }

  /// The directory events currently come from, once armed.
  public var watched: URL? { lock.withLock { watching } }

  /// Stops watching. No handler call starts after this returns.
  public func stop() {
    lock.withLock {
      stopped = true
      source?.cancel()
      source = nil
      watching = nil
    }
  }

  /// The directories to follow, deepest first.
  var candidates: [URL] {
    [
      directory.appendingPathComponent("server", isDirectory: true), directory,
      directory.deletingLastPathComponent(),
    ]
  }

  // Runs on `queue`.
  private func arm() {
    for candidate in candidates {
      let descriptor = open(candidate.path, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
      guard descriptor >= 0 else { continue }
      let next = DispatchSource.makeFileSystemObjectSource(
        fileDescriptor: descriptor, eventMask: [.write, .delete, .rename, .revoke], queue: queue)
      next.setEventHandler { [weak self] in self?.changed() }
      next.setCancelHandler { close(descriptor) }
      let armed: Bool = lock.withLock {
        guard !stopped else { return false }
        source?.cancel()
        source = next
        watching = candidate
        return true
      }
      guard armed else {
        close(descriptor)
        return
      }
      next.resume()
      return
    }
    // Not even the parent exists: nothing can publish there until the selection changes.
    lock.withLock {
      source?.cancel()
      source = nil
      watching = nil
    }
  }

  // Runs on `queue`.
  private func changed() {
    let current: URL? = lock.withLock { stopped ? nil : watching }
    guard let current else { return }
    // A directory that appeared below the watched one, or the watched one going away, moves
    // the watch; the change is reported either way so the owner discovers again.
    if candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) != current {
      arm()
    }
    handler()
  }
}
