import { describe, expect, test } from 'bun:test';

import { renderCodeFrame } from './code-frame.ts';

describe('renderCodeFrame', () => {
  test('marks the column and shows the lines around it', () => {
    const source = Array.from({ length: 12 }, (_, i) => `line ${i + 1}`).join('\n');
    expect(renderCodeFrame(source, 9, 5)).toBe(
      ['   7 | line 7', '   8 | line 8', '>  9 | line 9', '     |      ^']
        .concat('  10 | line 10', '  11 | line 11', '  12 | line 12')
        .join('\n'),
    );
  });

  test('keeps tabs in front of the mark and leaves empty lines bare', () => {
    expect(renderCodeFrame('\r\n\tfoo(', 2, 1)).toBe('  1 |\n> 2 | \tfoo(\n    | \t^');
  });

  test('has nothing to show for a line that does not exist', () => {
    expect(renderCodeFrame('one', 2, 0)).toBeNull();
    expect(renderCodeFrame('one', 0, 0)).toBeNull();
  });
});
