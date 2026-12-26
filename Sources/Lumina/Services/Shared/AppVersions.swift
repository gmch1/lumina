import Foundation

/// Centralized version registry for forward-compatible upgrades and migrations.
/// Bump individual versions independently so upgrading filename parsing never forces
/// expensive re-thumbnailing over SMB, and DB schema changes run cleanly in transactions.
enum AppVersions {
    static let appVersion = "0.5.0"

    /// SQLite schema version tracked via `PRAGMA user_version` + `schema_migrations`.
    static let databaseSchemaVersion: Int32 = 6

    /// Local filename/directory parsing algorithm version.
    /// Bumping this triggers an instant offline re-parse from cached `relative_path` (0 NAS reads).
    static let scraperVersion: Int = 1

    /// Video probing & smart keyframe thumbnailing algorithm version.
    /// Bumping this selectively refreshes thumbnails in the background without losing watch history.
    static let thumbnailVersion: Int = 1

    /// Encrypted local vault format version.
    static let vaultFormatVersion: Int = 2
}
