export type Compare<T> = (a: T, b: T) => number;

export const compare: Compare<any> = (a, b) => (a < b ? -1 : a > b ? 1 : 0);

export const reverse =
  <T>(by: Compare<T>): Compare<T> =>
  (a, b) =>
    by(b, a);
