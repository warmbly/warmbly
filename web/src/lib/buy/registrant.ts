// The domain registrant: prefilled from billing and the account, saved quietly, asked for only where it has gaps.
// The phone and country are taken as people write them and saved as the registry wants them: +CC.NUMBER and an ISO code.
import { parsePhoneNumberFromString, type CountryCode } from "libphonenumber-js";
import type { Registrant } from "@/lib/api/models/app/store/Store";

export type RegistrantField = keyof Registrant;

export const REGISTRANT_FIELDS: RegistrantField[] = [
    "first_name",
    "last_name",
    "organization",
    "email",
    "phone",
    "address1",
    "address2",
    "city",
    "state",
    "postal_code",
    "country",
];

export const REQUIRED_FIELDS: RegistrantField[] = ["first_name", "last_name", "email", "phone", "address1", "city", "postal_code", "country"];

export function blankRegistrant(seed?: Partial<Registrant>): Registrant {
    return {
        first_name: "",
        last_name: "",
        organization: "",
        email: "",
        phone: "",
        address1: "",
        address2: "",
        city: "",
        state: "",
        postal_code: "",
        country: "",
        ...seed,
    };
}

/** Field -> what is wrong with it. Empty when the registrant can be sent. */
export function registrantProblems(r: Registrant): Partial<Record<RegistrantField, string>> {
    const out: Partial<Record<RegistrantField, string>> = {};
    for (const f of REQUIRED_FIELDS) if (!r[f].trim()) out[f] = "Required";
    if (r.email.trim() && !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(r.email.trim())) out.email = "Enter an email address.";
    if (r.phone.trim() && !STORED_PHONE.test(r.phone.trim())) {
        const p = checkPhone(r.phone, r.country);
        if (!p.ok) out.phone = p.error;
    }
    if (r.country.trim() && !normalizeCountry(r.country)) out.country = "Choose a country.";
    return out;
}

export function registrantComplete(r: Registrant | null | undefined): boolean {
    return !!r && Object.keys(registrantProblems(r)).length === 0;
}

/** The registrant as the registry takes it: the phone in +CC.NUMBER and the country as its ISO code. */
export function registrantForSave(r: Registrant): Registrant {
    const p = STORED_PHONE.test(r.phone.trim()) ? null : checkPhone(r.phone, r.country);
    return { ...r, phone: p?.ok ? p.stored : r.phone.trim(), country: normalizeCountry(r.country) || r.country.trim() };
}

/** The registrant as the form shows it: a readable phone and a known country. */
export function registrantForForm(r: Registrant): Registrant {
    return { ...r, phone: r.phone && displayPhone(r.phone), country: normalizeCountry(r.country) };
}

// ---- country ----

/** ISO 3166-1 alpha-2, every code the registry form accepts. */
export const ISO_COUNTRIES =
    "AD AE AF AG AI AL AM AO AQ AR AS AT AU AW AX AZ BA BB BD BE BF BG BH BI BJ BL BM BN BO BQ BR BS BT BV BW BY BZ CA CC CD CF CG CH CI CK CL CM CN CO CR CU CV CW CX CY CZ DE DJ DK DM DO DZ EC EE EG EH ER ES ET FI FJ FK FM FO FR GA GB GD GE GF GG GH GI GL GM GN GP GQ GR GS GT GU GW GY HK HM HN HR HT HU ID IE IL IM IN IO IQ IR IS IT JE JM JO JP KE KG KH KI KM KN KP KR KW KY KZ LA LB LC LI LK LR LS LT LU LV LY MA MC MD ME MF MG MH MK ML MM MN MO MP MQ MR MS MT MU MV MW MX MY MZ NA NC NE NF NG NI NL NO NP NR NU NZ OM PA PE PF PG PH PK PL PM PN PR PS PT PW PY QA RE RO RS RU RW SA SB SC SD SE SG SH SI SJ SK SL SM SN SO SR SS ST SV SX SY SZ TC TD TF TG TH TJ TK TL TM TN TO TR TT TV TW TZ UA UG UM US UY UZ VA VC VE VG VI VN VU WF WS YE YT ZA ZM ZW".split(
        " ",
    );

const ISO = new Set(ISO_COUNTRIES);
/** Codes people use that ISO does not. */
const ALIASES: Record<string, string> = { UK: "GB" };
/** Other names a country is searched by. */
const EXTRA_KEYWORDS: Record<string, string[]> = {
    GB: ["UK", "Great Britain", "Britain", "England", "Scotland", "Wales", "Northern Ireland"],
    US: ["USA", "United States of America", "America"],
    AE: ["UAE"],
    NL: ["Holland"],
    CZ: ["Czech Republic"],
    TR: ["Turkey"],
};

