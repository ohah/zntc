# Programs

What `scripts/compare-packages.mjs --behaviour` runs. It bundles each program and compares what the bundle prints with
what the program prints in Node without a bundler.

- A program prints what a package does, always the same, and imports with single quotes. No top-level `await`: some
  formats do not have it.
- Best are packages that do something when a file only runs: plugins, locales, polyfills, registries, methods that a file
  adds to a prototype. The names of the exports show none of that.
- Words in brackets behind a name: `node` for what only runs in Node, `document` for what needs one (it comes from jsdom
  and is not in the bundle), `no native` for what no React Native app uses.

## Dates and locales

### moment, a locale

```js
import moment from 'moment';
import 'moment/locale/ko.js';
console.log(moment([2024, 0, 5]).format('dddd LL'), moment.locales().join());
```

### moment, two locales

```js
import moment from 'moment/moment.js';
import 'moment/locale/de.js';
import 'moment/locale/fr.js';
moment.locale('de');
console.log(moment([2024, 2, 5]).format('dddd, LL'), moment([2024, 2, 5]).locale('fr').format('MMMM'));
```

### moment-timezone

```js
import moment from 'moment-timezone';
console.log(moment.tz('2024-01-05T00:00:00Z', 'Asia/Seoul').format(), moment.tz.names().length > 400);
```

### dayjs, a plugin and a locale

```js
import dayjs from 'dayjs';
import 'dayjs/locale/ko.js';
import relativeTime from 'dayjs/plugin/relativeTime.js';
dayjs.extend(relativeTime);
dayjs.locale('ko');
console.log(dayjs('2024-01-05').format('dddd'), dayjs('2024-01-05').from(dayjs('2024-01-08')));
```

### dayjs, four plugins

```js
import dayjs from 'dayjs';
import utc from 'dayjs/plugin/utc.js';
import timezone from 'dayjs/plugin/timezone.js';
import duration from 'dayjs/plugin/duration.js';
import customParseFormat from 'dayjs/plugin/customParseFormat.js';
for (const plugin of [utc, timezone, duration, customParseFormat]) dayjs.extend(plugin);
console.log(dayjs.utc('2024-01-05').tz('Asia/Seoul').format(), dayjs.duration(90, 'minutes').format('H:mm'));
console.log(dayjs('05/01/24', 'DD/MM/YY').format('YYYY-MM-DD'), dayjs('1/1', 'DD/MM/YY', true).isValid());
```

### date-fns, a locale

```js
import { format, formatDistance } from 'date-fns';
import { ko } from 'date-fns/locale';
const day = new Date(2024, 0, 5);
console.log(format(day, 'PPPP'), format(day, 'PPPP', { locale: ko }), formatDistance(0, 1e9));
```

### date-fns, default options

```js
import { setDefaultOptions, startOfWeek, format, parse } from 'date-fns';
import { de } from 'date-fns/locale/de';
setDefaultOptions({ locale: de, weekStartsOn: 1 });
console.log(format(startOfWeek(new Date(2024, 0, 5)), 'EEEE d. MMMM'), parse('5. März 2024', 'd. MMMM y', new Date(0)).getMonth());
```

### luxon

```js
import { DateTime, Duration, Settings, Interval } from 'luxon';
Settings.defaultLocale = 'fr';
console.log(DateTime.utc(2024, 1, 5).toFormat('cccc'), Duration.fromObject({ hours: 3 }).toISO());
console.log(Interval.after(DateTime.utc(2024, 1, 1), { days: 2 }).splitBy({ days: 1 }).length);
```

### cron-parser and node-schedule (node)

```js
import cron from 'cron-parser';
import schedule from 'node-schedule';
const { parseExpression } = cron;
console.log(parseExpression('0 12 * * 1', { currentDate: '2024-01-05T00:00:00Z', tz: 'UTC' }).next().toISOString());
console.log(typeof schedule.scheduleJob, new schedule.RecurrenceRule().second);
```

## Validation

### zod, a message

```js
import { z } from 'zod';
console.log(z.string().min(3).safeParse('a').error.issues[0].message);
```

### zod, the namespace

```js
import * as z from 'zod';
console.log(z.string().min(3).safeParse('a').error.issues[0].message);
```

### zod, the default

```js
import z from 'zod';
console.log(z.number().safeParse('a').error.issues[0].message);
```

### zod, mini

```js
import * as z from 'zod/mini';
console.log(z.string().check(z.minLength(3)).safeParse('a').error.issues[0].message);
```

### zod, version 3

```js
import { z } from 'zod/v3';
console.log(z.string().min(3).safeParse('a').error.issues[0].message);
```

### zod, another locale

```js
import { z } from 'zod';
z.config(z.locales.de());
const result = z.object({ a: z.string().email(), b: z.array(z.number()).max(1) }).safeParse({ a: 'x', b: [1, 2] });
console.log(result.error.issues.map(({ path, message }) => path + ': ' + message).join());
console.log(JSON.stringify(z.toJSONSchema(z.object({ a: z.string().default('b') }))));
```

### valibot

```js
import * as v from 'valibot';
v.setGlobalMessage('global');
console.log(v.safeParse(v.pipe(v.string(), v.minLength(3)), 'a').issues[0].message);
console.log(v.safeParse(v.pipe(v.string(), v.email('own')), 'a').issues[0].message);
```

### yup

```js
import * as yup from 'yup';
const message = (schema) => {
  try {
    schema.validateSync({});
  } catch (error) {
    return error.message;
  }
};
console.log(message(yup.object({ a: yup.number().required() })));
yup.setLocale({ mixed: { required: 'needed: ${path}' } });
console.log(message(yup.object({ b: yup.string().required() })));
```

### yup, a method of its own

```js
import { addMethod, string } from 'yup';
addMethod(string, 'shout', function () {
  return this.transform((value) => value?.toUpperCase());
});
console.log(string().shout().cast('a'));
```

### superstruct

```js
import { object, string, validate, coerce, number, create } from 'superstruct';
console.log(validate({ a: 1 }, object({ a: string() }))[0].message, create('5', coerce(number(), string(), Number)));
```

### ajv

```js
import Ajv from 'ajv';
const ajv = new (Ajv.default ?? Ajv)();
const check = ajv.compile({ type: 'number', minimum: 3 });
check(1);
console.log(ajv.errorsText(check.errors));
```

### ajv, formats

```js
import Ajv from 'ajv';
import addFormats from 'ajv-formats';
const ajv = new (Ajv.default ?? Ajv)({ allErrors: true });
(addFormats.default ?? addFormats)(ajv);
const format = (name) => ({ type: 'string', format: name });
const check = ajv.compile({ type: 'object', properties: { a: format('email'), b: format('date') } });
check({ a: 'x', b: '2024-13-01' });
console.log(ajv.errorsText(check.errors));
```

### joi

```js
import Joi from 'joi';
console.log(Joi.object({ a: Joi.string().min(3).required() }).validate({ a: 'b' }).error.message);
```

### io-ts and fp-ts

```js
import * as t from 'io-ts';
import { isLeft } from 'fp-ts/lib/Either.js';
import { PathReporter } from 'io-ts/lib/PathReporter.js';
const result = t.type({ a: t.string }).decode({ a: 1 });
console.log(isLeft(result), PathReporter.report(result).join());
```

### typebox, a registry

```js
import { Type, FormatRegistry } from '@sinclair/typebox';
import { Value } from '@sinclair/typebox/value';
FormatRegistry.Set('even', (value) => value.length % 2 === 0);
console.log(Value.Check(Type.String({ format: 'even' }), 'ab'), Value.Check(Type.String({ format: 'even' }), 'a'));
console.log([...Value.Errors(Type.Object({ a: Type.Number() }), { a: 'x' })][0].message);
```

### arktype

```js
import { type } from 'arktype';
console.log(type({ a: 'string>3' })({ a: 'ab' }).summary);
```

## State

### immer

```js
import { produce, enableMapSet, enablePatches, produceWithPatches } from 'immer';
enableMapSet();
enablePatches();
console.log(produce(new Map([[1, 2]]), (draft) => void draft.set(3, 4)).size);
console.log(JSON.stringify(produceWithPatches({ a: 1 }, (draft) => void (draft.a = 2))[1]));
```

### redux toolkit

```js
import { configureStore, createSlice, createEntityAdapter, createAsyncThunk, nanoid } from '@reduxjs/toolkit';
const slice = createSlice({
  name: 'a',
  initialState: { v: 1 },
  reducers: {
    add(state, { payload }) {
      state.v += payload;
    },
  },
});
const store = configureStore({ reducer: slice.reducer });
store.dispatch(slice.actions.add(4));
store.dispatch((dispatch) => dispatch(slice.actions.add(1)));
console.log(store.getState().v, createEntityAdapter().getInitialState().ids.length);
console.log(createAsyncThunk('q', () => 1).pending.type, nanoid().length);
```

### redux toolkit, queries

```js
import { configureStore } from '@reduxjs/toolkit';
import { createApi, fakeBaseQuery } from '@reduxjs/toolkit/query';
const api = createApi({
  baseQuery: fakeBaseQuery(),
  endpoints: (build) => ({ double: build.query({ queryFn: (id) => ({ data: id * 2 }) }) }),
});
const store = configureStore({
  reducer: { [api.reducerPath]: api.reducer },
  middleware: (all) => all().concat(api.middleware),
});
const request = store.dispatch(api.endpoints.double.initiate(21));
request.then(({ data, status }) => {
  console.log(data, status);
  request.unsubscribe();
  store.dispatch(api.util.resetApiState());
});
```

