import PDFKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// One invoice and its PDF, read-only: the hosted payment page is never opened and PDF links are removed.

// MARK: - Reading an invoice row

/// The invoice fields the server sends (`stripe.InvoiceSummary`); anything else in the row is ignored.
struct BillingInvoice: Identifiable, Equatable {
    let id: String
    let number: String
    let kind: String
    let status: String
    /// The invoice total in the currency's smallest unit; nil when the row carried none or an unreadable one.
    let amountMinor: Int64?
    /// The row carried `amount_cents` but not as a whole number that fits Int64.
    let amountUnreadable: Bool
    let currency: String
    let createdAt: Date?
    let pdfURL: URL?

    init(_ row: WorkspaceDocument) {
        id = row.text("id")
        number = row.text("number")
        kind = row.text("kind")
        status = row.text("status")
        // Parsed from the exact decimal text: no truncation of a fraction, no wrap past Int64.
        switch row["amount_cents"] {
        case .number(let value)?:
            amountMinor = Int64(value.description)
            amountUnreadable = amountMinor == nil
        case nil, .null?:
            amountMinor = nil
            amountUnreadable = false
        default:
            amountMinor = nil
            amountUnreadable = true
        }
        let code = row.text("currency").lowercased()
        currency = code.count == 3 && code.allSatisfy({ $0.isASCII && $0.isLetter }) ? code : ""
        let created = row.text("created_at")
        createdAt = created.isEmpty ? nil : MoreDate.parse(created)
        pdfURL = StripeInvoicePDF.validated(row.text("pdf_url"))
    }

    var title: String { number.isEmpty ? "Invoice" : number }

    /// Stripe totals are in the currency's smallest unit, which is not always a hundredth.
    var amount: String {
        guard let amountMinor, !currency.isEmpty else { return "–" }
        let digits = Self.zeroDecimal.contains(currency) ? 0 : Self.threeDecimal.contains(currency) ? 3 : 2
        // Decimal keeps every minor unit exact; Double loses them past 2^53.
        let major = Decimal(sign: amountMinor < 0 ? .minus : .plus, exponent: -digits, significand: Decimal(amountMinor.magnitude))
        return major.formatted(.currency(code: currency.uppercased()).precision(.fractionLength(digits)))
    }

    /// The total as the detail page states it; an unreadable one is never shown as zero.
    var totalText: String {
        if amount != "–" { return amount }
        return amountUnreadable ? "Couldn't be read" : "Not reported"
    }

    private static let zeroDecimal: Set<String> = [
        "bif", "clp", "djf", "gnf", "jpy", "kmf", "krw", "mga", "pyg", "rwf", "ugx", "vnd", "vuv", "xaf", "xof", "xpf",
    ]
    private static let threeDecimal: Set<String> = ["bhd", "jod", "kwd", "omr", "tnd"]

    /// `kind` is one of subscription, top_up or auto_reload (`ListInvoices`).
    var kindLabel: String {
        switch kind {
        case "subscription": "Plan"
        case "top_up": "Money added to the balance"
        case "auto_reload": "Automatic reload"
        case "": "Invoice"
        default: kind.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    /// Drafts and voids never reach the list, so these are the states a customer sees.
    var statusLabel: (text: String, tone: Tone)? {
        switch status {
        case "paid": ("Paid", .emerald)
        case "open": ("Unpaid", .amber)
        case "uncollectible": ("Uncollectible", .rose)
        case "": nil
        default: (status.replacingOccurrences(of: "_", with: " ").capitalized, .slate)
        }
    }

    var dateText: String? { createdAt?.formatted(.dateTime.month(.abbreviated).day().year()) }
}

// MARK: - Invoice page

/// The invoice's details, and its PDF when the person asks for it.
struct BillingInvoiceDetailView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let invoice: BillingInvoice
    /// The member, workspace, sign-in, server and billing view the invoice was read under; the page lives only while it holds.
    let key: BillingReadKey
    @State private var showingPDF = false

    /// Whether the session still matches the key the invoice was read under and still shows invoices.
    private var authorized: Bool {
        key.context.showsInvoices && BillingReadKey(env.session) == key
    }

    var body: some View {
        Group {
            if authorized {
                details
            } else {
                ContentUnavailableView("Access changed", systemImage: "lock", description: Text("This invoice is no longer open to you here."))
            }
        }
        // On the outer view, so it still fires once the details are swapped out.
        .onChange(of: BillingReadKey(env.session)) { _, now in
            if now != key { showingPDF = false; dismiss() }
        }
    }

    private var details: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(invoice.amount)
                        .font(.system(size: 34, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(WTheme.ink)
                    if let status = invoice.statusLabel {
                        StatusPill(text: status.text, tone: status.tone)
                    }
                }
                .padding(.vertical, 6)
                .accessibilityElement(children: .combine)
            }
            Section {
                LabeledContent("Number", value: invoice.title)
                LabeledContent("For", value: invoice.kindLabel)
                if let date = invoice.dateText { LabeledContent("Issued", value: date) }
                LabeledContent("Total", value: invoice.totalText)
                LabeledContent("Currency", value: invoice.currency.isEmpty ? "Not reported" : invoice.currency.uppercased())
            } footer: {
                switch invoice.status {
                case "open":
                    Text("This invoice is not paid yet. Payments are handled outside the app by the workspace's billing managers.")
                case "uncollectible":
                    Text("The payment provider marked this invoice as not collectable.")
                default:
                    EmptyView()
                }
            }
            // Everyone the list is open to gets the PDF, as on the dashboard's Balance tab.
            pdfSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle(invoice.title)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingPDF) {
            if authorized, let url = invoice.pdfURL {
                NavigationStack {
                    InvoicePDFSheet(url: url, filename: invoice.title, key: key)
                }
            }
        }
    }

    private var pdfSection: some View {
        Section {
            if invoice.pdfURL != nil {
                Button {
                    showingPDF = authorized
                } label: {
                    Label("View PDF", systemImage: "doc.richtext")
                }
            } else {
                Label("No PDF is available for this invoice.", systemImage: "doc")
                    .foregroundStyle(WTheme.inkSecondary)
            }
        } footer: {
            if invoice.pdfURL != nil {
                Text("The PDF is fetched from Stripe, the payment provider, without your Warmbly sign-in. Links in it are turned off in the app's preview only; a copy saved to Files is Stripe's original, and its links work wherever it is opened.")
            }
        }
    }
}

