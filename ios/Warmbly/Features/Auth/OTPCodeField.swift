import SwiftUI

/// Six code boxes backed by one invisible text field, so iOS one-time-code
/// autofill (from Mail/Messages) fills the whole row in a single tap.
/// VoiceOver meets one code field that says how far along it is, never the digits.
struct OTPCodeField: View {
    @Binding var code: String
    var boxCount: Int = 6
    var onComplete: (String) -> Void = { _ in }

    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            TextField("Verification code", text: $code)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .focused($focused)
                .foregroundStyle(.clear)
                .tint(.clear)
                .opacity(0.02)
                .allowsHitTesting(false)
                .onChange(of: code) { _, newValue in
                    let digits = String(newValue.filter(\.isNumber).prefix(boxCount))
                    if digits != newValue { code = digits }
                    if digits.count == boxCount { onComplete(digits) }
                }
                .accessibilityLabel("Verification code")
                .accessibilityValue(progress)
                .accessibilityHint("Enter the \(boxCount)-digit code. It can fill in from Mail or Messages.")

            HStack(spacing: 7) {
                ForEach(0 ..< boxCount, id: \.self) { index in
                    box(at: index)
                }
            }
            .frame(maxWidth: .infinity)
            // The boxes only draw what the field holds; the field is the one element VoiceOver reads.
            .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .onAppear { focused = true }
    }

    /// How many digits are in, without reading them out.
    private var progress: String {
        code.isEmpty ? "Empty, \(boxCount) digits" : "\(code.count) of \(boxCount) digits entered"
    }

    private func box(at index: Int) -> some View {
        let digits = Array(code)
        let char = index < digits.count ? String(digits[index]) : ""
        let isActive = focused && index == min(code.count, boxCount - 1)

        return Text(char)
            .font(.system(size: 27, weight: .semibold, design: .monospaced))
            .minimumScaleFactor(0.6)
            // Narrows on a small or landscape screen; full size wherever it fits.
            .frame(minWidth: 34, maxWidth: 50)
            .frame(height: 62)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(isActive ? WTheme.accent : Color(.separator).opacity(0.4), lineWidth: isActive ? 2 : 1)
            )
            .scaleEffect(char.isEmpty ? 1 : 1.02)
            .animation(.easeOut(duration: 0.15), value: isActive)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: char)
    }
}
