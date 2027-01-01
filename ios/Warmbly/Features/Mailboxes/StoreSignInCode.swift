import CryptoKit
import SwiftUI

/// RFC 6238 codes from a 2-Step Verification key, as `web/src/lib/buy/signIn.ts` computes them.
enum StoreTOTP {
    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")

    /// The key's bytes: base32, case, spaces, dashes and padding ignored. Nil when it is not base32.
    static func keyBytes(_ secret: String) -> [UInt8]? {
        var bytes: [UInt8] = []
        var value: UInt32 = 0
        var bits = 0
        for ch in secret.uppercased() where !" \t\n-=".contains(ch) {
            guard let index = alphabet.firstIndex(of: ch) else { return nil }
            value = (value << 5) | UInt32(index)
            bits += 5
            if bits >= 8 {
                bytes.append(UInt8((value >> UInt32(bits - 8)) & 0xFF))
                bits -= 8
            }
            value &= (1 << UInt32(bits)) - 1
        }
        return bytes.isEmpty ? nil : bytes
    }

    /// The six-digit code at `date` (HMAC-SHA1, 30-second steps) and when it stops being valid.
    static func code(_ key: [UInt8], at date: Date) -> (code: String, expires: Date) {
        let step = UInt64(max(0, date.timeIntervalSince1970) / 30)
        let counter = withUnsafeBytes(of: step.bigEndian) { Data($0) }
        let mac = Array(HMAC<Insecure.SHA1>.authenticationCode(for: counter, using: SymmetricKey(data: key)))
        let offset = Int(mac[mac.count - 1] & 0x0F)
        let binary = (UInt32(mac[offset] & 0x7F) << 24) | (UInt32(mac[offset + 1]) << 16)
            | (UInt32(mac[offset + 2]) << 8) | UInt32(mac[offset + 3])
        let digits = String(binary % 1_000_000)
        let code = String(repeating: "0", count: max(0, 6 - digits.count)) + digits
        return (code, Date(timeIntervalSince1970: TimeInterval((step + 1) * 30)))
    }

    /// "482913" as "482 913", easier to read off and type.
    static func spaced(_ code: String) -> String {
        code.count == 6 ? "\(code.prefix(3)) \(code.suffix(3))" : code
    }
}

/// 2-Step Verification code from the key while in front, or the server's until it expires; never offered unless current.
struct StoreTOTPCodeRow: View {
    let key: String
    let serverCode: String
    let serverExpiry: String

    @Environment(\.scenePhase) private var phase

    var body: some View {
        if phase == .active {
            // Ticks only while visible and in front; nothing runs in the background.
            TimelineView(.periodic(from: .now, by: 1)) { context in
                row(at: context.date)
            }
        } else {
            row(label: "Current code", value: "••• •••", detail: "Hidden while the app isn't in front.", copy: nil)
        }
    }

    @ViewBuilder private func row(at now: Date) -> some View {
        if let bytes = StoreTOTP.keyBytes(key) {
            let current = StoreTOTP.code(bytes, at: now)
            let left = max(1, Int(current.expires.timeIntervalSince(now).rounded(.up)))
            row(label: "Current code", value: StoreTOTP.spaced(current.code),
                detail: "A new code in \(left) s, the same one an authenticator app shows.", copy: current.code)
        } else if !serverCode.isEmpty, let expires = StoreText.parse(serverExpiry) {
            if now < expires {
                let left = max(1, Int(expires.timeIntervalSince(now).rounded(.up)))
                row(label: "Current code", value: StoreTOTP.spaced(serverCode),
                    detail: "Stops working in \(left) s.", copy: serverCode)
            } else {
                row(label: "Code expired", value: nil,
                    detail: "The code given with this sign-in no longer works. Show the sign-in again for a new one.", copy: nil)
            }
        } else if !serverCode.isEmpty {
            row(label: "Code not shown", value: nil,
                detail: "The server didn't say how long its code lasts, so it may already have stopped working. Use an authenticator app with the key instead.", copy: nil)
        }
    }

    private func row(label: String, value: String?, detail: String, copy: String?) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.caption).foregroundStyle(WTheme.inkSecondary)
                if let value {
                    Text(value)
                        .font(.title3.monospaced().weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(WTheme.ink)
                        .contentTransition(.numericText())
                }
                Text(detail).font(.caption).foregroundStyle(WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if let copy { StoreCopyButton(label: "Code", value: copy, secret: true) }
        }
        .privacySensitive()
        .accessibilityElement(children: .combine)
    }
}

/// The one-account sign-in file the dashboard downloads, same columns, values kept exactly.
enum StoreSignInCSV {
    static let filename = "mailbox-sign-in.csv"

    private static func rows(_ s: WorkspaceDocument) -> [(String, String)] {
        let imap = s.object("imap")
        let smtp = s.object("smtp")
        return [
            ("email", s.text("email")),
            ("username", s.text("username").isEmpty ? s.text("email") : s.text("username")),
            ("password", s.text("password")),
            ("app_password", s.text("app_password")),
            ("totp_secret", s.text("totp_secret")),
            ("imap_host", imap.text("host")),
            ("imap_port", imap.text("port")),
            ("smtp_host", smtp.text("host")),
            ("smtp_port", smtp.text("port")),
            ("login_url", s.text("login_url")),
        ]
    }

    /// Every field quoted (RFC 4180, CRLF rows), so commas, quotes and line breaks stay inside their cell.
    static func data(_ s: WorkspaceDocument) -> Data {
        let fields = rows(s)
        let cell: (String) -> String = { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        let text = fields.map { cell($0.0) }.joined(separator: ",") + "\r\n"
            + fields.map { cell($0.1) }.joined(separator: ",") + "\r\n"
        return Data(text.utf8)
    }

    /// Whether a spreadsheet could read a value as a formula; values are saved unchanged either way.
    static func formulaLike(_ s: WorkspaceDocument) -> Bool {
        rows(s).contains { _, value in
            guard let first = value.unicodeScalars.first else { return false }
            return "=+-@\t\r".unicodeScalars.contains(first)
        }
    }
}