### redux

```js
import { createStore, combineReducers, applyMiddleware, compose } from 'redux';
const log = [];
const logger = () => (next) => (action) => {
  log.push(action.type);
  return next(action);
};
const reducer = combineReducers({ a: (state = 1, { type }) => (type === 'up' ? state + 1 : state) });
const store = createStore(reducer, compose(applyMiddleware(logger)));
store.dispatch({ type: 'up' });
console.log(JSON.stringify(store.getState()), log.join());
```

### redux-persist

```js
import { createStore } from 'redux';
import { persistReducer, persistStore } from 'redux-persist';
const saved = { 'persist:k': JSON.stringify({ a: '5' }) };
const storage = {
  getItem: async (key) => saved[key],
  setItem: async (key, value) => void (saved[key] = value),
  removeItem: async () => {},
};
const store = createStore(persistReducer({ key: 'k', storage }, (state = { a: 1 }) => state));
const persistor = persistStore(store, null, () => {
  console.log(store.getState().a, persistor.getState().bootstrapped);
  persistor.pause();
});
```

### reselect

```js
import { createSelector, createSelectorCreator, lruMemoize } from 'reselect';
const double = createSelector([(state) => state.a], (a) => a * 2);
double({ a: 1 });
double({ a: 1 });
const own = createSelectorCreator(lruMemoize);
console.log(double({ a: 2 }), double.recomputations(), own([(x) => x], (x) => x + 1)(1));
```

### zustand, middleware

```js
import { createStore } from 'zustand/vanilla';
import { subscribeWithSelector, persist, createJSONStorage, combine } from 'zustand/middleware';
const saved = new Map();
const storage = createJSONStorage(() => ({
  getItem: (key) => saved.get(key) ?? null,
  setItem: (key, value) => saved.set(key, value),
  removeItem: (key) => saved.delete(key),
}));
const state = combine({ n: 1 }, (set) => ({ up: () => set(({ n }) => ({ n: n + 1 })) }));
const store = createStore(subscribeWithSelector(persist(state, { name: 'key', storage })));
const seen = [];
store.subscribe(
  ({ n }) => n,
  (n) => seen.push(n),
);
store.getState().up();
console.log(seen.join(), saved.get('key'));
```

### zustand with immer

```js
import { createStore } from 'zustand/vanilla';
import { immer } from 'zustand/middleware/immer';
const store = createStore(immer((set) => ({ a: { b: 1 }, up: () => set((state) => void state.a.b++) })));
const before = store.getState().a;
store.getState().up();
console.log(before.b, store.getState().a.b);
```

### jotai

```js
import { atom, createStore } from 'jotai/vanilla';
import { selectAtom, atomWithReset, RESET } from 'jotai/vanilla/utils';
const count = atom(1);
const double = atom((get) => get(count) * 2);
const back = atomWithReset(7);
const store = createStore();
store.set(count, 5);
store.set(back, 1);
store.set(back, RESET);
console.log(store.get(double), store.get(back), store.get(selectAtom(count, (value) => value + 1)));
```

### mobx, a class with annotations

```js
import { observable, autorun, computed, runInAction, makeObservable, action, configure, toJS } from 'mobx';
configure({ enforceActions: 'never' });
class Counter {
  n = 1;
  constructor() {
    makeObservable(this, { n: observable, twice: computed, up: action.bound });
  }
  get twice() {
    return this.n * 2;
  }
  up() {
    this.n++;
  }
}
const counter = new Counter();
const seen = [];
autorun(() => seen.push(counter.twice));
const { up } = counter;
up();
runInAction(() => (counter.n = 10));
console.log(seen.join(), JSON.stringify(toJS(observable({ a: [1] }))));
```

### mobx, flow

```js
import { makeAutoObservable, reaction, flow } from 'mobx';
class Store {
  items = [];
  constructor() {
    makeAutoObservable(this, { load: flow });
  }
  *load() {
    this.items = yield Promise.resolve([1, 2]);
  }
  get size() {
    return this.items.length;
  }
}
const store = new Store();
reaction(
  () => store.size,
  (size) => console.log('size', size),
);
store.load();
```

### valtio

```js
import { proxy, snapshot, subscribe } from 'valtio/vanilla';
import { proxyMap } from 'valtio/vanilla/utils';
const state = proxy({ a: { b: 1 }, map: proxyMap([['k', 1]]) });
subscribe(state, () => console.log(JSON.stringify(snapshot(state).a), state.map.get('k')));
state.a.b++;
```

### nanostores

```js
import { atom, computed, map, onMount } from 'nanostores';
const count = atom(1);
const double = computed(count, (value) => value * 2);
const seen = [];
onMount(count, () => void seen.push('mount'));
const stop = double.subscribe((value) => seen.push(value));
count.set(4);
stop();
const user = map({ name: 'a' });
user.setKey('name', 'b');
console.log(seen.join(), user.get().name);
```

### rxjs

```js
import { of, map, toArray, interval, take, Subject, ReplaySubject } from 'rxjs';
of(1, 2)
  .pipe(
    map((x) => x * 2),
    toArray(),
  )
  .subscribe((values) => console.log(values.join()));
interval(1)
  .pipe(take(2), toArray())
  .subscribe((values) => console.log(values.join(), new ReplaySubject() instanceof Subject));
```

### rxjs, the paths

```js
import { from, zip } from 'rxjs';
import { mergeMap, catchError, retry } from 'rxjs/operators';
import { TestScheduler } from 'rxjs/testing';
zip(from([1, 2]), from('ab'))
  .pipe(
    mergeMap(async (pair) => pair.join('')),
    retry(1),
    catchError(() => []),
  )
  .subscribe((value) => console.log(value));
const scheduler = new TestScheduler((actual, expected) => console.log(actual.length, expected.length));
scheduler.run(({ cold, expectObservable }) => expectObservable(cold('a-b|')).toBe('a-b|'));
```

### svelte stores

```js
import { writable, derived, get, readable } from 'svelte/store';
const count = writable(1);
const double = derived([count, readable(3)], ([a, b]) => a * b);
count.set(4);
console.log(get(double));
```

### solid

```js
import { createSignal, createMemo, createRoot } from 'solid-js/dist/solid.js';
createRoot((dispose) => {
  const [count, setCount] = createSignal(1);
  const double = createMemo(() => count() * 2);
  setCount(5);
  console.log(double());
  dispose();
});
```

### vue, reactivity

```js
import { reactive, computed, effect, ref, watchEffect, nextTick } from 'vue';
const state = reactive({ list: [1] });
const size = computed(() => state.list.length);
const seen = [];
effect(() => seen.push(size.value));
state.list.push(2);
const other = ref('a');
watchEffect(() => seen.push(other.value));
other.value = 'b';
nextTick(() => console.log(seen.join()));
```

## React

### react, hooks and context (no native)

```js
import React, { createElement as h, createContext, memo, useContext, useId, useMemo, useReducer, useState } from 'react';
import { renderToString } from 'react-dom/server';
const Theme = createContext('light');
const Show = memo(() => {
  const [first] = useState(() => 3);
  const [second] = useReducer(
    (state) => state,
    1,
    (start) => start + 1,
  );
  const style = useMemo(() => ({ color: 'red', marginTop: 4 }), []);
  return h('b', { style, id: useId() }, useContext(Theme), first, second);
});
console.log(renderToString(h(React.Suspense, null, h(Theme.Provider, { value: 'dark' }, h(Show)))));
```

### react, without a document

```js
import { createElement as h, createContext, useContext, useEffect, useMemo, useReducer, Component } from 'react';
import { create } from 'react-test-renderer';
const Theme = createContext('light');
function Count() {
  const [n, up] = useReducer((x) => x + 1, 1);
  useEffect(() => up(), []);
  return h('b', { theme: useContext(Theme) }, useMemo(() => n * 10, [n]));
}
class Shell extends Component {
  state = { ready: false };
  componentDidMount() {
    this.setState({ ready: true });
  }
  render() {
    return h(Theme.Provider, { value: 'dark' }, this.state.ready ? h(Count) : 'no');
  }
}
const tree = create(h(Shell));
setTimeout(() => console.log(JSON.stringify(tree.toJSON())), 50);
```

### react, classes and refs (no native)

```js
import { Children, Component, createElement as h, forwardRef } from 'react';
import { renderToString } from 'react-dom/server';
class Counter extends Component {
  static getDerivedStateFromProps({ by }) {
    return { by };
  }
  state = {};
  render() {
    return h('i', null, this.state.by, this.props.children);
  }
}
const Input = forwardRef((props, ref) => h('input', { ...props, ref }));
const items = Children.map([1, 2], (value) => h('u', null, value));
console.log(renderToString(h(Counter, { by: 2 }, h(Input, { defaultValue: 'a', readOnly: true }), items)));
```

### react, a stream (node)

```js
import { createElement as h, lazy, Suspense } from 'react';
import { renderToStaticMarkup, renderToPipeableStream } from 'react-dom/server';
import { Writable } from 'node:stream';
const Late = lazy(async () => ({ default: () => h('b', null, 'late') }));
let text = '';
const out = new Writable({
  write(chunk, _, done) {
    text += chunk;
    done();
  },
  final(done) {
    console.log(text.includes('<b>late</b>'));
    done();
  },
});
const page = h('div', null, h(Suspense, { fallback: '...' }, h(Late)));
const { pipe } = renderToPipeableStream(page, { onAllReady: () => pipe(out) });
console.log(renderToStaticMarkup(h('p', { dangerouslySetInnerHTML: { __html: '<i>x</i>' } })));
```

