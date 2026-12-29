import Darwin
import Foundation

public struct RuntimePaths: Sendable {
  public let directory: URL
  public init(directory: URL) { self.directory = directory.standardizedFileURL }
  public var resetIntent: URL { directory.appendingPathComponent("reset.pending") }
  public var config: URL { directory.appendingPathComponent("config.json") }
  public var runtimeDirectory: URL {
    directory.appendingPathComponent("runtime", isDirectory: true)
  }
  public var rootDisk: URL { runtimeDirectory.appendingPathComponent("root.raw") }
  public var dataDisk: URL { runtimeDirectory.appendingPathComponent("data.raw") }
  public var efiStore: URL { runtimeDirectory.appendingPathComponent("efi.bin") }
  public var seed: URL { runtimeDirectory.appendingPathComponent("seed.iso") }
  /// Daemon-owned records kept beside the disks, so they move with them.
  public var guestRecord: URL { runtimeDirectory.appendingPathComponent("guest-record.json") }
  public var storageIdentity: URL {
    runtimeDirectory.appendingPathComponent("storage-identity.json")
  }
  static let newDataDiskName = "data-disk-new"
  /// Made with the data disk and removed once its storage identity is recorded. While it is
  /// there, a missing record was never written. Without it, the record was lost.
  var newDataDisk: URL { runtimeDirectory.appendingPathComponent(Self.newDataDiskName) }
  /// Durable intent of an upgrade that has not committed.
  public var upgradeIntent: URL { directory.appendingPathComponent("upgrade.pending") }
  /// Durable intent of an explicit rollback that has not committed.
  public var rollbackIntent: URL { directory.appendingPathComponent("rollback.pending") }
  /// Upgrade safety copies, private and on the same volume as the disks.
  public var backupsDirectory: URL {
    directory.appendingPathComponent("backups", isDirectory: true)
  }
  /// IDs are validated by `UpgradeID` before they name a path.
  func backup(_ id: String) -> URL {
    backupsDirectory.appendingPathComponent(id, isDirectory: true)
  }
  /// The client's private staging for one upgrade, never the shared appliance cache.
  func staging(_ id: String) -> URL {
    directory.appendingPathComponent("upgrade-\(id)", isDirectory: true)
  }
  func applianceCache(_ catalogID: String) -> URL {
    directory.appendingPathComponent("appliance-cache", isDirectory: true)
      .appendingPathComponent(catalogID, isDirectory: true)
  }
  public var serialLog: URL { directory.appendingPathComponent("serial.log") }
  public var controlSocket: URL { directory.appendingPathComponent("runtime.sock") }
  public var incusSocket: URL { directory.appendingPathComponent("incus.sock") }
  public var exosSocket: URL { directory.appendingPathComponent("exos.sock") }
  var portsSocket: URL { directory.appendingPathComponent("ports.sock") }

  public func prepare() throws {
    guard directory.isFileURL else {
      throw RuntimeError(.invalidConfiguration, "State must be a local file URL")
    }
    // Validate every existing ancestor, including a symlink below an otherwise trusted parent.
    var ancestor = directory
    while ancestor.path != "/" {
      var info = stat()
      if lstat(ancestor.path, &info) == 0, info.st_mode & S_IFMT == S_IFLNK {
        // Darwin's standard /var and /tmp aliases are trusted ancestors, never custom links.
        if ancestor != directory, ["/var", "/tmp"].contains(ancestor.path),
          try FileManager.default.destinationOfSymbolicLink(atPath: ancestor.path) == "private"
            + ancestor.path
        {
          ancestor.deleteLastPathComponent()
          continue
        }
        throw RuntimeError(
          .invalidConfiguration, "Symlink state paths are unsupported: \(ancestor.path)")
      }
      ancestor.deleteLastPathComponent()
    }
    if FileManager.default.fileExists(atPath: directory.path) {
      let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
      guard (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
        attributes[.type] as? FileAttributeType == .typeDirectory
      else {
        throw RuntimeError(.invalidConfiguration, "State directory must belong to this user")
      }
    }
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    guard chmod(directory.path, 0o700) == 0 else {
      throw RuntimeError(.io, "Cannot secure state directory")
    }
    for endpoint in [controlSocket, incusSocket, exosSocket, portsSocket] {
      guard endpoint.path.utf8.count < 104 else {
        throw RuntimeError(
          .invalidConfiguration,
          "Unix socket path exceeds 103 bytes; choose a shorter state directory")
      }
    }
  }
}

/// BootstrapLock also covers ordinary startup, when the daemon must allow mutations.
/// Use the existing state directory as a separate, process-scoped removal lock.
/// No marker survives an interrupted command.
enum ServiceRemovalLock {
  static func acquire(directory: URL, exclusive: Bool) throws -> Int32 {
    let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else {
      throw RuntimeError(.io, "Cannot open state directory for service removal lock")
    }
    guard flock(fd, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
      close(fd)
      throw RuntimeError(.conflict, "Macus service removal conflicts with a runtime operation")
    }
    return fd
  }

  static func checkMutation(directory: URL) throws {
    // The actor holds its own mutation gate until the operation finishes. If removal
    // starts immediately after this check, its stop must still acquire that gate.
    close(try acquire(directory: directory, exclusive: false))
  }
}

public final class StateLock {
  /// Probe the daemon's lifetime lock without preparing state or creating a lock file.
  static func daemonPresent(directory: URL) throws -> Bool {
    let fd = open(
      directory.appendingPathComponent("daemon.lock").path,
      O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else {
      if errno == ENOENT { return false }
      throw RuntimeError(.io, "Cannot inspect daemon lock")
    }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else {
      throw RuntimeError(.invalidConfiguration, "Unsafe daemon lock")
    }
    if flock(fd, LOCK_SH | LOCK_NB) == 0 { return false }
    guard errno == EWOULDBLOCK else { throw RuntimeError(.io, "Cannot inspect daemon lock") }
    return true
  }

  private let descriptor: Int32
  public init(paths: RuntimePaths) throws {
    try paths.prepare()
    descriptor = open(
      paths.directory.appendingPathComponent("daemon.lock").path,
      O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw RuntimeError(.io, "Cannot open state lock") }
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
      close(descriptor)
      throw RuntimeError(.conflict, "Another daemon owns this state directory")
    }
  }
  deinit { close(descriptor) }
}
