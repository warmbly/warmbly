import { plans, usd } from './plans';

export const commissionPercent = 35;
export const defaultCustomers = 10;

export const affiliatePlans = plans.flatMap((plan) =>
  plan.price === null || plan.annual === null ? [] : [{
    name: plan.name,
    monthly: plan.price,
    yearly: plan.annual * 12,
  }],
);

const dollars = new Intl.NumberFormat('en-US', { style: 'currency', currency: 'USD' });
const money = (cents: number) => dollars.format(cents / 100);

export function earnings(plan: typeof affiliatePlans[number], customers: number, yearly: boolean) {
  const price = yearly ? plan.yearly : plan.monthly;
  const priceCents = Math.round(price * 100);
  const perCustomer = Math.round(priceCents * commissionPercent / 100);
  const payment = perCustomer * customers;
  const cumulative = Array.from({ length: 12 }, (_, i) => money(payment * (yearly ? 1 : i + 1)));
  return {
    perCustomer: money(perCustomer),
    breakdown: `${customers} × ${usd(price)} × ${commissionPercent}%`,
    amount: money(yearly ? perCustomer : payment),
    period: yearly ? 'per customer, earned once at checkout' : 'per month',
    total: cumulative[11],
    cumulative,
  };
}
