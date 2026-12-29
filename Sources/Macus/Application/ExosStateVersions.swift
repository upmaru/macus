import Foundation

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

  /// A version only rises and a name stays.
  static func raised(_ recorded: [String: Int]?, to versions: [String: Int]) -> [String: Int] {
    (recorded ?? [:]).merging(versions, uniquingKeysWith: max)
  }
}
