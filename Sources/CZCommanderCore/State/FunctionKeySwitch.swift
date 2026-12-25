import Foundation

/// F1–F12 without Fn, only while CZ.commander is the active app. macOS has one setting for the
/// whole keyboard, so it is switched on when the app comes to the front and put back when it
/// leaves.
///
/// What it is put back to comes from the user's own setting ("Use F1, F2, etc. keys as standard
/// function keys"), never from the state found in the system: after a crash that would be our own
/// leftover, and the media keys would never come back.
public final class FunctionKeySwitch {
    private let read: () -> Int?
    private let write: (Int) -> Void
    private let userWantsStandardKeys: () -> Bool

    public init(read: @escaping () -> Int?, write: @escaping (Int) -> Void, userWantsStandardKeys: @escaping () -> Bool) {
        self.read = read
        self.write = write
        self.userWantsStandardKeys = userWantsStandardKeys
    }

    public func update(appIsActive: Bool) {
        let wanted = appIsActive || userWantsStandardKeys() ? 1 : 0
        if read() != wanted { write(wanted) }
    }
}
