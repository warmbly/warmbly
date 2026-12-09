// A purchased mailbox's sign-in: the authenticator code its 2-Step Verification key gives (RFC 6238:
// HMAC-SHA1, 30-second steps, 6 digits), computed in the page so it stays current, and the CSV download.
import type { MailboxSignIn } from "@/lib/api/models/app/store/Store";

const ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";

/** The key's bytes: base32, case, spaces, dashes and padding ignored. Null when it is not base32. */
export function base32Bytes(secret: string): Uint8Array<ArrayBuffer> | null {
    const clean = secret.toUpperCase().replace(/[\s=-]/g, "");
    if (!clean) return null;
    const out: number[] = [];
    let bits = 0;
    let value = 0;
    for (const ch of clean) {
        const i = ALPHABET.indexOf(ch);
        if (i < 0) return null;
        value = (value << 5) | i;
        bits += 5;
        if (bits >= 8) {
            out.push((value >>> (bits - 8)) & 0xff);
            bits -= 8;
        }
    }
    return new Uint8Array(out);
}

/** The code at unix time `seconds`, and the second it stops being valid. */
export async function totpAt(secret: string, seconds: number): Promise<{ code: string; expiresAt: number } | null> {
    const key = base32Bytes(secret);
    if (!key?.length) return null;
    const step = Math.floor(seconds / 30);
    const msg = new ArrayBuffer(8);
    const view = new DataView(msg);
    view.setUint32(0, Math.floor(step / 2 ** 32));
    view.setUint32(4, step >>> 0);
    const k = await crypto.subtle.importKey("raw", key, { name: "HMAC", hash: "SHA-1" }, false, ["sign"]);
    const sum = new Uint8Array(await crypto.subtle.sign("HMAC", k, msg));
    const at = (i: number) => sum[i] ?? 0;
    const off = at(sum.length - 1) & 0x0f;
    const bin = ((at(off) & 0x7f) << 24) | (at(off + 1) << 16) | (at(off + 2) << 8) | at(off + 3);
    return { code: String(bin % 1_000_000).padStart(6, "0"), expiresAt: (step + 1) * 30 };
}

/** "482913" as "482 913", easier to read off and type. */
export function spacedCode(code: string): string {
    return code.length === 6 ? `${code.slice(0, 3)} ${code.slice(3)}` : code;
}

function cell(v: string | number | null | undefined): string {
    const s = v == null ? "" : String(v);
    return /[",\n\r]/.test(s) ? `"${s.replace(/"/g, '""')}"` : s;
}

/** One header row and one mailbox row, the columns sequencers import. */
export function signInCsv(s: MailboxSignIn): string {
    const row: [string, string | number | null | undefined][] = [
        ["email", s.email],
        ["username", s.username || s.email],
        ["password", s.password],
        ["app_password", s.app_password],
        ["totp_secret", s.totp_secret],
        ["imap_host", s.imap?.host],
        ["imap_port", s.imap?.port],
        ["smtp_host", s.smtp?.host],
        ["smtp_port", s.smtp?.port],
        ["login_url", s.login_url],
    ];
    return `${row.map(([k]) => k).join(",")}\n${row.map(([, v]) => cell(v)).join(",")}\n`;
}
