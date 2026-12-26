// Writes results.md from results.json.
import * as fs from 'node:fs';
import { join } from 'node:path';
import { median, table } from '../lib/bench-report.mjs';
import { CONTENDERS } from './contenders.mjs';
import { HELP, RELOADS, UNSUPPORTED } from './commands.mjs';

const compressed = (type, how) => (sample) => sample[type]?.[how];
/** [title, part, which samples, what is read, unit, more] */
const ROWS = [
  ['빌드 (minify)', 'build', { minify: true, cache: 'none' }, (s) => s.ms, 'ms'],
  ['빌드 (minify 안 함)', 'build', { minify: false, cache: 'none' }, (s) => s.ms, 'ms'],
  ['빌드 (minify, 디스크 캐시 있음)', 'build', { minify: true, cache: 'full' }, (s) => s.ms, 'ms'],
  ['같은 프로세스에서 첫 빌드', 'rebuild', {}, (s) => s.first, 'ms'],
  ['같은 프로세스에서 파일 하나 고친 뒤', 'rebuild', {}, (s) => median(s.again), 'ms'],
  ['개발 서버: 첫 화면 (빈 캐시)', 'dev', { cache: 'none' }, (s) => s.start, 'ms'],
  ['개발 서버: 첫 화면 (캐시 있음)', 'dev', { cache: 'full' }, (s) => s.start, 'ms'],
  ['저장 → 화면 (컴포넌트)', 'dev', { cache: 'full' }, (s) => median(s.component), 'ms'],
  ['저장 → 화면 (CSS)', 'dev', { cache: 'full' }, (s) => median(s.css), 'ms'],
  ['개발 서버 메모리 (첫 화면 뒤)', 'dev', { cache: 'full' }, (s) => s.memory, 'bytes'],
  ['개발 서버 메모리 (수정 뒤)', 'dev', { cache: 'full' }, (s) => s.memoryAfter, 'bytes'],
  ['빌드 최대 메모리', 'memory', {}, (s) => s.peak, 'bytes'],
  ...['js', 'css'].flatMap((type) =>
    ['raw', 'gzip', 'brotli'].map((how) => [
      `${type === 'js' ? 'JS' : 'CSS'} ${how === 'raw' ? '크기' : how}`,
      'size',
      { minify: true },
      compressed(type, how),
      'bytes',
      { exact: true },
    ]),
  ),
  [
    'JS 크기 (minify 안 함)',
    'size',
    { minify: false },
    compressed('js', 'raw'),
    'bytes',
    { exact: true },
  ],
  ['소스맵 크기', 'size', { minify: true }, (s) => s.map, 'bytes', { exact: true, unranked: true }],
  ['파일 수', 'size', { minify: true }, (s) => s.files, 'count', { exact: true, unranked: true }],
];

export function writeReport(out) {
  const report = JSON.parse(fs.readFileSync(join(out, 'results.json'), 'utf8'));
  const { machine, sessions } = report;
  const loads = sessions.map(({ loadAtStart }) => loadAtStart);
  const lines = [
    '# 웹 번들러 비교',
    '',
    `${report.date}. ${machine.cpu}, 코어 ${machine.cores}개, 메모리 ${machine.memoryGB} GB, ${machine.system}, Node.js ${machine.node}. 시작할 때의 부하: ${Math.min(...loads)}~${Math.max(...loads)} (${sessions.length}번에 나눠 잼).`,
    '',
    '중앙값(가장 낮은 값~가장 높은 값). 범위가 겹치면 같은 순위다. 시간은 순서를 번갈아 가며 쟀고, 첫 바퀴는 버렸다. 동작하지 않는 출력은 순위에 넣지 않는다.',
  ];
  for (const app of report.apps) {
    const order = Object.keys(CONTENDERS).filter((name) => app.bundlers[name]);
    // A bundler whose output does not work is not in any row of this project.
    const wrong = (name) =>
      app.bundlers[name].samples.find((s) => s.part === 'size' && s.minify && !s.works)?.wrong;
    const shown = order.filter((name) => !wrong(name) && app.bundlers[name].samples.length > 0);
    const forced = shown.some((name) => app.bundlers[name].samples.some((sample) => sample.forced));
    lines.push('', `## ${app.title}`, '');
    if (forced) lines.push('**시험 실행이 섞여 있다. 시간은 믿을 수 없다.**', '');
    const notes = [];
    const note = (text) => (notes.includes(text) ? notes.indexOf(text) + 1 : notes.push(text));
    const rows = ROWS.map(([title, part, which, read, unit, more]) => {
      const row = { title, unit, values: {}, notes: {}, ...more };
      for (const name of shown) {
        const samples = app.bundlers[name].samples.filter(
          (sample) =>
            sample.part === part &&
            Object.entries(which).every(([key, value]) => sample[key] === value),
        );
        row.values[name] = samples.map(read).filter((value) => value > 0);
        if (
          title.startsWith('저장') &&
          (RELOADS.has(name) ||
            samples.some((s) => s.kept?.[title.includes('CSS') ? 'css' : 'component'] === false))
        )
          row.notes[name] = note('페이지를 통째로 다시 읽어서 화면의 상태가 사라진다.');
        if (title === 'JS 크기' && samples[0]?.copies)
          row.notes[name] = note('진입점끼리 나눠 쓰는 코드를 진입점마다 따로 담는다.');
        if (title.endsWith('고친 뒤') && samples[0]?.how)
          row.notes[name] = note(`방법: ${samples[0].how}`);
      }
      return row;
    });
    if (shown.length > 0)
      lines.push(
        ...table(
          shown.map((name) => ({ name, versions: app.bundlers[name].versions })),
          rows,
        ),
      );
    if (notes.length > 0) lines.push('', ...notes.map((text, i) => `[${i + 1}] ${text}`));
    for (const name of order) {
      const { problems, samples } = app.bundlers[name];
      const unminified = samples.find((s) => s.part === 'size' && !s.minify && !s.works)?.wrong;
      const texts = Object.entries(problems).map(([part, text]) => `${part}: ${text}`);
      if (wrong(name)) texts.push(`출력이 동작하지 않음: ${wrong(name)}`);
      if (unminified) texts.push(`minify 하지 않은 출력이 동작하지 않음: ${unminified}`);
      for (const text of texts)
        lines.push('', `${name} — ${text.replaceAll('|', '\\|').slice(0, 400)}`);
    }
  }
  const used = Object.keys(HELP).filter((name) => report.apps.some((app) => app.bundlers[name]));
  lines.push('', '## 도구마다 따로 해 준 것', '');
  for (const name of used) lines.push(`- ${name}: ${HELP[name]}`);
  const lacking = Object.keys(UNSUPPORTED).filter((name) =>
    report.apps.some((app) => app.bundlers[name]),
  );
  lines.push(
    '',
    '## 지원하지 않는 것',
    '',
    '표에서 빠진 까닭이 틀린 결과가 아니라 기능이 없는 것이다.',
    '',
  );
  for (const name of lacking)
    for (const [part, text] of Object.entries(UNSUPPORTED[name]))
      lines.push(`- ${name}, ${part}: ${text}`);
  fs.writeFileSync(join(out, 'results.md'), `${lines.join('\n')}\n`);
}