### react, the jsx runtime (no native)

```js
import { jsx, jsxs, Fragment } from 'react/jsx-runtime';
import { renderToStaticMarkup } from 'react-dom/server';
console.log(renderToStaticMarkup(jsxs(Fragment, { children: [jsx('a', { href: '/', children: 1 }, 'k'), 'b'] })));
```

### react in a document (document, no native)

```js
import { createElement as h, useEffect, useRef, useState } from 'react';
import { createRoot } from 'react-dom/client';
import { flushSync, createPortal } from 'react-dom';
const root = document.getElementById('root');
function Counter() {
  const [count, setCount] = useState(0);
  const ref = useRef(null);
  useEffect(() => void (ref.current.title = 'effect'), []);
  const button = h('button', { ref, onClick: () => setCount((value) => value + 1) }, 'count ', count);
  return [button, createPortal('portal', document.head, 'p')];
}
flushSync(() => createRoot(root).render(h(Counter)));
flushSync(() => root.firstChild.click());
setTimeout(() => console.log(root.innerHTML, document.head.textContent.endsWith('portal')), 30);
```

### react-redux (document, no native)

```js
import { createElement as h } from 'react';
import { createRoot } from 'react-dom/client';
import { flushSync } from 'react-dom';
import { configureStore, createSlice } from '@reduxjs/toolkit';
import { Provider, useDispatch, useSelector } from 'react-redux';
const root = document.getElementById('root');
const { reducer, actions } = createSlice({ name: 'n', initialState: 1, reducers: { up: (state) => state + 1 } });
function View() {
  const dispatch = useDispatch();
  return h('button', { onClick: () => dispatch(actions.up()) }, useSelector((state) => state));
}
flushSync(() => createRoot(root).render(h(Provider, { store: configureStore({ reducer }) }, h(View))));
flushSync(() => root.firstChild.click());
setTimeout(() => console.log(root.innerHTML), 30);
```

### zustand in react (document, no native)

```js
import { createElement as h } from 'react';
import { createRoot } from 'react-dom/client';
import { flushSync } from 'react-dom';
import { create } from 'zustand';
import { useShallow } from 'zustand/react/shallow';
const root = document.getElementById('root');
const useStore = create((set) => ({ n: 1, up: () => set(({ n }) => ({ n: n + 1 })) }));
function View() {
  const [n, up] = useStore(useShallow((state) => [state.n, state.up]));
  return h('button', { onClick: up }, n);
}
flushSync(() => createRoot(root).render(h(View)));
flushSync(() => root.firstChild.click());
setTimeout(() => console.log(root.innerHTML), 30);
```

### jotai in react (document, no native)

```js
import { createElement as h } from 'react';
import { createRoot } from 'react-dom/client';
import { flushSync } from 'react-dom';
import { atom, useAtom, Provider } from 'jotai';
const root = document.getElementById('root');
const count = atom(1);
const square = atom((get) => get(count) ** 2);
function View() {
  const [n, set] = useAtom(count);
  return h('button', { onClick: () => set(n + 2) }, useAtom(square)[0]);
}
flushSync(() => createRoot(root).render(h(Provider, null, h(View))));
flushSync(() => root.firstChild.click());
setTimeout(() => console.log(root.innerHTML), 30);
```

### mobx-react-lite (document, no native)

```js
import { createElement as h } from 'react';
import { createRoot } from 'react-dom/client';
import { flushSync } from 'react-dom';
import { observable, runInAction } from 'mobx';
import { observer } from 'mobx-react-lite';
const root = document.getElementById('root');
const state = observable({ n: 1 });
const View = observer(() => h('b', null, state.n));
flushSync(() => createRoot(root).render(h(View)));
setTimeout(() => {
  runInAction(() => (state.n = 5));
  setTimeout(() => console.log(root.innerHTML), 30);
}, 30);
```

### react-query (document, no native)

```js
import { createElement as h, useEffect } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider, useQuery } from '@tanstack/react-query';
const root = document.getElementById('root');
const app = createRoot(root);
const client = new QueryClient();
function View() {
  const { data, status } = useQuery({ queryKey: ['a'], queryFn: async () => 'loaded' });
  useEffect(() => {
    if (status === 'pending') return;
    // Wait for React to finish committing. Removing the observer can schedule a cache timer.
    queueMicrotask(() => {
      const html = root.innerHTML;
      app.unmount();
      client.clear();
      if (status !== 'success') throw new Error('query failed');
      console.log(html);
    });
  }, [status]);
  return h('b', null, status, data);
}
app.render(h(QueryClientProvider, { client }, h(View)));
```

### react-table (no native)

```js
import { createElement as h } from 'react';
import { renderToString } from 'react-dom/server';
import { useReactTable, getCoreRowModel, getSortedRowModel, flexRender, createColumnHelper } from '@tanstack/react-table';
const helper = createColumnHelper();
const columns = [helper.accessor('a', { cell: (info) => h('i', null, info.getValue()) })];
function Table() {
  const table = useReactTable({
    data: [{ a: 2 }, { a: 1 }],
    columns,
    state: { sorting: [{ id: 'a', desc: false }] },
    getCoreRowModel: getCoreRowModel(),
    getSortedRowModel: getSortedRowModel(),
  });
  const cells = table.getRowModel().rows.flatMap((row) => row.getVisibleCells());
  return cells.map((cell) => h('td', { key: cell.id }, flexRender(cell.column.columnDef.cell, cell.getContext())));
}
console.log(renderToString(h(Table)));
```

### react-hook-form with zod (document, no native)

```js
import { createElement as h } from 'react';
import { createRoot } from 'react-dom/client';
import { flushSync } from 'react-dom';
import { useForm } from 'react-hook-form';
import { zodResolver } from '@hookform/resolvers/zod';
import { z } from 'zod/v3';
const root = document.getElementById('root');
const resolver = zodResolver(z.object({ a: z.string().min(2, 'short') }));
function View() {
  const { register, handleSubmit, formState } = useForm({ resolver, defaultValues: { a: 'x' } });
  return h('form', { onSubmit: handleSubmit(() => {}) }, h('input', register('a')), formState.errors.a?.message);
}
flushSync(() => createRoot(root).render(h(View)));
root.firstChild.dispatchEvent(new window.Event('submit', { bubbles: true, cancelable: true }));
setTimeout(() => console.log(root.textContent), 100);
```

### formik (document, no native)

```js
import { createElement as h } from 'react';
import { createRoot } from 'react-dom/client';
import { Formik, Form, Field, ErrorMessage } from 'formik';
const root = document.getElementById('root');
const options = {
  initialValues: { a: '' },
  initialTouched: { a: true },
  validateOnMount: true,
  validate: () => ({ a: 'needed' }),
  onSubmit() {},
};
createRoot(root).render(h(Formik, options, h(Form, { action: '#' }, h(Field, { name: 'a' }), h(ErrorMessage, { name: 'a' }))));
// Validation on mount commits after the input. Read the actual message once it appears,
// or report the last DOM state if the render never completes.
const observer = new MutationObserver(() => {
  if (root.textContent && root.querySelector('input')) report();
});
const deadline = setTimeout(report, 2000);
function report() {
  observer.disconnect();
  clearTimeout(deadline);
  console.log(root.textContent, root.querySelector('input').name);
}
observer.observe(root, { childList: true, characterData: true, subtree: true });
```

### react-i18next (no native)

```js
import { createElement as h } from 'react';
import { renderToString } from 'react-dom/server';
import i18next from 'i18next';
import { initReactI18next, useTranslation, Trans } from 'react-i18next';
const translation = { a: 'hi {{name}}', b: 'a <1>link</1>' };
i18next.use(initReactI18next).init({ lng: 'en', resources: { en: { translation } }, showSupportNotice: false });
function View() {
  const { t } = useTranslation();
  return h('p', null, t('a', { name: 'x' }), h(Trans, { i18nKey: 'b' }, 'a ', h('a', null, 'link')));
}
console.log(renderToString(h(View)));
```

### styled-components (document, no native)

```js
import { createElement as h } from 'react';
import { renderToString } from 'react-dom/server';
import { styled, ServerStyleSheet, css, ThemeProvider, keyframes } from 'styled-components';
const spin = keyframes`to { top: 0; }`;
const big = css`font-size: 2em;`;
const Button = styled.b.attrs({ title: 't' })`
  color: ${({ theme }) => theme.main};
  animation: ${spin} 1s;
  ${({ $big }) => $big && big}
`;
const Wide = styled(Button)`width: 9px;`;
console.log(renderToString(h(ThemeProvider, { theme: { main: 'red' } }, h(Wide, { $big: true }, 'x'))).replace(/class="[^"]*"/, ''));
console.log(typeof ServerStyleSheet, spin.getName().length > 0, big.join('').includes('2em'));
```

### emotion, css (document)

```js
import { css, cache, keyframes, cx } from '@emotion/css';
const name = css({ color: 'red', '&:hover': { color: 'blue' } });
console.log(Object.keys(cache.registered).length, cx(name, css({ top: 0 })) === name, keyframes({ to: { top: 0 } }).length > 0);
console.log(Object.values(cache.registered)[0]);
```

### emotion, react (document, no native)

```js
import { createRoot } from 'react-dom/client';
import { flushSync } from 'react-dom';
import { jsx, css, ThemeProvider, Global } from '@emotion/react';
import styled from '@emotion/styled';
const root = document.getElementById('root');
const Box = styled.div(({ theme }) => ({ color: theme.main }));
const page = jsx(ThemeProvider, { theme: { main: 'red' } }, jsx(Global, { styles: css({ body: { margin: 0 } }) }), jsx(Box, { css: { top: 1 } }, 'x'));
flushSync(() => createRoot(root).render(page));
console.log(root.textContent, window.getComputedStyle(root.firstChild).color, document.querySelectorAll('style').length);
```

