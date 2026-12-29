import { describe, expect, it } from "vitest";
import type { QuotePayment } from "@/lib/api/models/app/store/Store";
import { autoReloadLine, balanceLine, monthlyLine, payBlocker, payChecklist, payLabel, paymentPlan, shortfall, shortfallLine, withTopUp, type PayGate } from "./checkout";

const visa = { brand: "visa", last4: "4242" };
const clear: PayGate = { cartIssue: null, planNeeded: false, canPay: true, registrantMissing: false, quoteProblem: null };

describe("checkout summary", () => {
    it("places the order where nothing is charged, pays from the balance, and tops it up first when short", () => {
        expect(payLabel({ metered: false, due: 53_670_000, add: 0 })).toBe("Place order · $53.67");
        expect(payLabel({ metered: false, due: null, add: 0 })).toBe("Place order");
        expect(payLabel({ metered: true, due: null, add: 0 })).toBe("Pay");
        expect(payLabel({ metered: true, due: 7_900_000, add: 0 })).toBe("Pay $7.90 from balance");
        expect(payLabel({ metered: true, due: 53_670_000, add: 60_000_000 })).toBe("Add $60 and pay");
    });

    it("explains the first thing that stops paying, in the order a buyer fixes them", () => {
        expect(payBlocker(clear)).toBeNull();
        expect(payBlocker({ ...clear, cartIssue: "Add at least one domain to continue.", canPay: false })).toBe("Add at least one domain to continue.");
        expect(payBlocker({ ...clear, planNeeded: true, canPay: false })).toMatch(/plan/);
        expect(payBlocker({ ...clear, canPay: false, registrantMissing: true })).toMatch(/Manage billing/);
        expect(payBlocker({ ...clear, registrantMissing: true })).toMatch(/registrant/);
        expect(payBlocker({ ...clear, quoteProblem: "That domain was just taken. Pick another one." })).toMatch(/taken/);
    });

    it("takes the months after from the balance", () => {
        expect(monthlyLine(9_000_000, true)).toBe("Then $9/mo, from your balance");
        expect(monthlyLine(9_000_000, false)).toBeNull();
    });

    it("shows a minimum card charge as money added to the balance, and the button charges the card's amount", () => {
        const p: QuotePayment = {
            balance_micros: 0, from_balance_micros: 0, card_charge_micros: 10_000_000, card: visa, needs_payment_method: false,
            balance_after_micros: 7_000_000, auto_reload: { enabled: false, threshold_micros: 3_000_000, amount_micros: 10_000_000, store_managed: true },
        };
        const plan = paymentPlan(p, 0, 3_000_000);
        expect(balanceLine(plan, 3_000_000)).toBe("Adds $10.00 to your balance · $3.00 used now, $7.00 left for next month");
        const short = shortfall(plan, 0, 3_000_000)!;
        expect(shortfallLine(short, visa)).toBe("Your balance is short by $3.00. Add $10 and the order goes through at once, leaving $7.00 on your balance. Charged to Visa •••• 4242.");
        expect(shortfallLine(short, null)).toMatch(/Stripe takes your card on its own secure page/);
        expect(payLabel({ metered: true, due: 3_000_000, add: short.add })).toBe("Add $10 and pay");
        expect(autoReloadLine({ kind: "offer", amount: plan.autoReload!.amount, threshold: plan.autoReload!.threshold })).toBe("Keep my balance topped up · add at least $10.00 when my added funds fall below $3.00 (+3% processing fee).");
        expect(autoReloadLine({ kind: "on", amount: 10_000_000, threshold: 3_000_000 })).toBe("Balance tops up by $10.00 (+3% processing fee) when it falls below $3.00");
        // Rounding the card charge up to a preset leaves the difference on the balance.
        const rounded = withTopUp(plan, 100_000_000, 3_000_000);
        expect(shortfallLine(shortfall(rounded, 0, 3_000_000)!, visa)).toBe(
            "Your balance is short by $3.00. Add $100 and the order goes through at once, leaving $97.00 on your balance. Visa •••• 4242 is charged $103.00, with the 3% processing fee.",
        );
        expect(withTopUp(plan, 5_000_000, 3_000_000)).toBe(plan);
    });

    it("pays from the balance with no card when it covers the order", () => {
        const p: QuotePayment = { balance_micros: 50_000_000, from_balance_micros: 7_900_000, card_charge_micros: 0, card: null, needs_payment_method: false };
        const plan = paymentPlan(p, 50_000_000, 7_900_000);
        expect(plan.balanceCovers).toBe(true);
        expect(balanceLine(plan, 7_900_000)).toBe("Paid from your balance ($42.10 left)");
        expect(shortfall(plan, 50_000_000, 7_900_000)).toBeNull();
        // Before a quote, the balance on hand is the estimate.
        expect(paymentPlan(undefined, 50_000_000, 7_900_000).balanceCovers).toBe(true);
        expect(paymentPlan(undefined, 1_000_000, 7_900_000)).toMatchObject({ balanceCovers: false, cardCharge: 6_900_000 });
    });

    it("leaves nothing on the balance when the top-up is exactly what is due", () => {
        const p: QuotePayment = { balance_micros: 0, from_balance_micros: 0, card_charge_micros: 7_900_000, card: visa, needs_payment_method: false };
        expect(shortfallLine(shortfall(paymentPlan(p, 0, 7_900_000), 0, 7_900_000)!, visa)).toBe("Your balance is short by $7.90. Add $7.90 and the order goes through at once. Charged to Visa •••• 4242.");
    });
});

describe("payChecklist", () => {
    const ok = { hasDomain: true, sendersOk: true, addressesOk: true, forwardOk: true, registrantOk: null };

    it("lists what the order needs and ticks each off", () => {
        expect(payChecklist({ ...ok, hasDomain: false }).map((s) => [s.label, s.done])).toEqual([
            ["Add a domain", false],
            ["Name every sender", true],
        ]);
        expect(payChecklist({ ...ok, registrantOk: false }).map((s) => [s.key, s.done])).toEqual([
            ["domain", true],
            ["senders", true],
            ["registrant", false],
        ]);
    });

    it("shows address and forward fixes only while one is needed", () => {
        expect(payChecklist(ok).some((s) => s.key === "addresses" || s.key === "forward")).toBe(false);
        expect(payChecklist({ ...ok, addressesOk: false, forwardOk: false }).filter((s) => !s.done).map((s) => s.key)).toEqual(["addresses", "forward"]);
    });
});
