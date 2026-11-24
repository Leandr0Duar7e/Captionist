import Foundation

/// UserDefaults keys, in one place (app and menu bar read and write the same settings).
public enum SettingsKey {
    public static let enabled = "enabled"
    public static let source = "source"
    public static let target = "target"
    public static let fontSize = "fontSize"
    /// Offer captions when a video starts (D-43).
    public static let offerOnVideo = "offerOnVideo"
    /// Bundle IDs the user chose "Never" for: the only per-app data kept (security-check 11-18).
    public static let neverOfferApps = "neverOfferApps"
}
