import Foundation

/// Phone and CarPlay scenes share the same account, queues and players, including
/// a launch initiated by CarPlay while no phone window exists.
@MainActor enum AppRuntime {
    static let model = AppModel()
    private static var phoneActive=false
    private static var carPlayActive=false
    static func setPhoneActive(_ active: Bool) async {
        phoneActive=active
        await model.api.setForeground(phoneActive || carPlayActive)
    }
    static func setCarPlayActive(_ active: Bool) async {
        carPlayActive=active
        await model.api.setForeground(phoneActive || carPlayActive)
    }
}