### goober (no native)

```js
import { css, setup, styled, extractCss } from 'goober';
import { createElement } from 'react';
import { renderToString } from 'react-dom/server';
setup(createElement);
const target = { data: '' };
const Box = styled('b').bind({ target })`color: red;`;
console.log(/^<b class="go\d+">x<\/b>$/.test(renderToString(createElement(Box, null, 'x'))), target.data, typeof css, typeof extractCss);
```

### react-spring (no native)

```js
import { createElement as h } from 'react';
import { renderToString } from 'react-dom/server';
import { useSpring, animated, config, to } from '@react-spring/web';
const View = () => {
  const { x } = useSpring({ from: { x: 1 }, x: 2, config: config.stiff });
  return h(animated.div, { style: { opacity: to([x], (value) => value / 2) } }, 'x');
};
console.log(renderToString(h(View)));
```

### radix dialog and tabs (document, no native)

```js
import { createElement as h } from 'react';
import { createRoot } from 'react-dom/client';
import { flushSync } from 'react-dom';
import * as Dialog from '@radix-ui/react-dialog';
import * as Tabs from '@radix-ui/react-tabs';
const root = document.getElementById('root');
const dialog = h(Dialog.Root, { defaultOpen: true }, h(Dialog.Portal, null, h(Dialog.Content, null, h(Dialog.Title, null, 'title'), h(Dialog.Description, null, 'text'))));
const tabs = h(Tabs.Root, { defaultValue: 'b' }, h(Tabs.List, null, h(Tabs.Trigger, { value: 'a' }, 'A')), h(Tabs.Content, { value: 'b' }, 'content b'));
flushSync(() => createRoot(root).render([h('div', { key: 1 }, dialog), h('div', { key: 2 }, tabs)]));
setTimeout(() => {
  console.log(document.querySelector('[role=dialog]').textContent, root.textContent);
  process.exit(0);
}, 50);
```

### recharts (document, no native)

```js
import { createElement as h } from 'react';
import { createRoot } from 'react-dom/client';
import { flushSync } from 'react-dom';
import { LineChart, Line, XAxis } from 'recharts';
const root = document.getElementById('root');
const chart = h(LineChart, { width: 100, height: 50, data: [{ a: 1 }, { a: 3 }] }, h(XAxis), h(Line, { dataKey: 'a', isAnimationActive: false }));
flushSync(() => createRoot(root).render(chart));
setTimeout(() => {
  console.log(/^M5,11\.66\d*L95,5$/.test(root.querySelector('.recharts-line-curve').getAttribute('d')));
  process.exit(0);
}, 100);
```

### react-transition-group and prop-types (no native)

```js
import { createElement as h } from 'react';
import { renderToString } from 'react-dom/server';
import { Transition, TransitionGroup, CSSTransition } from 'react-transition-group';
import PropTypes from 'prop-types';
const item = h(Transition, { in: true, timeout: 1 }, (state) => h('b', null, state));
console.log(renderToString(h(TransitionGroup, null, item)), typeof CSSTransition, typeof PropTypes.shape({}).isRequired);
```

### react-virtualized (document, no native)

```js
import { createElement as h } from 'react';
import { renderToString } from 'react-dom/server';
import { AutoSizer, List } from 'react-virtualized';
const list = h(List, { width: 9, height: 20, rowHeight: 10, rowCount: 9, overscanRowCount: 0, rowRenderer: ({ key, index }) => h('i', { key }, index) });
console.log(renderToString(list).includes('ReactVirtualized__Grid'), typeof AutoSizer);
```

### react-select, react-is and friends

```js
import { createElement as h, Fragment, memo } from 'react';
import { isElement, isMemo, typeOf } from 'react-is';
import isEqual from 'react-fast-compare';
import hoist from 'hoist-non-react-statics';
import memoizeOne from 'memoize-one';
const target = hoist(() => null, Object.assign(() => null, { own: 1, displayName: 'x' }));
let calls = 0;
const once = memoizeOne((value) => (calls++, value));
once(1);
once(1);
console.log(isElement(h('b')), isMemo(h(memo(() => null))), String(typeOf(h(Fragment))), isEqual({ a: [1] }, { a: [1] }), target.own, calls);
```

### react-native-web (document, no native)

```js
import { createElement as h } from 'react';
import { renderToString } from 'react-dom/server';
import { AppRegistry, StyleSheet, Text, View, Platform } from 'react-native-web';
const styles = StyleSheet.create({ box: { padding: 4 } });
AppRegistry.registerComponent('app', () => () => h(View, { style: styles.box }, h(Text, null, 'hi')));
const { element, getStyleElement } = AppRegistry.getApplication('app');
console.log(Platform.OS, renderToString(element).includes('hi'), renderToString(getStyleElement()).includes('padding'));
```

### preact (document)

```js
import { h, options, render } from 'preact';
import { useState, useContext } from 'preact/hooks';
import { createContext } from 'preact';
const Theme = createContext('light');
const Show = () => h('b', { class: useContext(Theme) }, useState(2)[0]);
const root = document.getElementById('root');
render(h(Show), root);
console.log(root.innerHTML, typeof options);
```

### vue, a component on the server

```js
import { createSSRApp, h, ref, computed, provide, inject, defineComponent } from 'vue';
import { renderToString } from 'vue/server-renderer';
const Child = defineComponent({ props: { n: Number }, setup: (props) => () => h('i', null, [props.n, inject('key')]) });
const app = createSSRApp({
  setup() {
    const count = ref(2);
    const double = computed(() => count.value * 2);
    provide('key', 'given');
    return () => h('b', { class: ['x', { y: true }] }, h(Child, { n: double.value }));
  },
});
renderToString(app).then(console.log);
```

### vue, templates (no native)

```js
import { compile, createSSRApp } from 'vue/dist/vue.esm-bundler.js';
import { renderToString } from 'vue/server-renderer';
import { compile as toCode } from '@vue/compiler-dom';
const render = compile('<b v-for="n in 2">{{ n + own }}</b>');
renderToString(createSSRApp({ render, data: () => ({ own: 1 }) })).then((html) => {
  console.log(html, toCode('<a :b="c"/>').code.includes('_openBlock'));
});
```

### svelte on the server (node)

```js
import { compile } from 'svelte/compiler';
import { render } from 'svelte/server';
const { js } = compile('<script>let { n = 2 } = $props();</script><b>{n * 2}</b>', { generate: 'server', dev: false });
console.log(js.code.includes('export default function'), typeof render);
```

## Graphics

### d3

```js
import { selection, scaleLinear, format, timeFormat, forceSimulation, interpolateViridis } from 'd3';
console.log(typeof selection.prototype.transition, typeof selection.prototype.interrupt, scaleLinear([0, 1], [0, 10])(0.5));
console.log(format(',.2f')(1234.5), timeFormat('%B')(new Date(2024, 0, 5)), forceSimulation([{}]).stop().nodes().length, interpolateViridis(0.5));
```

### d3, all in a document (document, no native)

```js
import * as d3 from 'd3';
const svg = d3.select('#root').append('svg');
const x = d3.scaleBand(['a', 'b'], [0, 100]);
svg.append('g').call(d3.axisBottom(x));
svg.selectAll('path').data(d3.pie()([1, 3])).join('path').attr('d', d3.arc().innerRadius(0).outerRadius(5));
svg.transition().duration(1).attr('width', 7).on('end', () => console.log(svg.attr('width'), svg.selectAll('.tick').size(), svg.selectAll('path').size()));
```

### d3-transition, only imported

```js
import { selection } from 'd3-selection';
import 'd3-transition';
console.log(typeof selection.prototype.transition);
```

### d3-transition, a name of it

```js
import { selection } from 'd3-selection';
import { transition } from 'd3-transition';
console.log(typeof transition, typeof selection.prototype.transition);
```

### d3-format, the default locale

```js
import { format, formatPrefix, formatDefaultLocale } from 'd3-format';
console.log(format('$,.2f')(1234.5), formatPrefix(',.0', 1e-6)(0.00042));
formatDefaultLocale({ decimal: ',', thousands: '.', grouping: [3], currency: ['', ' €'] });
console.log(format('$,.2f')(1234.5));
```

### d3-time-format

```js
import { timeFormat, utcParse } from 'd3-time-format';
console.log(timeFormat('%A %B')(new Date(2024, 0, 5)), +utcParse('%Y-%m-%d')('2024-01-05'));
```

### d3-geo and d3-hierarchy

```js
import { geoPath, geoMercator, geoArea } from 'd3-geo';
import { hierarchy, tree, treemap } from 'd3-hierarchy';
import { path } from 'd3-path';
const root = tree().size([10, 10])(hierarchy({ children: [{}, {}] }));
console.log(root.leaves().map(({ x }) => x).join(), typeof treemap, geoArea({ type: 'Sphere' }).toFixed(3));
console.log(geoPath(geoMercator().scale(1))({ type: 'Point', coordinates: [0, 0] }).length, String(path()));
```

### three

```js
import { Vector3, Matrix4, BoxGeometry, ShaderLib, Color, UniformsLib } from 'three';
console.log(new Vector3(1, 2, 3).applyMatrix4(new Matrix4().makeTranslation(1, 1, 1)).toArray().join(), new BoxGeometry().index.count);
console.log(ShaderLib.basic.vertexShader.includes('#include <common>'), new Color('red').getHexString(), 'fog' in UniformsLib);
```

