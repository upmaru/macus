import Foundation

/// Why exOS or one of its providers stays off, from the state that the guest found on the data
/// disk. None of this stops Incus or a workload.
public struct ExosProblem: Codable, Sendable, Equatable {
  /// `exos`, `keys` or a provider, as in the state versions.
  public let name: String
  /// One of `ExosRefusal`.
  public let reason: String
  /// What happened and what the owner can do.
  public let detail: String

  /// Without its own state or its key exOS does not run. A provider stops only itself.
  var stopsExos: Bool { name == "exos" || name == "keys" }

  init(name: String, reason: ExosRefusal) {
    self.name = name
    self.reason = reason.rawValue
    self.detail = reason.text(for: name)
  }
}

enum ExosRefusal: String, Sendable, CaseIterable {
  case unsupportedStorage = "unsupported_storage"
  case noSpace = "no_space"
  case stateMissing = "state_missing"
  case stateUnsafe = "state_unsafe"
  case stateNewer = "state_newer"
  case rootStatePresent = "root_state_present"
  case mountFailed = "mount_failed"
  case otherHost = "other_host"
  case checkpointKeyDamaged = "checkpoint_key_damaged"
  /// A reason of a newer guest. Its own word is not passed on.
  case other

  init(guest reason: String) { self = Self(rawValue: reason) ?? .other }

  private static let restore =
    "macus runtime backups shows whether a backup with a data copy can be restored; that returns all your data to the time of the copy"

  func text(for name: String) -> String {
    let isProvider = name != "exos" && name != "keys"
    let subject = isProvider ? "The exOS \(ExosStateVersions.label(name))" : "exOS"
    // The guest tries only the state of exOS itself again.
    let retry =
      isProvider
      ? "Then run macus runtime restart to try again" : "The appliance tries again every minute"
    let rest =
      switch self {
      case .unsupportedStorage:
        "its state needs ZFS, but the data disk of this runtime uses ext4, which Macus does not convert. Only a new runtime gets a ZFS disk"
      case .noSpace:
        "the data disk has too little free space for its state. Delete instances, images or snapshots that you no longer need, or stop the runtime and raise data_disk_gib in its configuration. \(retry)"
      case .stateMissing:
        "its earlier state is missing from the data disk, and an empty one would hide that. \(Self.restore)"
      case .stateUnsafe:
        "its state on the data disk is not as expected and was left unchanged. \(Self.restore)"
      case .stateNewer:
        "its state on the data disk is from a newer version than this appliance. Update Macus, then run macus runtime upgrade"
      case .rootStatePresent:
        "the system disk has files in the place of its state. Both disks were left unchanged. The next macus runtime upgrade replaces the system disk"
      case .mountFailed:
        isProvider
          ? "its state on the data disk could not be opened. Run macus runtime restart to try again"
          : "its state on the data disk could not be opened. The appliance tries again every minute; if this stays, run macus runtime restart"
      case .otherHost:
        "the data disk belongs to another Macus installation. Both were left unchanged. Bring back the data disk of this Mac, or the server directory that belongs to this disk"
      case .checkpointKeyDamaged:
        "its signing key on the data disk is damaged and is not replaced by a new one. \(Self.restore)"
      case .other:
        "the appliance refused its state on the data disk, for a reason that this version of Macus does not know. Update Macus"
      }
    return "\(subject) stays off: \(rest)."
  }
}
