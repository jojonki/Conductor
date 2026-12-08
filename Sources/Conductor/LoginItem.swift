import ServiceManagement

/// Launch-at-login, backed by `SMAppService.mainApp`. macOS owns the state
/// (System Settings → General → Login Items), so nothing is persisted here.
enum LoginItem {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// Returns an error message on failure, nil on success.
    @discardableResult
    static func setEnabled(_ enabled: Bool) -> String? {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            return nil
        } catch {
            dlog("LoginItem setEnabled(\(enabled)) failed: \(error)")
            return "Couldn't change Launch at Login: \(error.localizedDescription)"
        }
    }
}