### three, objects from JSON

```js
import { Mesh, BoxGeometry, MeshBasicMaterial, ObjectLoader, Scene, Raycaster, Vector3 } from 'three';
const scene = new Scene();
scene.add(new Mesh(new BoxGeometry(), new MeshBasicMaterial({ color: 0xff0000 })));
const copy = new ObjectLoader().parse(scene.toJSON());
copy.updateMatrixWorld(true);
const hits = new Raycaster(new Vector3(0, 0, 5), new Vector3(0, 0, -1)).intersectObjects(copy.children);
console.log(copy.children[0].material.color.getHexString(), hits[0].distance);
```

### chart.js, auto

```js
import Chart from 'chart.js/auto';
console.log(Object.keys(Chart.registry.controllers.items).sort().join(), Object.keys(Chart.defaults.scales).length);
```

### chart.js, registered by hand

```js
import { Chart, registerables, defaults, Ticks, BarController } from 'chart.js';
Chart.register(...registerables);
console.log(Object.keys(Chart.registry.elements.items).sort().join(), defaults.font.size, Object.keys(Ticks.formatters).join());
console.log(BarController.id, Object.keys(BarController.defaults).join(), Chart.defaults.datasets.bar.categoryPercentage);
```

### react-chartjs-2 (no native)

```js
import { createElement as h } from 'react';
import { renderToString } from 'react-dom/server';
import { Chart } from 'chart.js';
import { Line, Bar } from 'react-chartjs-2';
console.log(renderToString(h(Line, { data: { datasets: [] } })), typeof Bar, Chart.registry.controllers.get('line').id);
```

### echarts, parts of it

```js
import * as echarts from 'echarts/core';
import { BarChart } from 'echarts/charts';
import { GridComponent } from 'echarts/components';
import { SVGRenderer } from 'echarts/renderers';
echarts.use([BarChart, GridComponent, SVGRenderer]);
const chart = echarts.init(null, null, { renderer: 'svg', ssr: true, width: 100, height: 50 });
chart.setOption({ animation: false, xAxis: { type: 'category', data: ['a', 'b'] }, yAxis: {}, series: [{ type: 'bar', data: [1, 2] }] });
console.log((chart.renderToSVGString().match(/<path/g) ?? []).length);
chart.dispose();
```

### echarts, all of it

```js
import * as echarts from 'echarts';
const chart = echarts.init(null, 'dark', { renderer: 'svg', ssr: true, width: 100, height: 50 });
chart.setOption({ animation: false, title: { text: 'title' }, series: [{ type: 'pie', data: [1, 2] }] });
console.log(chart.renderToSVGString().includes('title'), typeof echarts.registerTheme);
chart.dispose();
```

### konva (document, no native)

```js
import Konva from 'konva/lib/Core.js';
import { Rect } from 'konva/lib/shapes/Rect.js';
const rect = new Rect({ width: 4, height: 5, x: 1 });
const group = new Konva.Group({ x: 10 });
group.add(rect);
console.log(rect.getAbsolutePosition().x, group.find('Rect').length, JSON.parse(rect.toJSON()).className);
```

### gl-matrix, dagre and layout

```js
import { vec3, mat4 } from 'gl-matrix';
import { Delaunay } from 'd3-delaunay';
import Delaunator from 'delaunator';
console.log(vec3.transformMat4([], [1, 2, 3], mat4.fromTranslation([], [1, 1, 1])).join(), Delaunator.from([[0, 0], [1, 0], [0, 1]]).triangles.length);
console.log([...Delaunay.from([[0, 0], [1, 0], [0, 1]]).neighbors(0)].length);
```

### roughjs and svg paths

```js
import rough from 'roughjs';
import { SVGPathData } from 'svg-pathdata';
const generator = rough.generator({ options: { seed: 1 } });
console.log(generator.toPaths(generator.rectangle(0, 0, 10, 10)).length, new SVGPathData('M0 0l1 1').toAbs().encode());
```

### cytoscape and a layout

```js
import cytoscape from 'cytoscape';
import fcose from 'cytoscape-fcose';
cytoscape.use(fcose);
const graph = cytoscape({ headless: true, elements: [{ data: { id: 'a' } }, { data: { id: 'b' } }, { data: { source: 'a', target: 'b' } }] });
console.log(graph.nodes().length, graph.$('#a').neighborhood().length, typeof graph.layout({ name: 'fcose' }).run);
```

### tinycolor, color, polished colours

```js
import tinycolor from 'tinycolor2';
import Color from 'color';
import tinygradient from 'tinygradient';
console.log(tinycolor('red').darken().toHexString(), tinycolor.readability('#000', '#fff'), new Color('red').darken(0.5).hex(), Color.rgb(1, 2, 3).string());
console.log(tinygradient(['red', 'blue']).rgbAt(0.5).toHexString());
```

## Text and markup

### prismjs, languages

```js
import Prism from 'prismjs';
import 'prismjs/components/prism-typescript.js';
import 'prismjs/components/prism-jsx.js';
import 'prismjs/components/prism-tsx.js';
console.log(Prism.highlight('let a: number', Prism.languages.typescript, 'typescript'), Object.keys(Prism.languages).includes('tsx'));
```

### prismjs, all languages by the loader (node)

```js
import Prism from 'prismjs';
import 'prismjs/components/prism-python.js';
import 'prismjs/plugins/line-numbers/prism-line-numbers.js';
console.log(Prism.highlight('def a(): pass', Prism.languages.python, 'python'));
```

### marked

```js
import { marked, Marked } from 'marked';
marked.use({ renderer: { strong: () => '!' } });
console.log(marked.parse('# a\n*b* **c**'), new Marked().parse('- x\n- [ ] y'));
```

### markdown-it

```js
import MarkdownIt from 'markdown-it';
const md = new MarkdownIt({ linkify: true, typographer: true }).use((self) => (self.renderer.rules.hr = () => '--'));
console.log(md.render('# a\nhttp://b.com &amp; "c"\n\n---'));
```

### remark and rehype (document)

```js
import { unified } from 'unified';
import remarkParse from 'remark-parse';
import remarkGfm from 'remark-gfm';
import remarkRehype from 'remark-rehype';
import rehypeStringify from 'rehype-stringify';
const pipeline = unified().use(remarkParse).use(remarkGfm).use(remarkRehype).use(rehypeStringify);
console.log(String(pipeline.processSync('# a\n\n| b |\n| - |\n| ~c~ |')));
```

### mdast (document)

```js
import { fromMarkdown } from 'mdast-util-from-markdown';
import { toMarkdown } from 'mdast-util-to-markdown';
import { visit } from 'unist-util-visit';
const tree = fromMarkdown('*a* [b](c)');
visit(tree, 'text', (node) => void (node.value += '!'));
console.log(toMarkdown(tree));
```

### katex

```js
import katex from 'katex';
import 'katex/contrib/mhchem';
console.log(katex.renderToString('\\frac{a}{b}').includes('mfrac'), katex.renderToString('\\ce{H2O}').includes('H'));
```

### shiki

```js
import { createHighlighterCoreSync } from '@shikijs/core';
import { createJavaScriptRegexEngine } from '@shikijs/engine-javascript';
import json from '@shikijs/langs/json';
import nord from '@shikijs/themes/nord';
const shiki = createHighlighterCoreSync({ langs: [json], themes: [nord], engine: createJavaScriptRegexEngine() });
console.log(shiki.codeToHtml('{"a":1}', { lang: 'json', theme: 'nord' }));
```

### htmlparser2 and cheerio (no native)

```js
import { parseDocument, DomUtils } from 'htmlparser2';
import * as cheerio from 'cheerio';
console.log(DomUtils.textContent(parseDocument('<p>a&amp;b</p>')), cheerio.load('<ul><li>1<li>2</ul>')('li').last().text());
```

### parse5 and entities

```js
import { parseFragment, serialize } from 'parse5';
import { decode, encode } from 'html-entities';
import he from 'he';
console.log(serialize(parseFragment('<b>x<i>y</b>')), decode('&lt;&eacute;'), encode('<é>', { mode: 'nonAscii' }), he.encode('©', { useNamedReferences: true }));
```

### linkifyjs

```js
import * as linkify from 'linkifyjs';
linkify.registerCustomProtocol('own');
console.log(linkify.find('see a.com or own:x').map(({ href }) => href).join());
```

### dompurify (document, no native)

```js
import DOMPurify from 'dompurify';
DOMPurify.addHook('afterSanitizeAttributes', (node) => node.hasAttribute('href') && node.setAttribute('rel', 'x'));
console.log(DOMPurify.isSupported, DOMPurify.sanitize('<a href="/" onclick="x()">a<script>b</script></a>'));
```

### tiptap and prosemirror (document, no native)

```js
import { Editor } from '@tiptap/core';
import StarterKit from '@tiptap/starter-kit';
const editor = new Editor({ element: document.getElementById('root'), extensions: [StarterKit], content: '<p>a <strong>b</strong></p>' });
editor.chain().selectAll().toggleItalic().run();
console.log(editor.getHTML());
process.exit(0);
```

### slugify, change-case and lodash of one function

```js
import slugify from 'slugify';
import dedent from 'dedent';
import camelCase from 'lodash.camelcase';
import startCase from 'lodash.startcase';
slugify.extend({ '☢': 'radioactive' });
console.log(slugify('a ☢ b', '_'), camelCase('foo bar'), startCase('fooBar'), dedent('\n  a\n    b\n'));
```

