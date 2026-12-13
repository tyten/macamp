import SwiftUI
import AppKit

// MARK: - Win32 Classic Button
public struct Win32Button: View {
    public let title: String
    public var width: CGFloat? = 75
    public var height: CGFloat = 23
    /// Default (Enter) button: Win32 draws it with an extra black outline
    public var isDefault: Bool = false
    public let action: () -> Void
    
    @State private var isPressed: Bool = false
    @Environment(\.isEnabled) private var isEnabled
    
    public init(_ title: String, width: CGFloat? = 75, height: CGFloat = 23, isDefault: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.width = width
        self.height = height
        self.isDefault = isDefault
        self.action = action
    }
    
    public var body: some View {
        // After the click is handled: an action that opens a modal dialog would otherwise hold the button pressed.
        // A run loop block, not the main queue, which a modal dialog opened from one of its blocks would stall.
        let button = Button(action: { RunLoop.main.perform(inModes: [.common], block: action) }) {
            Text(title)
                .font(.system(size: 11))
                .multilineTextAlignment(.center)
                .foregroundColor(isEnabled ? Win32Colors.text : Win32Colors.textDisabled)
                .shadow(color: isEnabled ? .clear : Win32Colors.borderLight, radius: 0, x: 1, y: 1) // etched disabled text
                // A fixed width is the whole button: padding inside it pushed short labels ("+", "-") off centre
                .padding(.horizontal, width == nil ? 8 : 2)
                .frame(width: width, height: height)
                .background(Win32Colors.dialogBg)
                .win32Raised(isPressed: isPressed)
                .overlay(Rectangle().stroke(Color.black, lineWidth: isDefault ? 1 : 0))
        }
        .buttonStyle(Win32ButtonStyle(isPressed: $isPressed))
        .focusable(false)
        if isDefault {
            button.keyboardShortcut(.defaultAction)
        } else {
            button
        }
    }
}

public struct Win32ButtonStyle: ButtonStyle {
    @Binding var isPressed: Bool
    
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .offset(x: configuration.isPressed ? 1 : 0, y: configuration.isPressed ? 1 : 0)
            .onChange(of: configuration.isPressed) { _, pressed in
                isPressed = pressed
            }
    }
}

// MARK: - Win32 GroupBox
public struct Win32GroupBox<Content: View>: View {
    public let label: String
    public let content: Content
    
    public init(_ label: String, @ViewBuilder content: () -> Content) {
        self.label = label
        self.content = content()
    }
    
    public var body: some View {
        ZStack(alignment: .topLeading) {
            // Etched outer rectangle with 1px dark shadow and 1px light highlight
            ZStack {
                RoundedRectangle(cornerRadius: 1)
                    .stroke(Win32Colors.borderShadow, lineWidth: 1)
                RoundedRectangle(cornerRadius: 1)
                    .stroke(Win32Colors.borderLight, lineWidth: 1)
                    .offset(x: 1, y: 1)
            }
            .padding(.top, 6)
            
            // Label with background matching dialogBg to cleanly interrupt the top etched border
            Text(label)
                .font(.system(size: 11))
                .foregroundColor(Win32Colors.text)
                .padding(.horizontal, 4)
                .background(Win32Colors.dialogBg)
                .padding(.leading, 8)
                .zIndex(2)
            
            // GroupBox Content
            // Win32 group boxes leave a clear gap between the caption and the first control
            content
                .padding(.horizontal, 8)
                .padding(.top, 17)
                .padding(.bottom, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Win32 Checkbox
public struct Win32Checkbox: View {
    public let label: String
    /// Top row of the tick in each of its columns (x 3...9 of the 13 × 13 box)
    static let tickTops = [5, 6, 7, 6, 5, 4, 3]
    @Binding public var isOn: Bool
    /// Win32 black; a plug-in window's check (window.controls) takes the skin's GENEX window text
    let textColor: Color

    public init(_ label: String, isOn: Binding<Bool>, textColor: Color = Win32Colors.text) {
        self.label = label
        self._isOn = isOn
        self.textColor = textColor
    }
    
    public var body: some View {
        Button(action: { isOn.toggle() }) {
            HStack(alignment: .center, spacing: 6) {
                ZStack {
                    Rectangle()
                        .fill(Color.white)
                        .frame(width: 13, height: 13)
                        .win32Sunken()
                    
                    if isOn {
                        // The Win32 tick, pixel for pixel: seven columns 3 px tall inside the 9 × 9 white square,
                        // a pixel clear of the border on every side
                        Path { path in
                            for (column, top) in Win32Checkbox.tickTops.enumerated() {
                                path.addRect(CGRect(x: 3 + column, y: top, width: 1, height: 3))
                            }
                        }
                        .fill(Color.black)
                        .frame(width: 13, height: 13)
                    }
                }

                Text(label)
                    .font(.system(size: 11))
                    .foregroundColor(textColor)
                
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(.plain)
        .focusable(false)
    }
}

// MARK: - Win32 Radio Button
public struct Win32RadioButton: View {
    public let label: String
    public let isSelected: Bool
    public let action: () -> Void
    
    public init(_ label: String, isSelected: Bool, action: @escaping () -> Void) {
        self.label = label
        self.isSelected = isSelected
        self.action = action
    }
    
    public var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 6) {
                ZStack {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 12, height: 12)
                        .overlay(
                            Circle()
                                .stroke(Win32Colors.borderShadow, lineWidth: 1)
                        )
                    
                    if isSelected {
                        Circle()
                            .fill(Color.black)
                            .frame(width: 4.5, height: 4.5)
                    }
                }
                
                Text(label)
                    .font(.system(size: 11))
                    .foregroundColor(Win32Colors.text)
                
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(.plain)
        .focusable(false)
    }
}

/// Win32 push button with a triangle glyph before/after the title (e.g. "◄ Prev", "Next ►").
public struct Win32ArrowButton: View {
    public let title: String
    public let direction: Win32TriangleIcon.Direction
    public var width: CGFloat? = 75
    public let action: () -> Void
    @State private var isPressed = false
    @Environment(\.isEnabled) private var isEnabled

    public init(_ title: String, direction: Win32TriangleIcon.Direction, width: CGFloat? = 75, action: @escaping () -> Void) {
        self.title = title
        self.direction = direction
        self.width = width
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if direction == .left { Win32TriangleIcon(.left) }
                Text(title)
                    .font(.system(size: 11))
                    .foregroundColor(isEnabled ? Win32Colors.text : Win32Colors.textDisabled)
                if direction == .right { Win32TriangleIcon(.right) }
            }
            .frame(width: width, height: 23)
            .background(Win32Colors.dialogBg)
            .win32Raised(isPressed: isPressed)
        }
        .buttonStyle(Win32ButtonStyle(isPressed: $isPressed))
        .focusable(false)
    }
}
