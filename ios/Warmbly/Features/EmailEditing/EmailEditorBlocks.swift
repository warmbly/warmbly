import SwiftUI

/// One block being built or edited from inside the editor.
struct EmailEditorBlockRequest: Identifiable {
    let id = UUID()
    /// The element as written when editing one; nil for a new block.
    let existing: String?
    /// The email text either side of where it sits.
    let before: String
    let after: String
}

/// A caller-built per-recipient AI block inserted whole at the cursor via `finish` (nil cancels), never half-made.
struct EmailEditorBlocks {
    var title: String
    var symbol: String
    var sheet: @MainActor (EmailEditorBlockRequest, _ finish: @escaping @MainActor (String?) -> Void) -> AnyView
    /// The text a block stands for in a separately written plain version, such as its `[[ai:ID]]` token.
    var plainToken: @MainActor (String) -> String?

    init(title: String, symbol: String,
         sheet: @escaping @MainActor (EmailEditorBlockRequest, _ finish: @escaping @MainActor (String?) -> Void) -> AnyView,
         plainToken: @escaping @MainActor (String) -> String?) {
        self.title = title
        self.symbol = symbol
        self.sheet = sheet
        self.plainToken = plainToken
    }
}

/// A block sheet the editor opened, and where its result goes.
struct EmailEditorPendingBlock: Identifiable {
    enum Target {
        /// A new block at the formatted view's cursor.
        case visual(EmailEditorAnchor)
        /// A block in the formatted view, rewritten in place while it still reads as `expected`.
        case replace(EmailEditorAnchor, expected: String)
        /// A new block at the HTML source cursor.
        case source
    }

    let request: EmailEditorBlockRequest
    let target: Target
    var id: UUID { request.id }
}
