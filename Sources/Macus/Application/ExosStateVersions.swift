import Foundation

/// What this Mac knows about the versions of the exOS state on a data disk.
enum ExosStateRecord: Sendable, Equatable {
  /// Every version that may have changed the disk; empty before the first seed.
  case known([String: Int])
  /// The record was lost or damaged, and the guest has not reported the one of the pool since.
  case unknown

  /// Whether a root whose image has these versions can use the data disk. An image without
  /// such state leaves it alone. An empty list is one that nobody could read.
  func fits(_ image: [String: Int]?) -> Bool {
    guard let image else { return true }
    guard case .known(let recorded) = self, !image.isEmpty else { return false }
    return image.allSatisfy { recorded[$0.key] == nil || recorded[$0.key] == $0.value }
  }
}

/// The versions of the exOS state, by name: `exos`, `keys` and one for each provider. The guest
/// scripts accept the same names and numbers.
enum ExosStateVersions {
  static let maximum = 999_999_999

  static func isName(_ name: String) -> Bool {
    // /var/lib/exos-seed holds the seed and is no state.
    name == "keys"
      || (name.utf8.count <= 31 && name != "exos-seed"
        && name.wholeMatch(of: /exos(-[a-z0-9]+)*/) != nil)
  }

  /// What a record can hold.
  static func areValid(_ versions: [String: Int]) -> Bool {
    versions.allSatisfy { isName($0.key) && (1...maximum).contains($0.value) }
  }

  /// What an image has: exOS and the key directory are always there.
  static func describeImage(_ versions: [String: Int]) -> Bool {
    areValid(versions) && versions["exos"] != nil && versions["keys"] != nil
  }

  /// How a message names one of them.
  static func label(_ name: String) -> String {
    switch name {
    case "exos": "exOS"
    case "keys": "the exOS signing key"
    default: "provider \(name)"
    }
  }

  /// The versions in the catalog entry of an appliance: that of the installed package, or the
  /// manifest its root was made from if the root is older. Nil if neither has any.
  static func ofAppliance(_ id: String?, catalog: ApplianceCatalogEntry, manifestPath: String?)
    -> [String: Int]?
  {
    if id == catalog.id { return catalog.exosStateVersions }
    guard let id, let manifestPath,
      let data = try? Data(contentsOf: URL(fileURLWithPath: manifestPath)),
      let manifest = try? JSON.decoder().decode(ApplianceManifest.self, from: data),
      manifest.id == id
    else { return nil }
    return manifest.exosStateVersions
  }

  /// A version only rises and a name stays.
  static func raised(_ recorded: [String: Int]?, to versions: [String: Int]) -> [String: Int] {
    (recorded ?? [:]).merging(versions, uniquingKeysWith: max)
  }
}
