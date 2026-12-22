import SwiftUI
import UIKit

/// Caret access for a plain text view, so insertions land where the member is typing.
@MainActor @Observable
final class EmailSourceController {
    @ObservationIgnored weak var textView: UITextView?

    func insert(_ words: String) {
        guard let textView, textView.isEditable else { return }
        let range = textView.selectedTextRange ?? textView.textRange(from: textView.endOfDocument, to: textView.endOfDocument)
        guard let range else { return }
        // Through the text input system, so it is one undo step like typing.
        textView.replace(range, withText: words)
    }

    func focus() { textView?.becomeFirstResponder() }
}

/// Plain UITextView for HTML source or plain text; source mode disables substitutions, since a curled quote breaks an attribute.
struct EmailSourceTextView: UIViewRepresentable {
    @Binding var text: String
    let controller: EmailSourceController
    var source = true
    var editable = true

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView(usingTextLayoutManager: true)
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        view.keyboardDismissMode = .interactive
        view.alwaysBounceVertical = true
        view.dataDetectorTypes = []
        if source {
            view.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedSystemFont(ofSize: 14, weight: .regular))
            view.autocorrectionType = .no
            view.autocapitalizationType = .none
            view.spellCheckingType = .no
            view.smartQuotesType = .no
            view.smartDashesType = .no
            view.smartInsertDeleteType = .no
            view.keyboardType = .asciiCapable
            view.inlinePredictionType = .no
        } else {
            view.font = .preferredFont(forTextStyle: .body)
        }
        view.text = text
        view.isEditable = editable
        controller.textView = view
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.text = $text
        if view.text != text, view.markedTextRange == nil {
            let selection = view.selectedRange
            view.text = text
            view.selectedRange = NSRange(location: min(selection.location, (text as NSString).length), length: 0)
        }
        if view.isEditable != editable { view.isEditable = editable }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var text: Binding<String>

        init(text: Binding<String>) { self.text = text }

        func textViewDidChange(_ textView: UITextView) {
            if text.wrappedValue != textView.text { text.wrappedValue = textView.text }
        }
    }
}