### i18next

```js
import i18next from 'i18next';
i18next.init({
  lng: 'en',
  showSupportNotice: false,
  resources: { en: { translation: { a: 'x {{b}}', c_one: 'one', c_other: 'many', d: '$t(a)' } } },
});
console.log(i18next.t('a', { b: 1 }), i18next.t('c', { count: 2 }), i18next.t('d', { b: 2 }));
```

### intl-messageformat

```js
import { IntlMessageFormat } from 'intl-messageformat';
const text = '{n, plural, one {# a} other {# b}} {d, number, percent}';
console.log(new IntlMessageFormat(text, 'en').format({ n: 2, d: 0.5 }));
```

### formatjs polyfills

```js
import '@formatjs/intl-pluralrules/polyfill-force.js';
import '@formatjs/intl-pluralrules/locale-data/en.js';
console.log(new Intl.PluralRules('en', { type: 'ordinal' }).select(2), Intl.PluralRules.polyfilled);
```

## Languages and tools

### acorn

```js
import { parse, tokTypes, Parser } from 'acorn';
import jsx from 'acorn-jsx';
import { simple } from 'acorn-walk';
const names = [];
simple(parse('a => a ** b', { ecmaVersion: 2022 }), { Identifier: ({ name }) => names.push(name) });
console.log(names.join(), Object.keys(tokTypes).length, Parser.extend(jsx()).parse('<a/>', { ecmaVersion: 2022 }).body[0].expression.type);
```

### babel, the parser

```js
import { parse } from '@babel/parser';
console.log(parse('let a: number = <T,>(x: T) => x', { plugins: ['typescript', 'jsx'] }).program.body[0].declarations[0].init.type);
```

### babel, types and generator

```js
import { parse } from '@babel/parser';
import generate from '@babel/generator';
import traverse from '@babel/traverse';
import * as t from '@babel/types';
const tree = parse('a?.b');
(traverse.default ?? traverse)(tree, { Identifier: ({ node }) => void (node.name += '1') });
console.log((generate.default ?? generate)(tree).code, t.isIdentifier(t.identifier('x')), t.VISITOR_KEYS.IfStatement.join());
```

### babel, all of it (node)

```js
import babel from '@babel/standalone';
console.log(babel.transform('const a = () => <b/>', { presets: ['react'], plugins: ['transform-arrow-functions'] }).code);
```

### esprima, escodegen and recast

```js
import esprima from 'esprima';
import escodegen from 'escodegen';
import { generate } from 'astring';
const tree = esprima.parseScript('if (a) { b(1) }');
console.log(escodegen.generate(tree), generate(tree));
```

### typescript (node)

```js
import ts from 'typescript';
console.log(ts.transpileModule('enum A { B }; let x: A = A.B', { compilerOptions: { target: ts.ScriptTarget.ES2020 } }).outputText);
```

### terser (node)

```js
import { minify } from 'terser';
minify('function a(first) { return first + 1 + 1 } a(2)').then(({ code }) => console.log(code));
```

### magic-string and source maps

```js
import MagicString from 'magic-string';
import { TraceMap, originalPositionFor } from '@jridgewell/trace-mapping';
import { SourceMapConsumer } from 'source-map-js';
const text = new MagicString('let a = 1').overwrite(4, 5, 'name').prepend('/**/');
const map = text.generateMap({ source: 'a.js', hires: true, includeContent: true });
console.log(String(text), originalPositionFor(new TraceMap(map.toString()), { line: 1, column: 8 }).column, new SourceMapConsumer(JSON.parse(map.toString())).sources.join());
```

### postcss

```js
import postcss, { Declaration } from 'postcss';
import nested from 'postcss-nested';
import parser from 'postcss-selector-parser';
const plugin = { postcssPlugin: 'x', Declaration: (node) => void (node.value === 'red' && (node.value = 'blue')) };
console.log(postcss([nested, plugin]).process('a{b{color:red}}', { from: undefined }).css, String(new Declaration({ prop: 'a', value: 'b' })));
console.log(parser((root) => root.walkClasses((node) => void (node.value += '1'))).processSync('.a > .b'));
```

### css-tree and css-select

```js
import { parse, generate, lexer } from 'css-tree';
import { parse as parseSelector } from 'css-what';
import * as stylis from 'stylis';
console.log(generate(parse('a { color : red }')), lexer.matchProperty('color', 'red').error === null, parseSelector('a.b')[0].length);
console.log(stylis.serialize(stylis.compile('.a{b:c;&:hover{d:e}}'), stylis.stringify));
```

### clsx and classnames

```js
import clsx from 'clsx';
import classNames from 'classnames';
import bind from 'classnames/bind.js';
console.log(clsx('a', { b: 1 }), classNames(['a', { b: 0 }]), bind.bind({ a: 'x' })('a'));
```

### tailwindcss

```js
import { compile } from 'tailwindcss';
compile('@theme { --color-red: red; } @tailwind utilities;').then(({ build }) => console.log(build(['text-red', 'p-[3px]', 'none'])));
```

### graphql

```js
import { parse, print, buildSchema, graphqlSync, GraphQLScalarType, validate } from 'graphql';
import gql from 'graphql-tag';
const schema = buildSchema('type Query { a: Int }');
console.log(print(parse('{a b}')), JSON.stringify(graphqlSync({ schema, source: '{a}', rootValue: { a: 1 } })));
console.log(validate(schema, gql`{ none }`)[0].message, typeof GraphQLScalarType);
```

### apollo

```js
import { gql, InMemoryCache } from '@apollo/client/core/index.js';
const cache = new InMemoryCache({ typePolicies: { User: { keyFields: ['name'] } } });
cache.writeQuery({ query: gql`{ user { name } }`, data: { user: { __typename: 'User', name: 'a' } } });
console.log(JSON.stringify(cache.extract()));
```

## Data

### lodash-es

```js
import _, { debounce, template, chain } from 'lodash-es';
console.log(_([3, 1, 2]).sortBy().map((x) => x * 2).value().join(), template('a<%= b %>')({ b: 1 }), typeof debounce(() => 1).cancel);
console.log(_.templateSettings.imports._ === _, chain([1]).concat(2).value().join());
```

### lodash

```js
import _ from 'lodash';
_.mixin({ twice: (value) => value * 2 }, { chain: false });
console.log(_.chain([1, 2, 3]).filter((x) => x > 1).map((x) => x * 2).value().join(), _.VERSION, _(4).twice(), _.placeholder === _);
```

### lodash, functional

```js
import fp from 'lodash/fp.js';
import merge from 'lodash/merge.js';
console.log(fp.flow(fp.map((x) => x * 2), fp.sum)([1, 2]), JSON.stringify(merge({ a: [1] }, { a: [2, 3] })), fp.curry((a, b) => a + b)(1)(2));
```

### ramda

```js
import { pipe, map, filter, lensPath, set, __, divide } from 'ramda';
console.log(pipe(filter((x) => x > 1), map((x) => x * 2))([1, 2, 3]).join(), JSON.stringify(set(lensPath(['a', 'b']), 1, {})), divide(__, 2)(8));
```

### remeda and ts-pattern

```js
import { pipe, groupBy, mapValues } from 'remeda';
import { match, P } from 'ts-pattern';
console.log(JSON.stringify(pipe([1, 2, 3], groupBy((n) => (n % 2 ? 'odd' : 'even')), mapValues((all) => all.length))));
console.log(match({ a: [1, 2] }).with({ a: P.array(P.number) }, ({ a }) => a.length).otherwise(() => 0));
```

### fp-ts

```js
import { pipe } from 'fp-ts/lib/function.js';
import * as O from 'fp-ts/lib/Option.js';
import * as A from 'fp-ts/lib/Array.js';
console.log(JSON.stringify(pipe([1, 2], A.map((x) => x + 1), A.head, O.map((x) => x * 2))));
```

### effect

```js
import { Effect, Schema, DateTime, Option, Context, Layer, Schedule } from 'effect';
class Random extends Context.Tag('Random')() {}
const program = Effect.gen(function* () {
  const { next } = yield* Random;
  return (yield* next) + 1;
});
console.log(Effect.runSync(Effect.provide(program, Layer.succeed(Random, { next: Effect.succeed(1) }))), Option.getOrElse(Option.none(), () => 2));
console.log(Schema.decodeUnknownEither(Schema.Number)('a')._tag, DateTime.formatIso(DateTime.unsafeMake(0)));
Effect.runPromise(Effect.retry(Effect.fail('x'), Schedule.recurs(2)).pipe(Effect.catchAll(Effect.succeed))).then(console.log);
```

### immutable

```js
import { List, Map, Record, fromJS, isImmutable } from 'immutable';
const Point = Record({ x: 1, y: 2 });
console.log(String(Map({ a: 1 }).set('b', List([1])).setIn(['c', 'd'], 1)), new Point({ x: 5 }).y, isImmutable(fromJS({ a: [1] }).get('a')));
```

### yaml

```js
import { parse, stringify, parseDocument } from 'yaml';
console.log(JSON.stringify(parse('a: [1, 2]\nb: &x 3\nc: *x')), stringify({ a: [1] }), parseDocument('a: [').errors[0].code);
```

### js-yaml

```js
import yaml from 'js-yaml';
const schema = yaml.DEFAULT_SCHEMA.extend([new yaml.Type('!up', { kind: 'scalar', construct: (text) => text.toUpperCase() })]);
console.log(JSON.stringify(yaml.load('a: 2024-01-05\nb: !!set {x, y}\nc: !up d', { schema })), yaml.dump({ a: [1] }));
```