// MARK: - PDF sheet

/// Fetches the PDF once, keeps it only in memory, and offers Save to Files.
private struct InvoicePDFSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let url: URL
    let filename: String
    /// The key the invoice was read under; the bytes are fetched, shown and saved only while the session matches it.
    let key: BillingReadKey

    @State private var document: PDFDocument?
    @State private var bytes: Data?
    @State private var issue: String?
    @State private var exporting = false
    @State private var exportFile: InvoicePDFFile?
    @State private var exportIssue: String?
    @State private var attempt = 0

    private var stillAuthorized: Bool {
        key.context.showsInvoices && BillingReadKey(env.session) == key
    }

    var body: some View {
        Group {
            if !stillAuthorized {
                // Nothing read under the old key stays on screen while the sheet closes.
                ContentUnavailableView("Access changed", systemImage: "lock")
            } else if let document {
                InvoicePDFView(document: document)
                    .ignoresSafeArea(edges: .bottom)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Invoice \(filename)")
            } else if let issue {
                ContentUnavailableView {
                    Label("Couldn't open the PDF", systemImage: "doc.badge.ellipsis")
                } description: {
                    Text(issue)
                } actions: {
                    Button("Try again") {
                        guard stillAuthorized else { return }
                        self.issue = nil
                        attempt += 1
                    }
                }
            } else {
                ProgressView("Loading invoice")
            }
        }
        .navigationTitle(filename)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done") { dismiss() }
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Save to Files", systemImage: "square.and.arrow.down") { save() }
                    .disabled(bytes == nil || !stillAuthorized)
            }
        }
        .fileExporter(isPresented: $exporting, document: exportFile, contentType: .pdf,
                      defaultFilename: TransferNames.pdfName(filename)) { result in
            exportFile = nil
            guard stillAuthorized else { return }
            if case .failure(let error) = result {
                if (error as? CocoaError)?.code == .userCancelled { return }
                exportIssue = error.localizedDescription
            }
        }
        .alert("Couldn't save the PDF", isPresented: Binding(
            get: { exportIssue != nil },
            set: { if !$0 { exportIssue = nil } }
        )) {
            Button("Try again") { exportIssue = nil; save() }
            Button("Cancel", role: .cancel) { exportIssue = nil }
        } message: {
            Text(exportIssue ?? "")
        }
        .task(id: attempt) { await fetch() }
        .onChange(of: BillingReadKey(env.session)) { _, now in
            if now != key || !key.context.showsInvoices { clear(); dismiss() }
        }
        .onDisappear { clear() }
    }

    /// Hands Stripe's original bytes to the system file exporter, only while the same member still holds billing access.
    private func save() {
        guard stillAuthorized, let bytes else { return }
        exportFile = InvoicePDFFile(bytes: bytes)
        exporting = true
    }

    private func fetch() async {
        guard document == nil, stillAuthorized else { return }
        do {
            let data = try await StripeInvoicePDF.fetch(url)
            try Task.checkCancellation()
            guard stillAuthorized else { clear(); return }
            guard let pdf = PDFDocument(data: data) else { throw StripeInvoicePDF.Failure.notPDF }
            guard !pdf.isLocked else { throw StripeInvoicePDF.Failure.locked }
            guard pdf.pageCount > 0 else { throw StripeInvoicePDF.Failure.empty }
            StripeInvoicePDF.disarm(pdf)
            bytes = data
            document = pdf
        } catch is CancellationError {
            return
        } catch {
            guard stillAuthorized else { clear(); return }
            issue = (error as? LocalizedError)?.errorDescription ?? "The PDF couldn't be loaded."
        }
    }

    private func clear() {
        issue = nil
        document = nil
        bytes = nil
        exportFile = nil
        exporting = false
        exportIssue = nil
    }
}

