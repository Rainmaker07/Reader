import Foundation

/// While it is on, the reader leaves no trace: no history, progress, statistics or saved translations.
enum PrivateReading {
    static let key = "reader.private"
    static var isOn: Bool { UserDefaults.standard.bool(forKey: key) }
}
