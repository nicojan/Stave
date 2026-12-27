import Foundation

/// The one place store errors become words for the user.
public enum StoreErrorText {
    public static let fallback = "Something went wrong saving that change."

    public static func message(for error: Error) -> String {
        switch error as? StoreError {
        case .lastWorkspace: "A profile needs at least one workspace."
        case .folderTooDeep: "Folders go only one level deep."
        case .crossProfileMove: "That belongs to another profile. Move it by opening it there."
        case .notFound: "That item no longer exists."
        case .notPinned: "Only pinned tabs and Essentials have a pinned page."
        case .importChanged: "Stave imported from Arc while this was open, so it didn't import a second time. Nothing was changed."
        case .lastProfile: "Stave needs at least one profile, so the last one can't be deleted."
        case .blankName: "Give it a name."
        case .invalidColour: "Pick one of the colours in the list."
        case .backupFailed: "Stave couldn't back up your data before updating it, so it didn't open it."
        default: fallback
        }
    }
}

/// The alerts the app shows when its data can't be opened or saved at launch and first run.
public extension StoreErrorText {
    /// The first-run choice could not be written.
    static let saveChoiceFailed = "Stave couldn't save your choice."

    /// The launch alert for a store that would not open: the headline, and the detail when there is one.
    static func openFailure(_ error: Error) -> (message: String, detail: String?) {
        switch error as? StoreError {
        case .newerSchema?: ("This copy of Stave is older than the one that last used your data. Install the newest Stave to open it.", nil)
        case .backupFailed(let cause)?: (message(for: error), backupAdvice(cause))
        default:
            switch DatabaseBackups.failure(error) {
            case .checkFailed: ("Stave could not open its data.", "\(damagedAdvice)\n\n\(error)")
            case .diskFull: ("Stave could not open its data.", "\(diskFullAdvice)\n\n\(error)")
            default: ("Stave could not open its data.", "\(error)")
            }
        }
    }

    private static let diskFullAdvice = "There isn't enough disk space. Free some and open Stave again."
    private static let damagedAdvice = "The data may be damaged. The Backups folder in Stave's data folder may have an earlier copy; “Backups” in Stave's README says how to restore one."

    /// Why the copy before an update failed, and what the user can do about it.
    private static func backupAdvice(_ cause: BackupError) -> String {
        let advice = switch cause {
        case .diskFull: diskFullAdvice
        case .folderUnavailable: "The Backups folder can't be made in Stave's data folder. Check that you can write to that folder and that no file there is named “Backups”."
        case .checkFailed: damagedAdvice
        case .renameFailed: "The finished copy couldn't be saved in the Backups folder."
        case .copyFailed(let detail): "The copy failed: \(detail)"
        }
        return advice + "\n\nYour data was not changed."
    }

    /// The launch alert for a `-StaveDataDirectory` or `-StaveArcHome` flag that can't be used.
    static func unusableLaunchArgument(_ flag: String) -> (message: String, detail: String) {
        (
            "Stave did not start: \(flag) needs an absolute path.",
            "The flag was given with no value, a value starting with \"-\", or a relative path. Fix it or remove it; Stave will not fall back to your real folders."
        )
    }
}