let displayNames: Intl.DisplayNames | null | undefined;
/** "HU" -> "Hungary", or the code itself where the browser has no names. */
export function countryName(code: string): string {
    if (displayNames === undefined) {
        try {
            displayNames = new Intl.DisplayNames(["en"], { type: "region" });
        } catch {
            displayNames = null;
        }
    }
    return displayNames?.of(code) ?? code;
}

/** "uk" -> "GB", "hu" -> "HU"; "" when it is not a country the registry accepts. */
export function normalizeCountry(v: string | null | undefined): string {
    const c = (v ?? "").trim().toUpperCase();
    const iso = ALIASES[c] ?? c;
    return ISO.has(iso) ? iso : "";
}

export interface CountryOption {
    code: string;
    name: string;
    /** Lower-case, accent-free words it is found by: its name, its code and common aliases. */
    keywords: string[];
}

const fold = (s: string) => s.normalize("NFD").replace(/[\u0300-\u036f]/g, "").toLowerCase();

let options: CountryOption[] | undefined;
/** Every country by name, A to Z. */
export function countryOptions(): CountryOption[] {
    options ??= ISO_COUNTRIES.map((code) => {
        const name = countryName(code);
        return { code, name, keywords: [code, name, ...(EXTRA_KEYWORDS[code] ?? [])].map(fold) };
    }).sort((a, b) => a.name.localeCompare(b.name, "en"));
    return options;
}

/** The countries a search finds: an exact code or alias first, then names that start with it, then the rest that contain it. */
export function searchCountries(query: string): CountryOption[] {
    const q = fold(query.trim());
    const all = countryOptions();
    if (!q) return all;
    const rank = (o: CountryOption) => (o.keywords.some((k) => k === q) ? 0 : o.keywords.some((k) => k.startsWith(q)) ? 1 : o.keywords.some((k) => k.includes(q)) ? 2 : 3);
    return all
        .map((o) => ({ o, r: rank(o) }))
        .filter((x) => x.r < 3)
        .sort((a, b) => a.r - b.r)
        .map((x) => x.o);
}

// ---- phone ----

/** The registry's form, which the server also accepts as is. */
const STORED_PHONE = /^\+\d{1,3}\.\d{4,14}$/;
export const PHONE_EXAMPLE = "+44 20 7123 4567";

export type PhoneCheck = { ok: true; stored: string; display: string } | { ok: false; error: string };

/**
 * Reads a phone number as people type it ("+44 20 7123 4567", "0044 20 7123 4567", "+1 (415) 555-0100", or a
 * national number when the country is known) and gives the registry's form ("+44.2071234567") and a readable one.
 */
export function checkPhone(input: string, country?: string): PhoneCheck {
    let t = input.trim();
    if (!t) return { ok: false, error: "Enter a phone number." };
    if (t.startsWith("00")) t = `+${t.slice(2)}`;
    const region = normalizeCountry(country);
    const p = parsePhoneNumberFromString(t, region ? (region as CountryCode) : undefined);
    if (!p) {
        return {
            ok: false,
            error: t.startsWith("+") || region ? `That is not a phone number. Write it like ${PHONE_EXAMPLE}.` : `Add the country code, like ${PHONE_EXAMPLE}.`,
        };
    }
    if (!p.isValid()) {
        const where = p.country ? `${countryName(p.country)} ` : "";
        return { ok: false, error: `That is not a valid ${where}number. Check the digits and the country code.` };
    }
    return { ok: true, stored: `+${p.countryCallingCode}.${p.nationalNumber}`, display: p.formatInternational() };
}

/** A saved phone as people read it: "+44.2071234567" -> "+44 20 7123 4567". */
export function displayPhone(stored: string): string {
    const c = checkPhone(stored);
    return c.ok ? c.display : stored;
}

export const REGISTRANT_LABELS: Record<RegistrantField, string> = {
    first_name: "First name",
    last_name: "Last name",
    organization: "Company",
    email: "Email",
    phone: "Phone",
    address1: "Street address",
    address2: "Apartment, suite",
    city: "City",
    state: "State or region",
    postal_code: "Postal code",
    country: "Country",
};

/** The fields the registry still needs, in form order: what is missing or malformed, plus what the server refused. */
export function registrantGaps(r: Registrant, refused: readonly RegistrantField[] = []): RegistrantField[] {
    const problems = registrantProblems(r);
    return REGISTRANT_FIELDS.filter((f) => problems[f] !== undefined || refused.includes(f));
}
