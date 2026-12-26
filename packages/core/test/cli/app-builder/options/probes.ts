/** What a command has made of an app. */
export interface Outcome {
  /** All scripts, one after the other. */
  js: string;
  html: string;
  maps: string;
  /** Every new file below the folder of the app. */
  names: string[];
  stderr: string;
}

export interface Probe {
  /** How the command line says it. */
  flag?: string[];
  /** How zntc.config.json says it, or the same in the text of zntc.config.mjs. */
  config?: unknown;
  code?: string;
  /** Other settings, for the command with the option and for the one without it. */
  with?: Record<string, unknown>;
  /** Files besides those of the common app. A link starts with `->`. */
  files?: Record<string, string>;
  /** True with the option, false without it. */
  shows: (outcome: Outcome) => boolean;
  /** Why the development server has nothing to show. */
  notInDev?: string;
}

/** The app that every probe starts from. */
export const APP: Record<string, string> = {
  'index.html':
    '<!doctype html><html><head><title>%MODE%</title></head><body><script type="module" src="./src/main.js"></script></body></html>',
  'src/main.js': "import './probe.js';\nimport './main.css';\nconsole.log('MAIN');",
  'src/main.css': '.main{color:red}',
  'src/probe.js': "console.log('PROBE');",
};

const has = (text: string | RegExp) => (outcome: Outcome) =>
  typeof text === 'string' ? outcome.js.includes(text) : text.test(outcome.js);
/** The build has to work, too. */
const lacks = (text: string | RegExp) => (outcome: Outcome) =>
  outcome.js.includes('MAIN') && !has(text)(outcome);
const wrote = (name: RegExp) => (outcome: Outcome) => outcome.names.some((each) => name.test(each));
const scripts = (outcome: Outcome) => outcome.names.filter((name) => /\.m?js$/.test(name)).length;

const code = (text: string, more: Record<string, string> = {}) => ({
  'src/probe.js': text,
  ...more,
});
/** The probe is TypeScript or JSX. */
const typed = (extension: string, text: string, more: Record<string, string> = {}) => ({
  'src/probe.js': `import './typed.${extension}';`,
  [`src/typed.${extension}`]: text,
  ...more,
});
const DEP = {
  'node_modules/dep/package.json':
    '{"name":"dep","exports":{"special":"./special.js","default":"./default.js"}}',
  'node_modules/dep/special.js': "export const dep = 'DEP_SPECIAL';",
  'node_modules/dep/default.js': "export const dep = 'DEP_DEFAULT';",
};
const usesDep = (name = 'dep') => code(`import { dep } from '${name}'; console.log(dep);`, DEP);
const LAZY = code("import('./lazy.js').then((m) => console.log(m.lazy));", {
  'src/lazy.js': "export const lazy = 'LAZY_PAGE';",
});
const IMAGE = code("import image from './image.svg'; console.log(image);", {
  'src/image.svg': '<svg>IMAGE</svg>',
});
const PART = code("import { used } from './part.js'; console.log(used);", {
  'src/part.js': "export const used = 'USED'; export const unused = 'NOT_USED';",
});
const NAMES = code(
  'const longName = window.first; if (longName) { console.log(longName, longName); }',
);
const runtime = (name: string, text: string) => ({
  [`node_modules/${name}/package.json`]: `{"name":"${name}"}`,
  [`node_modules/${name}/jsx-runtime.js`]: `export const jsx = () => '${text}'; export const jsxs = jsx;`,
  [`node_modules/${name}/jsx-dev-runtime.js`]: `export const jsxDEV = () => '${text}_DEV';`,
});
const ELEMENT =
  'const h = (...a) => a; const q = h; const React = { createElement: h }; console.log(<b />);';

const FIXED_NAMES = 'the server gives its files fixed names';
const FINISHED = 'it is about finished files';
const AS_WRITTEN = 'the server leaves the code as it is written';
const NOT_SHAKEN = 'nothing is left out while a page is being worked on';
const ONE_BUNDLE = 'the server has one bundle, and lazy pages on demand';

