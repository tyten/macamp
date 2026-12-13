import SwiftUI

/// `window.controls`: a row of GENEX controls above and/or below a lines window's list. Winamp 2.9 gave plug-ins the same
/// through wa_dlg.h, which skinned their own dialogs' buttons, edits, check boxes and static text; the Media Library's
/// "Search:" row and its buttons are the model.
struct PluginControl: Equatable, Identifiable {
    enum Kind: String { case button, edit, check, label }
    enum Bar: String { case top, bottom }

    enum Constants {
        /// Maximum number of controls in one window (both bars)
        static let maxControls = 16
        /// Maximum character length for a control `id`
        static let maxIDLength = 32
        /// Maximum character length for a control's `text`
        static let maxTextLength = 200
        /// `width` bounds in skin pixels
        static let widthRange = 8...1_000
        /// A Library row: a 15 px control with 3 px above and below
        static let height: CGFloat = 15
        static let barHeight: CGFloat = 21
    }

    let id: String
    let kind: Kind
    var text: String
    var value: Bool
    var enabled: Bool
    let width: CGFloat?
    let bar: Bar

    /// One `window_controls` item; nil when it breaks the contract
    init?(_ object: [String: Any]) {
        guard let id = object["id"] as? String, !id.isEmpty, id.count <= Constants.maxIDLength,
              id.unicodeScalars.allSatisfy(PluginWindowManager.Constants.idCharacters.contains),
              let type = object["type"] as? String, let kind = Kind(rawValue: type) else { return nil }
        func bool(_ key: String, _ fallback: Bool) -> Bool? { object[key] == nil ? fallback : PluginManager.strictBool(object[key]) }
        guard let value = bool("value", false), let enabled = bool("enabled", true), kind == .check || object["value"] == nil else { return nil }
        var text = ""
        if let raw = object["text"] {
            guard let string = raw as? String else { return nil }
            text = String(string.prefix(Constants.maxTextLength))
        }
        var width: CGFloat?
        if let raw = object["width"] {
            guard let pixels = PluginManager.strictInt(raw), Constants.widthRange.contains(pixels) else { return nil }
            width = CGFloat(pixels)
        }
        var bar = Bar.top
        if let raw = object["bar"] {
            guard let name = raw as? String, let value = Bar(rawValue: name) else { return nil }
            bar = value
        }
        self.id = id
        self.kind = kind
        self.text = text
        self.value = value
        self.enabled = enabled
        self.width = width
        self.bar = bar
    }
}

/// A lines window's controls: the plug-in sets them, people type, tick and press, the plug-in hears it through `onEvent`
@MainActor
final class PluginControlsModel: ObservableObject {
    @Published private(set) var controls: [PluginControl] = []
    /// A button pressed, Return in an edit or a check ticked: the control's id and `values`
    var onEvent: ((_ id: String, _ values: [String: Any]) -> Void)?

    func has(_ bar: PluginControl.Bar) -> Bool { controls.contains { $0.bar == bar } }

    func set(_ controls: [PluginControl]) { self.controls = controls }

    /// `window_set`: `value` fits only a check
    func update(_ id: String, text: String?, value: Bool?, enabled: Bool?) -> PluginErrorCode? {
        guard let index = controls.firstIndex(where: { $0.id == id }) else { return .notFound }
        guard value == nil || controls[index].kind == .check else { return .invalid }
        if let text { controls[index].text = String(text.prefix(PluginControl.Constants.maxTextLength)) }
        if let value { controls[index].value = value }
        if let enabled { controls[index].enabled = enabled }
        return nil
    }

    /// Every edit's text and every check's state, sent with each event so the plug-in never has to track typing
    var values: [String: Any] {
        var values: [String: Any] = [:]
        for control in controls {
            switch control.kind {
            case .edit: values[control.id] = control.text
            case .check: values[control.id] = control.value
            case .button, .label: break
            }
        }
        return values
    }

    func fire(_ id: String) { onEvent?(id, values) }

    func text(_ id: String) -> Binding<String> {
        Binding(get: { [weak self] in self?.controls.first { $0.id == id }?.text ?? "" },
                set: { [weak self] text in self?.change(id) { $0.text = text } })
    }

    func value(_ id: String) -> Binding<Bool> {
        Binding(get: { [weak self] in self?.controls.first { $0.id == id }?.value ?? false },
                set: { [weak self] value in
                    self?.change(id) { $0.value = value }
                    self?.fire(id)
                })
    }

    private func change(_ id: String, _ edit: (inout PluginControl) -> Void) {
        guard let index = controls.firstIndex(where: { $0.id == id }) else { return }
        edit(&controls[index])
    }
}

/// One bar of a plug-in window's controls, drawn like the Library's rows (GENEX colours and button art)
struct PluginControlBar: View {
    /// Redraws with the new skin's colours: GenexTheme.current is read in body and is not observable by itself
    @ObservedObject private var skinManager = SkinManager.shared
    @ObservedObject var model: PluginControlsModel
    let bar: PluginControl.Bar

    var body: some View {
        let theme = GenexTheme.current
        HStack(spacing: 4) {
            ForEach(model.controls.filter { $0.bar == bar }) { control in
                item(control, theme).disabled(!control.enabled)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 3)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.windowBackground)
    }

    @ViewBuilder
    private func item(_ control: PluginControl, _ theme: GenexTheme) -> some View {
        switch control.kind {
        case .button:
            GenexButton(control.text, width: control.width) { model.fire(control.id) }
        case .edit:
            SearchBar(text: model.text(control.id), label: "")
                .onSubmit { model.fire(control.id) }
                .frame(width: control.width)
                .frame(maxWidth: control.width == nil ? .infinity : nil)
        case .check:
            Win32Checkbox(control.text, isOn: model.value(control.id), textColor: theme.windowText)
                .fixedSize()
                .frame(width: control.width, alignment: .leading)
        case .label:
            Text(control.text)
                .font(.system(size: 11))
                .foregroundColor(theme.windowText)
                .lineLimit(1)
                .frame(width: control.width, alignment: .leading)
        }
    }
}
