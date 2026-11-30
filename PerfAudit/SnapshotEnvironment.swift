import SwiftUI

/// `MathSegmentView` reads this key. The real definition lives in `FindBarView`,
/// which pulls in the rest of the reader UI. The audit target compiles the math
/// view without that UI, so the key is redeclared here. It is not part of the app.
private struct RendersForSnapshotKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var rendersForSnapshot: Bool {
        get { self[RendersForSnapshotKey.self] }
        set { self[RendersForSnapshotKey.self] = newValue }
    }
}
