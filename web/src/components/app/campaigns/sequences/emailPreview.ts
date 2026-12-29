// Shared email-template helpers: plain-text derivation, a faithful client-side
// model of the documented send-time render subset ({{variables}}, conditionals,
// spintax), and a malformed-template heuristic. Used by the step composer and
// the A/B variant editor so both preview and validate content identically.

// The standard merge fields and their sample values live in one catalog
// (@/lib/templateVars); imported for local use (renderPreview's default context)
// and re-exported so existing imports keep working.
import { VARIABLES, SAMPLE, HTML_CHUNK_RE, previewField } from "@/lib/templateVars";
export { VARIABLES, SAMPLE };

// Derive plain text from the editor HTML so both alternatives ship populated.
//
// `links` is on because the text/plain half of an email is unusable without the
// destinations, and off for text that will be fed back into an editor: an
// autolinked "x.test" whose href is "http://x.test" would gain the address on
// every round trip and grow a tail (the AI-block prompt is stored that way).
export function htmlToPlain(html: string, { links = true }: { links?: boolean } = {}): string {
    const withBreaks = html
        // An image has no text of its own, so the plain-text alternative would
        // silently lose whatever it carried. Its alt text stands in for it.
        .replace(/<img\b[^>]*>/gi, (tag) => {
            const alt = tag.match(/\balt\s*=\s*"([^"]*)"/i) ?? tag.match(/\balt\s*=\s*'([^']*)'/i);
            const text = (alt?.[1] ?? "").trim();
            return text ? `[${text}]` : "";
        })
        .replace(/<\s*br\s*\/?>/gi, "\n")
        .replace(/<\/\s*(p|div|h[1-6]|li|tr)\s*>/gi, "\n");
    if (typeof DOMParser === "undefined") return withBreaks.replace(/<[^>]+>/g, "");
    // DOMParser builds an inert document. Assigning innerHTML on a live
    // element instead would fetch every src and fire every onerror in the
    // body, which for a pasted HTML email is someone else's markup.
    const doc = new DOMParser().parseFromString(withBreaks, "text/html");
    // A <style> block's CSS is text to textContent, so without this the whole
    // stylesheet of a designed email became the plain-text alternative. A
    // hidden preheader is written to be read once, in the inbox list.
    doc.querySelectorAll("style, script, title, noscript, template, [hidden]").forEach((el) => el.remove());
    doc.querySelectorAll<HTMLElement>("[style]").forEach((el) => {
        if (/display\s*:\s*none/i.test(el.getAttribute("style") ?? "")) el.remove();
    });
    // A link's destination is the only way the text-only half of the email can
    // be followed, and a button or a linked image is nothing but its
    // destination. This is what the server renders for a body written in HTML
    // (internal/pkg/mailhtml), so the two halves agree.
    if (links) {
        doc.querySelectorAll("a[href]").forEach((a) => {
            const href = (a.getAttribute("href") ?? "").trim();
            // A merge token resolves per recipient and is not an address yet.
            if (!/^(https?:|mailto:)/i.test(href)) return;
            const label = (a.textContent ?? "").replace(/\s+/g, " ").trim();
            if (!label) a.textContent = href;
            else if (label !== href && `mailto:${label}` !== href) a.append(` (${href})`);
        });
    }
    return (doc.body.textContent || "").replace(/[ \t]+/g, " ").replace(/\n{3,}/g, "\n\n").trim();
}

// promptToHtml wraps a plain template string (a stored AI-block instruction) into
// editor HTML: each line becomes a paragraph and the text is escaped. The editor
// then upgrades any {{.Field}} tokens into chips itself, so this only needs to
// produce safe paragraph HTML. htmlToPlain is the inverse on the way back out.
export function promptToHtml(text: string): string {
    if (!text.trim()) return "";
    const esc = (s: string) => s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
    return text
        .split(/\r?\n/)
        .map((line) => `<p>${line ? esc(line) : "<br>"}</p>`)
        .join("");
}

type PreviewCtx = Record<string, string>;
const truthy = (v: string | undefined): boolean => v !== undefined && v !== "";

function splitGroups(s: string): string[] {
    const out: string[] = [];
    let depth = 0;
    let cur = "";
    for (const ch of s) {
        if (ch === "(") {
            if (depth === 0 && cur.trim()) {
                out.push(cur.trim());
                cur = "";
            }
            depth++;
            cur += ch;
        } else if (ch === ")") {
            depth--;
            cur += ch;
            if (depth === 0) {
                out.push(cur.trim());
                cur = "";
            }
        } else if (ch === " " && depth === 0) {
            if (cur.trim()) out.push(cur.trim());
            cur = "";
        } else {
            cur += ch;
        }
    }
    if (cur.trim()) out.push(cur.trim());
    return out.filter(Boolean);
}

function evalCond(expr: string, ctx: PreviewCtx): boolean {
    expr = expr.trim();
    // `not <expr>` — negate recursively (so `not (eq .X "v")` composes). The
    // builder emits this for the "is empty" operator; without it the client
    // preview always took the wrong branch.
    const notM = expr.match(/^not\s+([\s\S]+)$/);
    if (notM) return !evalCond(notM[1].replace(/^\(|\)$/g, ""), ctx);
    // Fields may contain spaces/dashes (custom fields), so widen the class.
    let m = expr.match(/^eq\s+\.([A-Za-z0-9_ .-]+?)\s+"([^"]*)"$/);
    if (m) return (ctx[m[1]] ?? "") === m[2];
    m = expr.match(/^ne\s+\.([A-Za-z0-9_ .-]+?)\s+"([^"]*)"$/);
    if (m) return (ctx[m[1]] ?? "") !== m[2];
    const logical = expr.match(/^(and|or)\s+(.*)$/s);
    if (logical) {
        const vals = splitGroups(logical[2]).map((p) => evalCond(p.replace(/^\(|\)$/g, ""), ctx));
        return logical[1] === "and" ? vals.every(Boolean) : vals.some(Boolean);
    }
    m = expr.match(/^\.([A-Za-z0-9_ .-]+)$/);
    if (m) return truthy(ctx[m[1]]);
    return false;
}

