import { compare, type Compare } from './shared/compare';
import { invariant } from './shared/invariant';

export function groupBy<T, K extends PropertyKey>(list: T[], key: (item: T) => K): Record<K, T[]> {
  const groups = {} as Record<K, T[]>;
  for (const item of list) (groups[key(item)] ??= []).push(item);
  return groups;
}

export function chunk<T>(list: T[], size: number): T[][] {
  invariant(size > 0, 'size has to be positive');
  const chunks: T[][] = [];
  for (let i = 0; i < list.length; i += size) chunks.push(list.slice(i, i + size));
  return chunks;
}

export const sorted = <T>(list: T[], by: Compare<T> = compare): T[] => [...list].sort(by);

export class LruMap<K, V> {
  #entries = new Map<K, V>();
  constructor(readonly limit: number) {
    invariant(limit > 0, 'limit has to be positive');
  }
  get(key: K): V | undefined {
    const value = this.#entries.get(key);
    if (value !== undefined) this.set(key, value);
    return value;
  }
  set(key: K, value: V): void {
    this.#entries.delete(key);
    this.#entries.set(key, value);
    if (this.#entries.size > this.limit) this.#entries.delete(this.#entries.keys().next().value!);
  }
  get size(): number {
    return this.#entries.size;
  }
}