### smol-toml, ini, json5 and dotenv

```js
import { parse } from 'smol-toml';
import ini from 'ini';
import JSON5 from 'json5';
console.log(JSON.stringify([parse('[a]\nb = 1'), ini.parse('[a]\nb=1'), JSON5.parse("{a: 'b', /**/}")]));
```

### fast-xml-parser and xml2js

```js
import { XMLParser, XMLBuilder } from 'fast-xml-parser';
import xml2js from 'xml2js';
console.log(JSON.stringify(new XMLParser({ ignoreAttributes: false }).parse('<a b="1"><c>2</c></a>')), new XMLBuilder().build({ a: { b: 1 } }));
xml2js.parseStringPromise('<a b="1"><c>2</c></a>').then((result) => console.log(JSON.stringify(result), new xml2js.Builder({ headless: true }).buildObject({ a: 1 })));
```

### xlsx

```js
import * as XLSX from 'xlsx';
const book = XLSX.utils.book_new();
XLSX.utils.book_append_sheet(book, XLSX.utils.aoa_to_sheet([['a', 1], ['b', 2]]), 'S');
const copy = XLSX.read(XLSX.write(book, { type: 'array', bookType: 'xlsx' }), { type: 'array' });
console.log(XLSX.utils.sheet_to_csv(copy.Sheets.S), copy.SheetNames.join());
```

### protobufjs

```js
import protobuf from 'protobufjs';
const { root } = protobuf.parse('syntax = "proto3"; message A { int32 b = 1; }');
console.log(Array.from(root.lookupType('A').encode({ b: 5 }).finish()).join(), Object.keys(protobuf.wrappers).join(), 'google/protobuf/any.proto' in protobuf.common);
```

### decimal.js and big-integer

```js
import Decimal from 'decimal.js';
import bigInt from 'big-integer';
Decimal.set({ precision: 8 });
console.log(new Decimal(2).sqrt().toString(), bigInt(2).pow(100).toString());
```

### bn.js, long and base encodings

```js
import BN from 'bn.js';
import Long from 'long';
import bs58 from 'bs58';
import { fromByteArray } from 'base64-js';
console.log(new BN('ff', 16).mul(new BN(2)).toString(), Long.fromString('9007199254740993').add(1).toString());
console.log((bs58.default ?? bs58).encode(Uint8Array.of(1, 2, 3)), fromByteArray(Uint8Array.of(1, 2)));
```

### semver

```js
import semver from 'semver';
import satisfies from 'semver/functions/satisfies.js';
console.log(semver.inc('1.2.3', 'minor'), satisfies('1.2.3', '^1.0.0'), new semver.Range('>1 <3').test('2.0.0'), semver.coerce('v2').version);
```

### fuse, lunr and fast-equals

```js
import { deepEqual, circularDeepEqual } from 'fast-equals';
import deepmerge from 'deepmerge';
import { klona } from 'klona';
import { diffWords } from 'diff';
const loop = {};
loop.loop = loop;
console.log(deepEqual({ a: [1] }, { a: [1] }), circularDeepEqual(loop, loop), JSON.stringify(deepmerge({ a: [1] }, { a: [2] })), klona(new Map([[1, 2]])).size);
console.log(diffWords('a b', 'a c').length);
```

### minimatch, picomatch and micromatch

```js
import * as minimatch from 'minimatch';
import picomatch from 'picomatch';
import ignore from 'ignore';
const match = minimatch.minimatch ?? minimatch.default;
console.log(match('a/b.js', '**/*.js'), picomatch('*.{js,ts}')('a.ts'), ignore().add('*.log').ignores('a.log'));
```

### qs, query-string and url-parse

```js
import qs from 'qs';
import queryString from 'query-string';
import Url from 'url-parse';
console.log(qs.stringify({ a: { b: [1, 2] } }), JSON.stringify(qs.parse('a[b]=1')), JSON.stringify({ ...queryString.parse('?a=1&a=2') }), new Url('http://a.com:80/b?c', true).pathname);
```

### pako, fflate and crc-32

```js
import pako from 'pako';
import { gzipSync, strToU8, strFromU8 } from 'fflate';
import crc from 'crc-32';
console.log(pako.ungzip(gzipSync(strToU8('text')), { to: 'string' }), strFromU8(pako.inflate(pako.deflate('more'))), crc.str('a'));
```

### nanoid, uuid and hashes

```js
import { customAlphabet, nanoid } from 'nanoid';
import { v5, validate, NIL } from 'uuid';
import { sha256 } from '@noble/hashes/sha256';
import { bytesToHex } from '@noble/hashes/utils';
console.log(customAlphabet('a', 5)(), nanoid().length, v5('a', v5.URL), validate(NIL), bytesToHex(sha256('a')));
```

### crypto-js

```js
import CryptoJS from 'crypto-js';
import sha3 from 'crypto-js/sha3.js';
import hex from 'crypto-js/enc-hex.js';
console.log(CryptoJS.MD5('a').toString(), sha3('a').toString(hex).slice(0, 8), CryptoJS.AES.decrypt(CryptoJS.AES.encrypt('x', 'k'), 'k').toString(CryptoJS.enc.Utf8));
```

### ethers

```js
import { ethers, parseEther, keccak256, toUtf8Bytes } from 'ethers';
console.log(String(parseEther('1.5')), keccak256(toUtf8Bytes('a')), typeof ethers.Wallet);
```

### elliptic and tweetnacl

```js
import elliptic from 'elliptic';
import nacl from 'tweetnacl';
const key = new elliptic.ec('secp256k1').keyFromPrivate('01', 'hex');
console.log(key.getPublic(true, 'hex'), nacl.sign.keyPair.fromSeed(new Uint8Array(32)).publicKey.length);
```

## Requests and events

### axios

```js
import axios from 'axios';
const client = axios.create({ baseURL: 'http://a', adapter: async (config) => ({ data: '{"b":1}', status: 200, headers: {}, config }) });
client.interceptors.request.use((config) => (config.headers.set('X-Own', '1'), config));
console.log(axios.defaults.headers.common.Accept, client.getUri({ url: '/b', params: { c: 1 } }), axios.isAxiosError(new axios.AxiosError('x')));
client.get('/x').then(({ data, config }) => console.log(data.b, config.headers.get('x-own')));
```

### ky, ofetch and a fetch of its own

```js
import ky from 'ky';
import { ofetch } from 'ofetch';
const fetch = async (input) => new Response(JSON.stringify({ url: String(input.url ?? input) }), { headers: { 'content-type': 'application/json' } });
globalThis.fetch = fetch;
ky.get('http://a.com/b', { fetch, searchParams: { c: 1 } }).json().then(({ url }) => console.log(url));
console.log(typeof ofetch.create({ baseURL: 'http://a' }));
```

### query-core

```js
import { QueryClient, notifyManager, focusManager } from '@tanstack/query-core';
const client = new QueryClient();
client.fetchQuery({ queryKey: ['a'], queryFn: () => 5 }).then((value) => {
  console.log(value, client.getQueryData(['a']), typeof notifyManager.batch, focusManager.isFocused());
  client.clear();
});
```

### hono

```js
import { Hono } from 'hono';
import { cors } from 'hono/cors';
import { basicAuth } from 'hono/basic-auth';
const app = new Hono();
app.use(cors());
app.get('/a/:b', (context) => context.json(context.req.param()));
app.use('/c', basicAuth({ username: 'a', password: 'b' }));
app.request('/a/1').then(async (response) => console.log(await response.text(), response.headers.get('access-control-allow-origin')));
app.request('/c').then((response) => console.log(response.status));
```

### events

```js
import EventEmitter, { EventEmitter as Named } from 'eventemitter3';
import mitt from 'mitt';
import Node from 'events/events.js';
const emitter = new EventEmitter();
emitter.on('a', (value) => console.log(value, Named === EventEmitter));
emitter.emit('a', 1);
const small = mitt();
small.on('*', (type, value) => console.log(type, value));
small.emit('b', 2);
console.log(new Node().once('c', () => {}).listenerCount('c'), Node.defaultMaxListeners);
```

### socket.io, the parser

```js
import { Encoder, Decoder, PacketType } from 'socket.io-parser';
const decoder = new Decoder();
decoder.on('decoded', ({ data }) => console.log(data.join()));
const [text] = new Encoder().encode({ type: PacketType.EVENT, data: ['a', 1], nsp: '/' });
console.log(text);
decoder.add(text);
```

### supabase

```js
import { createClient } from '@supabase/supabase-js';
const client = createClient('http://a.com', 'key', {
  auth: { persistSession: false, autoRefreshToken: false },
  global: { fetch: async (url) => new Response(JSON.stringify([{ url: String(url) }]), { headers: { 'content-type': 'application/json' } }) },
});
client.from('t').select('a,b').eq('id', 1).then(({ data }) => (console.log(data[0].url), process.exit(0)));
```

### firebase, firestore

```js
import { initializeApp, getApps } from 'firebase/app';
import { getFirestore, collection, query, where } from 'firebase/firestore';
const store = getFirestore(initializeApp({ projectId: 'x' }));
console.log(store.type, query(collection(store, 'a'), where('b', '==', 1)).type, getApps().length);
setTimeout(() => process.exit(0), 10);
```

### firebase, auth

```js
import { initializeApp } from 'firebase/app';
import { getAuth, GoogleAuthProvider } from 'firebase/auth';
const auth = getAuth(initializeApp({ apiKey: 'k', projectId: 'x' }));
console.log(auth.name, GoogleAuthProvider.PROVIDER_ID);
setTimeout(() => process.exit(0), 10);
```

