// What a page does with the update runtime. The test puts one of its versions at the marker and
// compares what is printed.
const log = (globalThis.log = []);
globalThis.location = {
  href: 'http://app/',
  reload() {
    log.push('RELOAD');
  },
};
globalThis.setTimeout = (run) => run();
console.error = (...text) => log.push('error ' + text.map(String).join(' '));
globalThis.__ReactRefresh = {
  isLikelyComponentType: (type) => typeof type === 'function' && /^[A-Z]/.test(type.name),
  performReactRefresh: () => log.push('refresh'),
};
var __defProp = Object.defineProperty,
  __toESM = (m) => m,
  __toCommonJS = (m) => m,
  __copyProps = (to) => to;
var __export = (to, all) => {
  for (const name in all)
    __defProp(to, name, { get: all[name], enumerable: true, configurable: true });
};
var __esm = (fn, res) => () => (fn && (res = fn[Object.keys(fn)[0]]((fn = 0))), res);
var __commonJS = (cb, mod) => () => (
  mod || cb[Object.keys(cb)[0]]((mod = { exports: {} }).exports, mod),
  mod.exports
);
/* RUNTIME */
const modules = (globalThis.modules = __zntc_modules);
const text = (list, map) => list.map(map).join(',');
// What the emitter writes for a module: exported names get the version as their value.
const esm = (id, version, names, body = '') => ({
  id,
  code: `(function () { var x = {}, value = '${version}';
  __export(x, { ${text(names, (name) => `${name}: () => value + ' ${name}'`)} });
  __esm({ '${id}'() { log.push('run ${id} ${version}'); ${body} } }, void 0, x); })();`,
});
const cjs = (id, version, body = '') => ({
  id,
  code: `(function () { __commonJS({ '${id}'(exports) {
  log.push('run ${id} ${version}'); exports.version = '${version}'; ${body} } }); })();`,
});
const show = (globalThis.show = (value) =>
  Object.keys(value)
    .map((name) => name + '=' + value[name])
    .join());
const load = (...list) => list.forEach(({ code }) => (0, eval)(code));
const update = (title, importers, ...list) => {
  log.push('-- ' + title);
  Object.assign(__zntc_make_hot.importers, importers);
  __zntc_apply_update(list);
};
const accept = (id) =>
  `__zntc_make_hot('${id}').accept((x) => log.push('accepted ${id} ' + show(x)));`;

