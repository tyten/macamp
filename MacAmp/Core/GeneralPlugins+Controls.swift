import Foundation

/// `window.controls`: `window_controls` lays out a lines window's bars, `window_set` changes one control
extension GeneralPluginHost {
    func receiveControls(_ name: String, _ command: [String: Any], from id: String) -> (code: PluginErrorCode, message: String)? {
        guard let windowID = command["window"] as? String else { return (.invalid, "invalid window id") }
        if name == "window_set" {
            guard let control = command["id"] as? String else { return (.invalid, "invalid control id") }
            let text = command["text"] as? String
            let value = PluginManager.strictBool(command["value"])
            let enabled = PluginManager.strictBool(command["enabled"])
            guard (text != nil) == (command["text"] != nil), (value != nil) == (command["value"] != nil),
                  (enabled != nil) == (command["enabled"] != nil), text != nil || value != nil || enabled != nil else {
                return (.invalid, "window_set needs text, value or enabled")
            }
            return windows.setControl(control, text: text, value: value, enabled: enabled, pluginID: id, windowID: windowID)
                .map { ($0, $0 == .notFound ? "no control \(control) in window \(windowID)" : "value fits only a check") }
        }
        guard let items = command["controls"] as? [Any] else { return (.invalid, "controls must be an array") }
        guard items.count <= PluginControl.Constants.maxControls else { return (.limit, "control limit exceeded") }
        let controls = items.compactMap { ($0 as? [String: Any]).flatMap(PluginControl.init) }
        guard controls.count == items.count else { return (.invalid, "invalid control") }
        guard Set(controls.map(\.id)).count == controls.count else { return (.invalid, "control ids must be unique") }
        return windows.setControls(controls, pluginID: id, windowID: windowID).map { ($0, "unknown window \(windowID)") }
    }
}