private enum TransferNames {
    static func pdfName(_ title: String) -> String {
        let base = Multipart.safeFilename(title, fallback: "invoice")
        return base.lowercased().hasSuffix(".pdf") ? base : base + ".pdf"
    }
}

private struct InvoicePDFFile: FileDocument {
    static var readableContentTypes: [UTType] { [.pdf] }
    let bytes: Data

    init(bytes: Data) { self.bytes = bytes }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        bytes = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: bytes)
    }
}

/// A PDFKit view that follows no link, whatever the document holds.
private struct InvoicePDFView: UIViewRepresentable {
    let document: PDFDocument

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = .secondarySystemBackground
        view.delegate = context.coordinator
        view.document = document
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        if view.document !== document { view.document = document }
    }

    final class Coordinator: NSObject, PDFViewDelegate {
        /// Swallows a tap on any link that survived `disarm`.
        func pdfViewWillClick(onLink sender: PDFView, with url: URL) {}
    }
}

// MARK: - Fetching the PDF

/// Fetches Stripe's `invoice_pdf` with no Warmbly credential, cookie or cache, only from Stripe's own hosts.
enum StripeInvoicePDF {
    /// The PDF link is on `pay.stripe.com`; Stripe may redirect to another of its own hosts to serve the file.
    static let firstHost = "pay.stripe.com"
    static let maxBytes = 15 * 1024 * 1024

    enum Failure: LocalizedError {
        case notAllowed
        case status(Int)
        case tooLarge
        case notPDF
        case locked
        case empty

        var errorDescription: String? {
            switch self {
            case .notAllowed: "The invoice link isn't one the app opens."
            case .status(let code): "Stripe answered with an error (\(code))."
            case .tooLarge: "The PDF is larger than the app opens."
            case .notPDF: "Stripe didn't send a PDF."
            case .locked: "The PDF is password protected, so the app can't show it."
            case .empty: "The PDF has no pages."
            }
        }
    }

    /// A link the app may fetch: HTTPS on Stripe's invoice host, default port, no user info, under `/invoice/`.
    static func validated(_ raw: String) -> URL? {
        guard !raw.isEmpty, let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == firstHost,
              components.port == nil, components.user == nil, components.password == nil,
              components.path.hasPrefix("/invoice/"),
              let url = components.url else { return nil }
        return url
    }

    /// Where a redirect may lead: HTTPS on a stripe.com host on the default port.
    static func allowsRedirect(to url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", url.port == nil, url.user == nil,
              let host = url.host?.lowercased() else { return false }
        return host == "stripe.com" || host.hasSuffix(".stripe.com")
    }

    /// No cookies, cache, stored credentials or shared headers, so nothing about the account or device is sent along.
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.httpAdditionalHeaders = [:]
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config, delegate: StripeOnlyRedirects(), delegateQueue: nil)
    }()

    /// Downloads to protected scratch, checks size and signature, reads it into memory and removes the file.
    static func fetch(_ url: URL) async throws -> Data {
        guard validated(url.absoluteString) != nil else { throw Failure.notAllowed }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/pdf", forHTTPHeaderField: "Accept")
        request.httpShouldHandleCookies = false
        let (location, response) = try await session.download(for: request)
        let file = try TransferScratch.adopt(location)
        defer { TransferScratch.remove(file) }
        guard let http = response as? HTTPURLResponse else { throw Failure.notPDF }
        guard allowsRedirect(to: http.url) else { throw Failure.notAllowed }
        guard (200 ..< 300).contains(http.statusCode) else { throw Failure.status(http.statusCode) }
        let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        guard type.isEmpty || type.hasPrefix("application/pdf") || type.hasPrefix("application/octet-stream") else {
            throw Failure.notPDF
        }
        if http.expectedContentLength > Int64(maxBytes) { throw Failure.tooLarge }
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0 else { throw Failure.notPDF }
        guard size <= maxBytes else { throw Failure.tooLarge }
        let data = try Data(contentsOf: file)
        guard data.starts(with: Data("%PDF-".utf8)) else { throw Failure.notPDF }
        return data
    }

    /// Removes every link, form action and widget, so nothing in the PDF opens a page or starts a payment.
    @MainActor
    static func disarm(_ document: PDFDocument) {
        for index in 0 ..< document.pageCount {
            guard let page = document.page(at: index) else { continue }
            for annotation in page.annotations {
                let type = annotation.type ?? ""
                if annotation.url != nil || annotation.action != nil || type == "Link" || type == "Widget" {
                    page.removeAnnotation(annotation)
                }
            }
        }
    }
}

/// Follows a redirect only to HTTPS on Stripe's own hosts.
private final class StripeOnlyRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard StripeInvoicePDF.allowsRedirect(to: request.url) else { return completionHandler(nil) }
        var next = request
        next.httpShouldHandleCookies = false
        next.setValue(nil, forHTTPHeaderField: "Authorization")
        next.setValue(nil, forHTTPHeaderField: "Cookie")
        completionHandler(next)
    }
}