/** One probe for each option that means something for a page. */
export const PROBES: Record<string, Probe> = {
  // ─── What the code may look like ───
  target: {
    flag: ['--target=es2015'],
    config: 'es2015',
    files: code('console.log(window.a?.b);'),
    shows: lacks('?.'),
  },
  browserslist: {
    flag: ['--browserslist=chrome 60'],
    config: 'chrome 60',
    files: code('console.log(window.a?.b);'),
    shows: lacks('?.'),
  },
  runtimePolyfills: {
    flag: ['--runtime-polyfills=usage'],
    config: 'usage',
    with: { browserslist: 'chrome 60' },
    files: code('console.log([1].at(-1), Object.fromEntries([]));', {
      'node_modules/core-js': '->core-js',
    }),
    shows: has('core-js'),
  },
  asciiOnly: {
    flag: ['--ascii-only'],
    config: true,
    files: code("console.log('\u00e4');"),
    shows: lacks('\u00e4'),
    notInDev: AS_WRITTEN,
  },
  quotes: {
    flag: ['--quotes=single'],
    config: 'single',
    shows: has("'PROBE'"),
    notInDev: AS_WRITTEN,
  },
  lineLimit: {
    flag: ['--line-limit=80'],
    config: 80,
    with: { minify: true },
    files: code(Array.from({ length: 60 }, (_, i) => `window.a${i} = ${i};`).join('')),
    shows: ({ js }) => js.includes('MAIN') && js.split('\n').every((line) => line.length < 200),
  },
  // ─── Finding files ───
  external: {
    flag: ['--external', 'dep'],
    config: ['dep'],
    files: usesDep(),
    shows: has(/from\s*["']dep["']/),
  },
  packagesExternal: {
    flag: ['--packages=external'],
    config: true,
    files: usesDep(),
    shows: has(/from\s*["']dep["']/),
  },
  externalAlias: {
    flag: ['--external-alias:dep=renamed'],
    config: { dep: 'renamed' },
    with: { external: ['dep'] },
    files: usesDep(),
    shows: has(/from\s*["']renamed["']/),
  },
  alias: {
    flag: ['--alias:other=dep'],
    config: { other: 'dep' },
    files: usesDep('other'),
    shows: has('DEP_DEFAULT'),
  },
  aliasExact: {
    config: ['other'],
    with: { alias: { other: 'dep' } },
    files: code("import 'other/sub.js';", {
      ...DEP,
      'node_modules/other/package.json': '{}',
      'node_modules/other/sub.js': "console.log('OTHER_SUB');",
    }),
    shows: has('OTHER_SUB'),
  },
  fallback: {
    flag: ['--fallback:missing=dep'],
    config: { missing: 'dep' },
    files: usesDep('missing'),
    shows: has('DEP_DEFAULT'),
  },
  blockList: {
    flag: ['--block-list=part'],
    config: ['part'],
    files: PART,
    shows: (outcome) => !has('USED')(outcome),
  },
  loader: {
    flag: ['--loader:.svg=text'],
    config: { '.svg': 'text' },
    files: IMAGE,
    shows: has('<svg>IMAGE'),
  },
  conditions: {
    flag: ['--conditions=special'],
    config: ['special'],
    files: usesDep(),
    shows: has('DEP_SPECIAL'),
  },
  mainFields: {
    flag: ['--main-fields=second,main'],
    config: ['second', 'main'],
    files: code("import { two } from 'two'; console.log(two);", {
      'node_modules/two/package.json': '{"name":"two","main":"./main.js","second":"./second.js"}',
      'node_modules/two/main.js': "export const two = 'FIELD_MAIN';",
      'node_modules/two/second.js': "export const two = 'FIELD_SECOND';",
    }),
    shows: has('FIELD_SECOND'),
  },
  resolveExtensions: {
    flag: ['--resolve-extensions=.web.js,.js'],
    config: ['.web.js', '.js'],
    files: code("import './part';", {
      'src/part.js': "console.log('PLAIN');",
      'src/part.web.js': "console.log('SPECIAL');",
    }),
    shows: has('SPECIAL'),
  },
  nodePaths: {
    flag: ['--node-paths=lib'],
    config: ['lib'],
    files: code("import 'far';", { 'lib/far/index.js': "console.log('FAR');" }),
    shows: has('FAR'),
  },
  preserveSymlinks: {
    flag: ['--preserve-symlinks'],
    config: true,
    files: code("import 'linked';", {
      'node_modules/linked': '->../store/linked',
      'store/linked/package.json': '{}',
      'store/linked/index.js': "import 'peer';",
      'node_modules/peer/index.js': "console.log('PEER_OF_APP');",
      'store/node_modules/peer/index.js': "console.log('PEER_OF_STORE');",
    }),
    shows: has('PEER_OF_APP'),
  },
  resolveSymlinkSiblings: {
    flag: ['--resolve-symlink-siblings'],
    config: true,
    with: { preserveSymlinks: true },
    files: code("import 'linked';", {
      'node_modules/linked': '->../store/linked',
      'store/linked/index.js': "import 'peer';",
      'store/node_modules/peer/index.js': "console.log('PEER');",
    }),
    shows: has('PEER'),
  },
  disableHierarchicalLookup: {
    flag: ['--disable-hierarchical-lookup'],
    config: true,
    files: usesDep(),
    shows: (outcome) => !has('DEP_DEFAULT')(outcome),
  },
  moduleSpecifierMap: {
    config: { pick: 'pick/{name}' },
    files: code("import { one } from 'pick'; console.log(one);", {
      'node_modules/pick/package.json': '{}',
      'node_modules/pick/index.js': "export const one = 'WHOLE';",
      'node_modules/pick/one.js': "export default 'PICKED';",
    }),
    shows: has('PICKED'),
  },
  // ─── What is added or left out ───
  define: {
    flag: ['--define:FLAG=1234567'],
    config: { FLAG: '1234567' },
    files: code('console.log(FLAG);'),
    shows: has('1234567'),
  },
  inject: {
    flag: ['--inject:./inject.js'],
    config: ['./inject.js'],
    files: { 'inject.js': "console.log('INJECTED');" },
    shows: has('INJECTED'),
  },
  polyfills: {
    flag: ['--polyfill=./polyfill.js'],
    config: ['./polyfill.js'],
    files: { 'polyfill.js': "console.log('POLYFILLED');" },
    shows: has('POLYFILLED'),
  },
  runBeforeMain: {
    flag: ['--run-before-main=./src/before.js'],
    config: ['./src/before.js'],
    files: code("import './second.js'; import './before.js';", {
      'src/second.js': "console.log('SECOND');",
      'src/before.js': "console.log('BEFORE');",
    }),
    // The development server calls modules by number.
    shows: has(/^init_before\(\);$|var (init_\d+) = __esm\(\{\s*"[^"]*\/before\.js"[^]*^\1\(\);$/m),
  },
  globalIdentifiers: {
    flag: ['--global-identifier=taken'],
    config: ['taken'],
    files: code('const taken = window.first; console.log(taken, taken);'),
    shows: lacks(/const taken =/),
    notInDev: 'every module has a scope of its own there',
  },
  banner: { flag: ['--banner=/*BANNER*/'], config: '/*BANNER*/', shows: has('BANNER') },
  footer: { flag: ['--footer=/*FOOTER*/'], config: '/*FOOTER*/', shows: has('FOOTER') },
  intro: { flag: ['--intro=/*INTRO*/'], config: '/*INTRO*/', shows: has('INTRO') },
  outro: { flag: ['--outro=/*OUTRO*/'], config: '/*OUTRO*/', shows: has('OUTRO') },
  legalComments: {
    flag: ['--legal-comments=none'],
    config: 'none',
    files: code("/*! LICENCE */ console.log('PROBE');"),
    shows: lacks('LICENCE'),
    notInDev: AS_WRITTEN,
  },
  drop: {
    flag: ['--drop=console'],
    config: ['console'],
    files: code("console.log('DROPPED'); window.kept = 'MAIN';"),
    shows: lacks('DROPPED'),
  },
  dropConsole: {
    config: true,
    files: code("console.log('DROPPED'); window.kept = 'MAIN';"),
    shows: lacks('DROPPED'),
  },
  dropDebugger: { config: true, files: code('debugger;'), shows: lacks('debugger') },
  dropLabels: {
    flag: ['--drop-labels=OFF'],
    config: ['OFF'],
    files: code("OFF: { console.log('LABELLED'); }"),
    shows: lacks('LABELLED'),
  },
  pure: {
    flag: ['--pure:window.quiet'],
    config: ['window.quiet'],
    files: code("window.quiet('ARGUMENT');"),
    shows: lacks('ARGUMENT'),
    notInDev: NOT_SHAKEN,
  },
  ignoreAnnotations: {
    flag: ['--ignore-annotations'],
    config: true,
    files: code("/* @__PURE__ */ window.quiet('ARGUMENT');"),
    shows: has('ARGUMENT'),
    notInDev: NOT_SHAKEN,
  },
  treeShaking: {
    flag: ['--tree-shaking=false'],
    config: false,
    files: PART,
    shows: has('NOT_USED'),
    notInDev: NOT_SHAKEN,
  },
  shimMissingExports: {
    flag: ['--shim-missing-exports'],
    config: true,
    files: code("import { nobody } from './part.js'; console.log(nobody);", {
      'src/part.js': 'export const some = 1;',
    }),
    shows: has('MAIN'),
  },
  keepNames: {
    flag: ['--keep-names'],
    config: true,
    with: { minify: true },
    files: code('function niceName() {} console.log(niceName.name, niceName);'),
    shows: has('"niceName"'),
  },
  minify: { flag: ['--minify'], config: true, files: NAMES, shows: lacks(/longName|\w = window/) },
  minifyWhitespace: {
    flag: ['--minify-whitespace'],
    config: true,
    files: NAMES,
    shows: (outcome) => has('longName')(outcome) && lacks(/longName = /)(outcome),
  },
  minifyIdentifiers: {
    flag: ['--minify-identifiers'],
    config: true,
    files: NAMES,
    shows: (outcome) => has(/ = window/)(outcome) && lacks('longName')(outcome),
  },
  minifySyntax: {
    flag: ['--minify-syntax'],
    config: true,
    files: NAMES,
    shows: has(/longName && console/),
  },
  // ─── Files ───
  splitting: {
    flag: ['--no-splitting'],
    config: false,
    files: LAZY,
    shows: (outcome) => scripts(outcome) === 1,
    notInDev: ONE_BUNDLE,
  },
  inlineDynamicImports: {
    flag: ['--inline-dynamic-imports'],
    config: true,
    files: LAZY,
    shows: (outcome) => scripts(outcome) === 1,
    notInDev: ONE_BUNDLE,
  },
  manualChunks: {
    code: "(id) => (id.includes('part') ? 'by-hand' : null)",
    files: PART,
    shows: wrote(/by-hand/),
    notInDev: ONE_BUNDLE,
  },
  minChunkSize: {
    flag: ['--min-chunk-size=100000'],
    config: 100000,
    files: code("import('./a.js'); import('./b.js'); import('./c.js');", {
      'src/a.js':
        "import { two } from './two.js'; import { all } from './all.js'; console.log('A', two, all);",
      'src/b.js':
        "import { two } from './two.js'; import { all } from './all.js'; console.log('B', two, all);",
      'src/c.js': "import { all } from './all.js'; console.log('C', all);",
      'src/two.js': "export const two = 'TWO';",
      'src/all.js': "export const all = 'ALL';",
    }),
    shows: (outcome) => scripts(outcome) === 5,
    notInDev: ONE_BUNDLE,
  },
  outdir: {
    flag: ['--outdir', 'elsewhere'],
    config: 'elsewhere',
    shows: wrote(/^elsewhere\/index\.html$/),
  },
  outbase: {
    flag: ['--outbase=.'],
    config: '.',
    with: { entryNames: '[dir]/[name]' },
    shows: wrote(/^dist\/src\/main\.js$/),
    notInDev: FIXED_NAMES,
  },
  outExtension: {
    flag: ['--out-extension:.js=.mjs'],
    config: '.mjs',
    shows: wrote(/\.mjs$/),
    notInDev: FIXED_NAMES,
  },
  entryNames: {
    flag: ['--entry-names=E-[name]'],
    config: 'E-[name]',
    shows: wrote(/^dist\/E-main\.js$/),
    notInDev: FIXED_NAMES,
  },
  chunkNames: {
    flag: ['--chunk-names=C-[name]'],
    config: 'C-[name]',
    files: LAZY,
    shows: wrote(/^dist\/C-lazy\.js$/),
    notInDev: FIXED_NAMES,
  },
  cssNames: {
    flag: ['--css-names=S-[name]'],
    config: 'S-[name]',
    shows: wrote(/^dist\/S-main\.css$/),
    notInDev: FIXED_NAMES,
  },
  assetNames: {
    flag: ['--asset-names=A-[name]'],
    config: 'A-[name]',
    with: { assetInlineLimit: 0 },
    files: IMAGE,
    shows: (outcome) => has('A-image.svg')(outcome),
  },
  assetInlineLimit: {
    flag: ['--asset-inline-limit=0'],
    config: 0,
    files: IMAGE,
    shows: has(/image-\w+\.svg/),
  },
  publicPath: {
    flag: ['--public-path=/sub/'],
    config: '/sub/',
    shows: ({ html }) => html.includes('src="/sub/'),
  },
  metafile: {
    flag: ['--metafile=meta.json'],
    config: 'meta.json',
    shows: wrote(/^meta\.json$/),
    notInDev: FINISHED,
  },
  analyze: {
    flag: ['--analyze'],
    config: true,
    with: { metafile: 'meta.json' },
    shows: ({ stderr }) => stderr.includes('"inputs"'),
    notInDev: FINISHED,
  },
  diskCache: {
    flag: ['--disk-cache'],
    config: true,
    shows: wrote(/^node_modules\/\.cache\/zntc\//),
  },
  cacheDir: { flag: ['--cache-dir=kept'], config: 'kept', shows: wrote(/^kept\//) },
  // ─── Source maps ───
  sourcemap: {
    flag: ['--sourcemap'],
    config: true,
    shows: has('sourceMappingURL='),
    notInDev: 'the server always has source maps',
  },
  sourcemapMode: {
    flag: ['--sourcemap=inline'],
    config: 'inline',
    with: { sourcemap: true },
    shows: has('sourceMappingURL=data:'),
    notInDev: 'the server always has source maps',
  },
  sourcemapDebugIds: {
    flag: ['--sourcemap-debug-ids'],
    config: true,
    with: { sourcemap: true },
    shows: has('debugId='),
  },
  sourcesContent: {
    flag: ['--sources-content=false'],
    config: false,
    with: { sourcemap: true },
    shows: ({ maps }) => maps !== '' && !maps.includes("log('PROBE')"),
  },
  sourceRoot: {
    flag: ['--source-root=ROOT'],
    config: 'ROOT',
    with: { sourcemap: true },
    shows: ({ maps }) => maps.includes('"sourceRoot":"ROOT'),
  },
  // ─── JSX, TypeScript, Flow ───
  jsx: {
    flag: ['--jsx=automatic'],
    config: 'automatic',
    files: typed('jsx', ELEMENT, runtime('react', 'FROM_REACT')),
    shows: has('FROM_REACT'),
  },
  jsxDev: {
    flag: ['--jsx-dev'],
    config: true,
    files: typed('jsx', ELEMENT, runtime('react', 'FROM_REACT')),
    shows: has('FROM_REACT_DEV'),
  },
  jsxFactory: {
    flag: ['--jsx-factory=h'],
    config: 'h',
    with: { jsx: 'classic' },
    files: typed('jsx', ELEMENT),
    shows: has(/[^.\w]h\("b"/),
  },
  jsxFragment: {
    flag: ['--jsx-fragment=Part'],
    config: 'Part',
    with: { jsx: 'classic' },
    files: typed(
      'jsx',
      'const React = { createElement: (...a) => a, Fragment: 1 }, Part = 2; console.log(<></>);',
    ),
    shows: has(/createElement\(Part/),
  },
  jsxImportSource: {
    flag: ['--jsx-import-source=mini'],
    config: 'mini',
    with: { jsx: 'automatic' },
    files: typed('jsx', ELEMENT, { ...runtime('react', 'REACT'), ...runtime('mini', 'MINI') }),
    shows: has('MINI'),
  },
  jsxInJs: {
    flag: ['--jsx-in-js'],
    config: true,
    files: code(ELEMENT),
    shows: has(/createElement\("b"/),
  },
  jsxSideEffects: {
    flag: ['--jsx-side-effects'],
    config: true,
    files: typed('jsx', 'const React = window.React; <b title="SIDE" />;'),
    shows: has('SIDE'),
    notInDev: NOT_SHAKEN,
  },
  flow: {
    flag: ['--flow'],
    config: true,
    files: code('const typed: number = 1; console.log(typed);'),
    shows: has('MAIN'),
  },
  experimentalDecorators: {
    flag: ['--experimental-decorators'],
    config: true,
    files: typed('ts', 'const d = (...a: any[]): any => {}; class A { @d m() {} } console.log(A);'),
    shows: has(/__decorateClass|__decorate\(|__legacy/),
  },
  emitDecoratorMetadata: {
    flag: ['--emit-decorator-metadata'],
    config: true,
    with: { experimentalDecorators: true },
    files: typed(
      'ts',
      'const d = (...a: any[]): any => {}; class A { @d m(x: string) {} } console.log(A);',
    ),
    shows: has('design:type'),
  },
  useDefineForClassFields: {
    flag: ['--use-define-for-class-fields=false'],
    config: false,
    files: typed('ts', 'class A { field = 1; } console.log(new A());'),
    shows: has(/this\.field = 1/),
  },
  verbatimModuleSyntax: {
    flag: ['--verbatim-module-syntax'],
    config: true,
    files: {
      'index.html': APP['index.html']!.replace('main.js', 'main.ts'),
      'src/main.ts': "import { Type } from './types.ts'; console.log('MAIN');",
      'src/types.ts': "export type Type = 1; console.log('TYPES_RAN');",
    },
    shows: has('TYPES_RAN'),
  },
  tsconfigPath: {
    flag: ['--project', 'other.json'],
    config: 'other.json',
    files: typed('tsx', ELEMENT, {
      'other.json': '{"compilerOptions":{"jsx":"react","jsxFactory":"q"}}',
    }),
    shows: has(/[^.\w]q\("b"/),
  },
  tsconfigRaw: {
    flag: ['--tsconfig-raw={"compilerOptions":{"jsx":"react","jsxFactory":"q"}}'],
    config: '{"compilerOptions":{"jsx":"react","jsxFactory":"q"}}',
    files: typed('tsx', ELEMENT),
    shows: has(/[^.\w]q\("b"/),
  },
  compiler: {
    config: { styledComponents: true },
    files: code(
      "import styled from 'styled-components'; export const Box = styled.div`color: red`; console.log(Box);",
      { 'node_modules/styled-components/index.js': 'export default { div: (...a) => a };' },
    ),
    shows: has('componentId'),
  },
  plugins: {
    flag: ['--plugin', './plugin.mjs'],
    code: "(await import('./plugin.mjs')).default.plugins",
    files: {
      'plugin.mjs':
        "export default { plugins: [{ name: 'p', setup: (build) => build.onTransform({ filter: /probe/ }, ({ code }) => ({ code: code.replace('PROBE', 'PLUGGED') })) }] };",
    },
    shows: has('PLUGGED'),
  },
  // ─── What is said ───
  logLevel: {
    flag: ['--log-level=silent'],
    config: 'silent',
    shows: ({ stderr, js }) => js.includes('MAIN') && stderr === '',
  },
  logLimit: {
    flag: ['--log-limit=1'],
    config: 1,
    files: code("import './one.js'; import './three.js';", {
      'src/one.js': "import './two.js'; console.log(1);",
      'src/two.js': "import './one.js'; console.log(2);",
      'src/three.js': "import './four.js'; console.log(3);",
      'src/four.js': "import './three.js'; console.log(4);",
    }),
    shows: ({ stderr }) => stderr.split('Circular').length === 2,
    notInDev: 'the server only prints errors',
  },
  profile: {
    flag: ['--profile=parse'],
    config: ['parse'],
    shows: ({ stderr }) => /\bparse\b/.test(stderr),
    notInDev: FINISHED,
  },
  profileFormat: {
    flag: ['--profile-format=json'],
    config: 'json',
    with: { profile: ['parse'] },
    shows: ({ stderr }) => stderr.includes('"phases"'),
    notInDev: FINISHED,
  },
  profileLevel: {
    flag: ['--profile-level=detailed'],
    config: 'detailed',
    with: { profile: ['all'] },
    shows: ({ stderr }) => stderr.split('\n').length > 40,
    notInDev: FINISHED,
  },
};

/** What a page decides itself, with a value that somebody could ask for. */
export const REFUSED: Record<string, { flag?: string[]; config?: unknown }> = {
  entryPoints: { config: ['src/main.js'] },
  format: { flag: ['--format=cjs'], config: 'cjs' },
  globalName: { flag: ['--global-name=App'], config: 'App' },
  globals: { flag: ['--global:react=React'], config: { react: 'React' } },
  outfile: { flag: ['--outfile', 'app.js'], config: 'app.js' },
  output: { config: [{ format: 'cjs' }] },
  outputExports: { flag: ['--output-exports=named'], config: 'named' },
  platform: { flag: ['--platform=node'], config: 'node' },
  preserveModules: { flag: ['--preserve-modules'], config: true },
  preserveModulesRoot: { flag: ['--preserve-modules-root=src'], config: 'src' },
  rnVersion: { flag: ['--rn-version=0.80'], config: '0.80' },
  scopeHoist: { flag: ['--no-scope-hoist'], config: false },
};
