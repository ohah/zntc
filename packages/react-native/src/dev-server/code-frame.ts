// 오류 위치 주변의 소스를 LogBox 가 보여 주는 모양으로 만든다.

/**
 * The lines around a position, with their numbers and a mark below the column.
 * `line` is one-based, `column` zero-based. Null when the source has no such line.
 */
export function renderCodeFrame(source: string, line: number, column: number): string | null {
  const lines = source.split(/\r\n|[\n\r\u2028\u2029]/);
  if (line < 1 || line > lines.length) return null;
  const last = Math.min(lines.length, line + 3);
  const width = String(last).length;
  const frame: string[] = [];
  for (let number = Math.max(1, line - 2); number <= last; number++) {
    const text = lines[number - 1]!;
    const gutter = `${number === line ? '>' : ' '} ${String(number).padStart(width)} |`;
    frame.push(text ? `${gutter} ${text}` : gutter);
    if (number !== line) continue;
    // A tab stays one, so that the mark lines up.
    const before = text.slice(0, column).replace(/[^\t]/g, ' ');
    frame.push(`  ${' '.repeat(width)} | ${before}^`);
  }
  return frame.join('\n');
}
