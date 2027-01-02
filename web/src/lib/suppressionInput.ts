// Reads a pasted suppression list. Mirrors internal/pkg/suppressvalue, which
// is still the authority: one bare address or one bare host per entry.

export type ParsedSuppression = { raw: string; value: string; kind: "email" | "domain" | "invalid" };

const DOMAIN = /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$/;
const MAIL_HOST = String.raw`(?:[\p{L}\p{M}\p{N}_-]+(?:\.[\p{L}\p{M}\p{N}_-]+)*|\[[0-9A-Za-z.:]+\])`;
const ATOM = String.raw`[^\s\p{Cc}\p{Cf}<>()\[\]",;:\\@.]+`;
const QUOTED_LOCAL = new RegExp(`^"(${ATOM}(?:\\.${ATOM})*)"(?=@)`, "u");
const EMAIL = new RegExp(`^${ATOM}(?:\\.${ATOM})*@${MAIL_HOST}$`, "u");
// Finds addresses written inside a display name or a comment.
const ADDRESS_LIKE = new RegExp(String.raw`(?<![^\s<>()\[\]",;:\\@])[^\s<>()\[\]",;:\\@]+@${MAIL_HOST}`, "gu");
const NAMED = /^([^<>]*)<\s*([^\s<>]+)\s*>/;

const CLOSING: Record<string, string> = { '"': '"', "(": ")", "<": ">" };

// The index of the character closing the one at `from`, or -1.
function closingIndex(line: string, from: number): number {
    const close = CLOSING[line[from]];
    if (!close) return -1;
    let depth = 1;
    for (let i = from + 1; i < line.length; i++) {
        if (line[i] === "\\" && close !== ">") i++;
        else if (line[i] === "(" && close === ")") depth++;
        else if (line[i] === close && --depth === 0) return i;
    }
    return -1;
}

// Splits a line on commas, semicolons and tabs outside quotes, comments and
// angle brackets, and after each `<address>`.
function splitLine(line: string): string[] {
    const out: string[] = [];
    let current = "";
    // Openers with nothing closing them later on the line, so each is searched for once.
    const unclosed = new Set<string>();
    const flush = () => {
        if (current.trim()) out.push(current.trim());
        current = "";
    };
    for (let i = 0; i < line.length; i++) {
        const end = unclosed.has(line[i]) ? -1 : closingIndex(line, i);
        if (end < 0 && CLOSING[line[i]]) unclosed.add(line[i]);
        if (end > 0) {
            current += line.slice(i, end + 1);
            if (line[i] === "<" && !/^\s*\(/.test(line.slice(end + 1))) flush();
            i = end;
        } else if (/[,;\t]/.test(line[i])) {
            flush();
        } else {
            current += line[i];
        }
    }
    flush();
    return out;
}

// Check encoded display names before discarding them and submitting only the bare address.
function decodeWords(text: string): string {
    return text.replace(/\?=\s+(?==\?)/g, "?=").replace(/=\?([^?\s]+)\?([bq])\?([^?\s]*)\?=/gi, (word, charset: string, encoding: string, data: string) => {
        try {
            const bytes = encoding.toLowerCase() === "b"
                ? atob(data)
                : data.replace(/_/g, " ").replace(/=([0-9a-f]{2})/gi, (_, hex: string) => String.fromCharCode(parseInt(hex, 16)));
            if (charset.toLowerCase() === "iso-8859-1") return bytes;
            return new TextDecoder().decode(Uint8Array.from(bytes, (c) => c.charCodeAt(0)));
        } catch {
            return word;
        }
    });
}

function classify(raw: string): ParsedSuppression {
    const bare = raw.replace(/^@/, "");
    const lower = bare.toLowerCase();
    if (!bare.includes("@")) return { raw, value: lower, kind: DOMAIN.test(lower) ? "domain" : "invalid" };
    const named = NAMED.exec(bare);
    const mailbox = named?.[0] ?? bare.split("(", 1)[0].trimEnd();
    const comment = bare.slice(mailbox.length).trimStart();
    if (comment && (comment[0] !== "(" || closingIndex(comment, 0) !== comment.length - 1)) return { raw, value: lower, kind: "invalid" };
    // "jane"@acme.com is jane@acme.com; quotes the address needs stay, and are refused.
    const address = (named?.[2] ?? mailbox).toLowerCase().replace(QUOTED_LOCAL, "$1");
    // A value naming a second address does not say which one to suppress.
    if (!EMAIL.test(address)) return { raw, value: lower, kind: "invalid" };
    const target = address.replace(/^'+/, "");
    const texts = [lower];
    for (const label of [named?.[1], comment]) {
        if (label?.includes("=?")) texts.push(decodeWords(label).toLowerCase());
    }
    const others = texts.some((text) => (text.match(ADDRESS_LIKE) ?? []).some((a) => a.replace(/^'+/, "") !== target));
    const quotedName = !named || /^(?:"(?:[^"\\]|\\.)*"|[^"]*)$/.test(named[1].trim());
    if (others || !quotedName) return { raw, value: lower, kind: "invalid" };
    return { raw, value: address, kind: "email" };
}

function entriesIn(line: string): string[] {
    return splitLine(line).flatMap((part) => {
        // A spreadsheet cell copied with its quotes.
        if (part.length > 2 && part[0] === '"' && closingIndex(part, 0) === part.length - 1) return entriesIn(part.slice(1, -1));
        // Without a name to keep together, spaces separate entries too.
        return /[<("]/.test(part) ? [part] : part.split(/\s+/);
    });
}

export function parseSuppressionInput(raw: string): ParsedSuppression[] {
    const seen = new Set<string>();
    const out: ParsedSuppression[] = [];
    for (const entry of raw.split(/[\r\n]+/).flatMap(entriesIn)) {
        const parsed = classify(entry);
        if (!parsed.value || seen.has(parsed.value)) continue;
        seen.add(parsed.value);
        out.push(parsed);
    }
    return out;
}