### algoliasearch

```js
import { algoliasearch } from 'algoliasearch';
const client = algoliasearch('app', 'key');
client.addAlgoliaAgent('own', '1');
console.log(typeof client.searchSingleIndex, client.appId);
```

### sentry

```js
import { init, captureMessage, getCurrentScope, defaultStackParser } from '@sentry/browser';
const events = [];
const transport = () => ({ send: async () => ({}), flush: async () => true });
init({ dsn: 'http://a@b.com/1', transport, beforeSend: (event) => (events.push(event), null), integrations: [], defaultIntegrations: false });
getCurrentScope().setTag('a', 'b');
captureMessage('text');
setTimeout(() => console.log(events[0]?.message, events[0]?.tags.a, typeof defaultStackParser), 10);
```

## Classes, registries and polyfills

### core-js

```js
import 'core-js/actual/array/group-by.js';
import 'core-js/actual/set/union.js';
import 'core-js/actual/promise/try.js';
import 'core-js/stable/structured-clone.js';
import 'core-js/proposals/array-unique.js';
console.log(typeof [].groupBy, typeof Set.prototype.union, [1, 1, 2].uniqueBy().join(), structuredClone(new Map([[1, 2]])).size);
```

### core-js, without globals

```js
import uniqueBy from 'core-js/full/array/virtual/unique-by.js';
import es6Promise from 'es6-promise';
import 'es5-shim';
import 'es6-shim';
console.log(uniqueBy.call([1, 1, 2]).length, typeof es6Promise.Promise.resolve(1).then, 'abc'.includes('b'));
```

### regenerator-runtime

```js
import 'regenerator-runtime/runtime.js';
console.log(typeof regeneratorRuntime.wrap, [...regeneratorRuntime.wrap(({ next }) => 'end').toString()].length);
```

### babel runtime and tslib

```js
import asyncToGenerator from '@babel/runtime/helpers/asyncToGenerator';
import classPrivateFieldGet from '@babel/runtime/helpers/classPrivateFieldGet2';
import regenerator from '@babel/runtime/regenerator';
import { __assign, __awaiter, __decorate } from 'tslib';
class A {}
__decorate([(target) => void (target.own = 1)], A);
console.log(__assign({ a: 1 }, { b: 2 }).b, A.own, typeof classPrivateFieldGet, typeof regenerator.mark);
asyncToGenerator(function* () {
  console.log(yield Promise.resolve(3));
})();
__awaiter(null, [], Promise, function* () {
  return yield 4;
}).then(console.log);
```

### setimmediate, whatwg-fetch and abort-controller (document, no native)

```js
import 'setimmediate';
import 'whatwg-fetch';
import 'abort-controller/polyfill.js';
import { Headers } from 'whatwg-fetch';
setImmediate((value) => console.log(value, new Headers({ A: 'b' }).get('a'), new AbortController().signal.aborted), 'later');
```

### buffer and process

```js
import { Buffer } from 'buffer/index.js';
import ieee754 from 'ieee754';
console.log(Buffer.from('é').toString('hex'), Buffer.concat([Buffer.from('a'), Buffer.alloc(1)]).length, Buffer.isBuffer(Buffer.from('')), typeof ieee754.read);
```

### deep-equal and the shims behind it

```js
import deepEqual from 'deep-equal';
import objectAssign from 'object-assign';
import assign from 'object.assign';
import inspect from 'object-inspect';
console.log(deepEqual(new Set([1]), new Set([1])), objectAssign({}, { a: 1 }).a, assign({}, { b: 2 }).b, inspect({ a: [1, 'x'] }));
```

### xstate, a machine by hand and p-queue

```js
import PQueue from 'p-queue';
import pLimit from 'p-limit';
const queue = new PQueue({ concurrency: 1 });
const seen = [];
queue.add(async () => void seen.push(1), { priority: 0 });
queue.add(async () => void seen.push(2), { priority: 1 });
queue.onIdle().then(async () => console.log(seen.join(), await pLimit(1)(async () => 'limited')));
```

### fabric and canvas-free objects (node)

```js
import { createRequire } from 'node:module';
import path from 'node:path';
const require = createRequire(import.meta.url);
console.log(typeof require('node:fs').readFileSync, path.join('a', 'b'));
```

### monaco loader

```js
import loader from '@monaco-editor/loader';
const own = loader.default ?? loader;
own.config({ paths: { vs: '/vs' } });
console.log(typeof own.init, typeof own.__getMonacoInstance);
```

### popper (document, no native)

```js
import { createPopper, popperGenerator } from '@popperjs/core';
const root = document.getElementById('root');
console.log(typeof popperGenerator, createPopper(root, document.body).state.placement);
process.exit(0);
```

### jspdf and html2canvas (document, no native)

```js
import { jsPDF } from 'jspdf';
const pdf = new jsPDF();
pdf.text('hello', 10, 10);
console.log(pdf.output().startsWith('%PDF'), typeof jsPDF.API.addImage, jsPDF.API.events.length > 0);
```

## Node

### express (node)

```js
import express from 'express';
const app = express();
app.set('etag', false);
app.get('/a/:b', (request, response) => response.json({ b: request.params.b, query: request.query.c }));
const server = app.listen(0, async () => {
  const response = await fetch(`http://localhost:${server.address().port}/a/1?c=2`);
  console.log(await response.text(), response.headers.get('x-powered-by'));
  process.exit(0);
});
```

### fastify (node)

```js
import fastify from 'fastify';
import plugin from 'fastify-plugin';
const app = fastify();
app.register(plugin(async (instance) => void instance.decorate('own', 5)));
app.get('/a', { schema: { response: { 200: { type: 'object', properties: { a: { type: 'number' } } } } } }, async () => ({ a: app.own, b: 1 }));
app.inject('/a').then(({ body }) => console.log(body));
```

### commander, yargs and cac (node)

```js
import { Command } from 'commander';
import yargs from 'yargs';
import cac from 'cac';
const command = new Command().exitOverride().option('-a, --all <n>', 'all', Number);
console.log(command.parse(['-a', '5'], { from: 'user' }).opts().all, yargs(['--b=1', 'c']).help(false).parse().b, typeof (cac.default ?? cac)('x').parse);
```

### pino and debug (node)

```js
import pino from 'pino';
import debug from 'debug';
const lines = [];
pino({ base: null, timestamp: false }, { write: (line) => lines.push(line) }).info({ a: 1 }, 'text');
debug.enable('own:*');
const log = debug('own:a');
log.log = (text) => lines.push(text.includes('own:a'));
log('x');
console.log(lines.join(''));
```

### ws (node)

```js
import { WebSocketServer, WebSocket } from 'ws';
const server = new WebSocketServer({ port: 0 }, () => {
  const client = new WebSocket(`ws://localhost:${server.address().port}`);
  client.on('message', (data) => (console.log(String(data)), process.exit(0)));
});
server.on('connection', (socket) => socket.send('hello'));
```

### jsonwebtoken, bcryptjs and iconv-lite (node)

```js
import jwt from 'jsonwebtoken';
import bcrypt from 'bcryptjs';
import iconv from 'iconv-lite';
console.log(jwt.verify(jwt.sign({ a: 1 }, 'key', { noTimestamp: true }), 'key').a, bcrypt.compareSync('a', bcrypt.hashSync('a', 4)));
console.log(iconv.decode(iconv.encode('한', 'euc-kr'), 'euc-kr'), iconv.encodingExists('shift_jis'));
```

### execa, got and streams (node)

```js
import { execa } from 'execa';
import { pipeline } from 'readable-stream';
import split from 'split2';
import through from 'throat';
execa('node', ['-p', '1+1']).then(({ stdout }) => console.log(stdout, typeof pipeline, typeof split(), typeof through));
```

### chalk, ora of colours and prompts (node)

```js
import { Chalk } from 'chalk';
import pc from 'picocolors';
import stripAnsi from 'strip-ansi';
import stringWidth from 'string-width';
import wrapAnsi from 'wrap-ansi';
const chalk = new Chalk({ level: 1 });
console.log(JSON.stringify(chalk.red.bold('a')), JSON.stringify(pc.createColors(true).blue('b')), stripAnsi(chalk.red('c')), stringWidth('한'), wrapAnsi('a b c', 3).split('\n').length);
```

### drizzle and kysely (node)

```js
import { sqliteTable, text, integer, QueryBuilder } from 'drizzle-orm/sqlite-core';
import { eq } from 'drizzle-orm';
const users = sqliteTable('users', { id: integer('id').primaryKey(), name: text('name') });
console.log(new QueryBuilder().select().from(users).where(eq(users.id, 1)).toSQL().sql);
```

### linkedom and jsdom of its own (node)

```js
import * as cssom from 'cssom';
import saxes from 'saxes';
const parser = new saxes.SaxesParser();
parser.on('opentag', ({ name }) => console.log(name, cssom.parse('a{b:c}').cssRules[0].selectorText));
parser.write('<own/>').close();
```

### fast-glob, chokidar and graceful-fs (node)

```js
import fg from 'fast-glob';
import fs from 'graceful-fs';
import { globSync } from 'tinyglobby';
import path from 'node:path';
import os from 'node:os';
const cwd = fs.mkdtempSync(path.join(os.tmpdir(), 'program-'));
fs.writeFileSync(path.join(cwd, 'a.js'), '');
console.log(fg.sync('*.js', { cwd }).join(), globSync('*.js', { cwd }).join());
fs.rmSync(cwd, { recursive: true });
```