function renderConditionals(s: string, ctx: PreviewCtx): string {
    const open = s.match(/\{\{\s*if\s+([^}]+?)\s*\}\}/);
    if (!open || open.index === undefined) return s;
    const start = open.index;
    const tokenRe = /\{\{\s*(if\s+[^}]+?|else\s+if\s+[^}]+?|else|end)\s*\}\}/g;
    tokenRe.lastIndex = start;
    let depth = 0;
    let endIdx = -1;
    let endLen = 0;
    const branches: { cond: string | null; from: number; bodyStart: number }[] = [];
    let m: RegExpExecArray | null;
    while ((m = tokenRe.exec(s))) {
        const kind = m[1];
        if (kind.startsWith("if")) {
            depth++;
            if (depth === 1) branches.push({ cond: kind.slice(2).trim(), from: m.index, bodyStart: tokenRe.lastIndex });
        } else if (depth === 1 && kind.startsWith("else if")) {
            branches[branches.length - 1].from = m.index;
            branches.push({ cond: kind.slice(7).trim(), from: m.index, bodyStart: tokenRe.lastIndex });
        } else if (depth === 1 && kind === "else") {
            branches[branches.length - 1].from = m.index;
            branches.push({ cond: null, from: m.index, bodyStart: tokenRe.lastIndex });
        } else if (kind === "end") {
            depth--;
            if (depth === 0) {
                endIdx = m.index;
                endLen = m[0].length;
                break;
            }
        }
    }
    if (endIdx < 0) return s;
    let chosen = "";
    for (let i = 0; i < branches.length; i++) {
        const b = branches[i];
        const bodyEnd = i + 1 < branches.length ? branches[i + 1].from : endIdx;
        if (b.cond === null || evalCond(b.cond, ctx)) {
            chosen = renderConditionals(s.slice(b.bodyStart, bodyEnd), ctx);
            break;
        }
    }
    return renderConditionals(s.slice(0, start), ctx) + chosen + renderConditionals(s.slice(endIdx + endLen), ctx);
}

export function renderPreview(s: string, ctx: PreviewCtx = SAMPLE): string {
    // This local fallback shows the first option. The server preview uses the actual draw.
    let out = s.replace(/\{\{\s*(if\s+|else\s+if\s+)?((?:contact|sender)(?:\.[A-Za-z0-9_]+)+)\s*(?:\|([^{}|]*))?\s*\}\}/g,
        (raw, prefix: string | undefined, field: string, fallback?: string) => {
            const key = previewField(field);
            if (prefix) return "{{" + prefix + "." + key + "}}";
            if (fallback?.startsWith(" ")) return raw;
            const name = field === "contact.fullName" ? [ctx.FirstName, ctx.LastName].filter(Boolean).join(" ") : ctx[key];
            return name || fallback || "";
        });
    out = renderConditionals(out, ctx);
    for (let i = 0; i < 12 && out.includes("{{spin:"); i++) {
        const next = out.replace(/\{\{spin:(?:\[[0-9]+\])?([^{}|]*)\|[^{}]*\}\}/g, "$1");
        if (next === out) break;
        out = next;
    }
    out = out.replace(
        /\{\{\s*\.([A-Za-z0-9_ .-]+?)\s*(?:\|\s*default\s+"([^"]*)")?\s*\}\}/g,
        (_, k: string, fallback?: string) => ctx[k] || fallback || "",
    );
    out = out.replace(/\{([^{}|]+(?:\|[^{}]+)+)\}/g, (_, g: string) => g.split("|")[0]);
    return out;
}

// linkifyUnsubscribe mirrors the send path (internal/tasks/optout.go): the
// unsubscribe variable resolves to a signed URL a recipient should never have
// to read, so a loose one in the body becomes an anchor. Only the local
// fallback preview needs this; a server preview arrives already linkified. An
// occurrence the author put in their own <a href> sits inside a tag and is
// left alone, and one used as an anchor's text becomes that anchor's label.
export function linkifyUnsubscribe(html: string, url: string = SAMPLE.UnsubscribeLink, text = "Unsubscribe"): string {
    if (!url || !html.includes(url)) return html;
    let depth = 0;
    return html.replace(HTML_CHUNK_RE, (chunk) => {
        if (chunk.startsWith("<")) {
            if (/^<a[\s/>]/i.test(chunk)) depth++;
            else if (/^<\/a[\s>]/i.test(chunk)) depth = Math.max(0, depth - 1);
            return chunk;
        }
        return chunk.split(url).join(depth > 0 ? text : `<a href="${url}">${text}</a>`);
    });
}

// templateIssue returns a friendly message when a template is obviously
// malformed (an {{if}} without a matching {{end}}, or vice versa).
export function templateIssue(s: string): string | null {
    const ifs = (s.match(/\{\{\s*if\b/g) || []).length;
    const ends = (s.match(/\{\{\s*end\s*\}\}/g) || []).length;
    if (ifs > ends) return "An {{if}} is missing its {{end}}.";
    if (ends > ifs) return "There's an {{end}} with no matching {{if}}.";
    return null;
}
