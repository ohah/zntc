import { invariant } from './shared/invariant';

export const words = (text: string): string[] => text.match(/[\p{L}\p{N}]+/gu) ?? [];

export const slug = (text: string): string => words(text).join('-').toLowerCase();

export function truncate(text: string, length: number, end = '…'): string {
  invariant(length > end.length, 'length is too short');
  return text.length <= length ? text : text.slice(0, length - end.length) + end;
}