load(esm('leaf', 1, ['a', 'b']), esm('other', 1, ['o']), cjs('old', 1), esm('lazy', 1, ['l']));
load(
  esm(
    'view',
    1,
    ['View'],
    `modules.leaf.fn(); modules.old.fn(); modules.other.fn();
  var hot = __zntc_make_hot('view'); log.push('data ' + JSON.stringify(hot.data));
  hot.dispose((data) => { data.kept = 'yes'; log.push('disposed'); }); hot.accept();`,
  ),
);
load(esm('entry', 1, [], 'modules.view.fn(); modules.two.fn();'), esm('two', 1, ['t']));
modules.entry.fn();
const first = modules.leaf.exports;
update(
  'goes up to the view',
  { leaf: ['view'], view: ['entry'], entry: [] },
  esm('leaf', 2, ['a', 'c']),
);
log.push(show(first), show(modules.leaf.exports), String(first === modules.leaf.exports));
update('once more', {}, esm('leaf', 3, ['d'], accept('leaf')));
log.push(show(first));
update('takes its own', {}, esm('leaf', 4, ['d']));
update('commonjs', { old: ['view'] }, cjs('old', 2, accept('old')), cjs('old', 3, accept('old')));
log.push(show(modules.old.fn()));
update('never ran', { lazy: ['nobody'] }, esm('lazy', 2, ['l']));
__zntc_make_hot('entry', { './two': 'two', './other': 'other' }).accept('./two', (x) =>
  log.push('one ' + show(x)),
);
update('accepted by the importer', { two: ['entry'] }, esm('two', 2, ['t']));
__zntc_make_hot('entry', { './two': 'two', './other': 'other' }).accept(
  ['./two', './other'],
  (list) => log.push('list ' + list.map((x) => x && show(x)).join('|')),
);
update('accepted in a list', { other: ['entry'] }, esm('other', 2, ['o']));
update('nobody accepts', { entry: [] }, esm('entry', 2, []));
load(esm('left', 1, []), esm('right', 1, []));
modules.left.fn();
modules.right.fn();
update('only each other', { left: ['right'], right: ['left'] }, esm('left', 2, []));
update('broken', {}, { id: 'leaf', code: "throw new Error('no')" });
update('after it', { leaf: ['view'] }, esm('leaf', 5, ['d']));
log.push(show(first));
const boundary = __zntc_isReactRefreshBoundary;
log.push(
  [
    boundary({ View: function View() {} }),
    boundary({ View: function View() {}, other: 1 }),
    boundary({}),
    boundary(null),
  ].join(),
);
__zntc_make_hot('view').refreshUtils.enqueueUpdate();
__zntc_make_hot('view').invalidate();
log.push(
  typeof modules['page.css'].fn(),
  typeof modules.missing,
  typeof $RefreshReg$(),
  $RefreshSig$()('type'),
  __zntc_url,
);
// Modules of a bundle in one file take exports objects by number, in any order.
__zntc_make_hot.scope([8, 7], (other, later) => {
  globalThis.readLater = () => show(later) + ',' + show(other);
});
__zntc_make_hot.scope([7], (later) => __export(later, { a: () => 'later' }));
log.push(readLater());
// Its code calls modules by number, too. An update brings a table for its own numbers, because the
// bundle can come from an earlier server.
__commonJS({ ten: (exports) => (exports.from = 'ten') }, 10);
__commonJS({ eleven: (exports) => (exports.from = 'eleven of ' + __zntc_run(10).from) }, 11);
__zntc_make_hot.guard = (fn) => (log.push('guarded'), fn());
log.push(__zntc_fn(11)().from);
__zntc_make_hot('eleven').accept();
const swapped = `(function () {
  var __zntc_fn = __zntc_make_hot.fn({ 11: 'ten' }), __zntc_run = __zntc_make_hot.run(__zntc_fn);
  __commonJS({ eleven: (exports) => (exports.from = 'new eleven of ' + __zntc_run(11).from) }, 10); })();`;
update('numbers of another server', {}, { id: 'eleven', code: swapped });
log.push(__zntc_fn(10)().from, __zntc_fn(11)().from);
// Names that a module gets while it runs, as from `export * from './names.cjs'`.
const star = (version) =>
  esm(
    'star',
    version,
    ['own'],
    `var from = modules.names.fn();
     Object.keys(from).forEach((name) => __export(x, { [name]: () => from[name] }));`,
  );
const importsNames = { names: ['star'], star: [] };
load(cjs('names', 1, "exports.a = 'a';"), star(1));
modules.star.fn();
__zntc_make_hot('star').accept();
const firstStar = modules.star.exports;
log.push(show(firstStar));
update('names from CommonJS', importsNames, cjs('names', 2, "exports.b = 'b';"));
log.push(show(firstStar));
__zntc_make_hot('star').accept();
update('copied by a new version', {}, star(2));
log.push(show(firstStar), String(firstStar === modules.star.exports));
__zntc_make_hot('star').accept();
update('once more from CommonJS', {}, cjs('names', 3));
log.push(show(firstStar));
load({
  code: "(function () { var x = {}; __export(x, { w: () => 'w1' }); __esm({ async 'wait'() { await null; } }, void 0, x); })();",
});
modules.wait.fn();
__zntc_make_hot('wait').accept((x) => log.push('waited ' + show(x)));
update(
  'waits for the module',
  {},
  {
    id: 'wait',
    code: "(function () { var x = {}; __export(x, { w: () => 'w2' }); __esm({ async 'wait'() { await null; __export(x, { late: () => 'late' }); log.push('ready'); } }, void 0, x); })();",
  },
);
log.push(
  'names ' +
    Object.keys(globalThis)
      .filter((name) => /^(__zntc|\$Ref|__esm|__comm|__exp|__to|__copy|__def)/.test(name))
      .sort()
      .join(),
);
Promise.resolve()
  .then(() => null)
  .then(() => null)
  .then(() => null)
  .then(() => process.stdout.write(log.join('\n') + '\n'));
