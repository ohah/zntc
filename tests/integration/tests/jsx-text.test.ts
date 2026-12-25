import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';

import { createFixture, runZntc } from './helpers';

type Element = { type: unknown; props: { children?: unknown; [name: string]: unknown } };

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

const MODES = ['classic', 'automatic', 'automatic-dev'];

/** Evaluates `jsx`, in which `a` is "A" and `b` is "B". */
async function render(jsx: string, mode: string): Promise<Element> {
  const fixture = await createFixture({ 'in.jsx': `export const view = (a, b) => ${jsx};\n` });
  cleanup = fixture.cleanup;
  const result = await runZntc([join(fixture.dir, 'in.jsx'), '--format=cjs', `--jsx=${mode}`]);
  expect(result.exitCode, result.stderr).toBe(0);
  const element = (type: unknown, props: Element['props']): Element => ({ type, props });
  const createElement = (type: unknown, props: object | null, ...children: unknown[]): Element =>
    element(type, {
      ...props,
      ...(children.length > 0 && { children: children.length === 1 ? children[0] : children }),
    });
  const module = { exports: {} as { view?: (a: string, b: string) => Element } };
  new Function('module', 'exports', 'require', 'React', result.stdout)(
    module,
    module.exports,
    () => ({ jsx: element, jsxs: element, jsxDEV: element, Fragment: 'fragment' }),
    { createElement, Fragment: 'fragment' },
  );
  return module.exports.view!('A', 'B');
}

describe('JSX text keeps what the page shows', () => {
  const cases: Array<[name: string, jsx: string, children: unknown]> = [
    ['a space between two values', '<p>{a} {b}</p>', ['A', ' ', 'B']],
    ['a space at either end', '<p> {a} </p>', [' ', 'A', ' ']],
    ['nothing but a space', '<p> </p>', ' '],
    [
      'spaces next to values in text over several lines',
      '<p>\n  Hello {a}, you\n  have {b} news\n</p>',
      ['Hello ', 'A', ', you have ', 'B', ' news'],
    ],
    ['text behind an element', '<p>\n  {a} text\n  {b}\n</p>', ['A', ' text', 'B']],
    ['spaces at the ends of the whole text', '<p>  one \n\n  two  </p>', '  one two  '],
    ['line breaks of Windows', '<p>\r\n  {a} is\r\n  here\r\n</p>', ['A', ' is here']],
    ['layout only', '<p>\n  {a}\n  \n  {b}\n</p>', ['A', 'B']],
    ['written spaces at the end of a line', '<p>\n  &nbsp;x&#32;\n</p>', '\u00a0x '],
    ['Korean', '<p>\n  안녕 {a} 님,\n  반가워요\n</p>', ['안녕 ', 'A', ' 님, 반가워요']],
  ];
  for (const mode of MODES)
    for (const [name, jsx, children] of cases) {
      test(`${mode}: ${name}`, async () => {
        expect((await render(jsx, mode)).props.children).toEqual(children);
      });
    }

  test('a fragment', async () => {
    const { props } = await render('<>\n  {a} and {b}\n</>', 'automatic');
    expect(props.children).toEqual(['A', ' and ', 'B']);
  });
});

describe('a JSX attribute is no JavaScript string', () => {
  const cases: Array<[name: string, value: string, title: unknown]> = [
    ['line breaks', '"a\n  b"', 'a\n  b'],
    ['a backslash', '"C:\\new\\"', 'C:\\new\\'],
    ['entities', '"&quot;x&quot; &amp; &#65;&copy;"', '"x" & A©'],
    ['quotes of the other kind', `'say "hi"'`, 'say "hi"'],
    ['escapes in braces', '{"a\\nb &amp;"}', 'a\nb &amp;'],
    ['an element', '<b>{a} {b}</b>', { type: 'b', props: { children: ['A', ' ', 'B'] } }],
  ];
  for (const mode of MODES)
    for (const [name, value, title] of cases) {
      test(`${mode}: ${name}`, async () => {
        const { props } = await render(`<i title=${value} id="last" />`, mode);
        expect(props.title).toEqual(title);
        expect(props.id).toBe('last');
      });
    }

  test('a key', async () => {
    const fixture = await createFixture({ 'in.jsx': 'x = <i key="a&amp;b" />;' });
    cleanup = fixture.cleanup;
    const result = await runZntc([join(fixture.dir, 'in.jsx'), '--jsx=automatic']);
    expect(result.stdout).toContain('"a&b"');
  });

  test('--jsx=preserve keeps it, and keeps strings in braces apart', async () => {
    const source = 'x = <i title="a&amp;\n  b\\" id={"a\\"b"} alt=<b /> />;';
    const fixture = await createFixture({ 'in.jsx': source });
    cleanup = fixture.cleanup;
    const result = await runZntc([join(fixture.dir, 'in.jsx'), '--jsx=preserve']);
    expect(result.stdout).toContain('title="a&amp;\n  b\\"');
    expect(result.stdout).toContain('id={"a\\"b"}');
    expect(result.stdout).toContain('alt={<b/>}');
  });

  test('its line breaks count for the positions behind it', async () => {
    const fixture = await createFixture({
      'in.jsx': 'x = <i title="a\nb\nc" />;\nlet y; let y;\n',
    });
    cleanup = fixture.cleanup;
    const result = await runZntc([join(fixture.dir, 'in.jsx')]);
    expect(result.exitCode).not.toBe(0);
    expect(result.stderr).toContain('in.jsx:4:12');
  });
});
