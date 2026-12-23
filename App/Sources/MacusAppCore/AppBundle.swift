/// The identity `Packaging/app/build-app.sh` gives `Macus.app` (task 8.1) and the app reports.
public enum AppBundle {
  public static let identifier = "com.upmaru.macus.app"
  public static let name = "Macus"
  /// `LSMinimumSystemVersion`, matching the package's macOS 26 platform.
  public static let minimumSystemVersion = "26.0"
}
