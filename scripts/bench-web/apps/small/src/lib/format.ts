const money = new Intl.NumberFormat('en-US', { style: 'currency', currency: 'USD' });

export const formatMoney = (cents: number): string => money.format(cents / 100);

export enum Status {
  Open = 'open',
  Paid = 'paid',
}

/** Nobody uses this one. */
export const unusedFormat = (value: number): string => `unused-format-${value}`;
