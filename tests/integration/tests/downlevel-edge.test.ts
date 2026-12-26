import { describe, test, expect, afterEach } from 'bun:test';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { bundleAndRun, createFixture, runNode, runZntc, transpileAndRun } from './helpers';

describe('ES 다운레벨링 엣지케이스 (복합 조합)', () => {
  let cleanup: (() => Promise<void>) | undefined;

  afterEach(async () => {
    if (cleanup) {
      await cleanup();
      cleanup = undefined;
    }
  });

  describe('복합 함수 시그니처', () => {
    test('async arrow + destructuring + default param', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const fn = async ({ a = 1, b = 2 }: { a?: number; b?: number } = {}) => a + b;
            fn({ a: 10 }).then((v) => console.log(v));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('12');
    });

    test('async arrow + array destructuring + rest + default', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const fn = async ([head = 0, ...tail]: number[] = []) => head + tail.length;
            fn([5, 1, 2, 3]).then((v) => console.log(v));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('8');
    });

    test('default param이 다른 param 참조', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            function fn(a: number, b: number = a * 2, c: number = a + b) { return c; }
            console.log(fn(3));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('9');
    });

    test('nested destructuring + default in async arrow', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const fn = async ({ user: { name = 'anon', age = 0 } = {} }: any = {}) =>
              \`\${name}-\${age}\`;
            fn({ user: { name: 'jin' } }).then((v) => console.log(v));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('jin-0');
    });

    test('rest 안에 destructuring (ES2018 object rest)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            function fn({ a, ...rest }: { a: number; b: number; c: number }) {
              return a + rest.b + rest.c;
            }
            console.log(fn({ a: 1, b: 2, c: 3 }));
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('6');
    });

    test('computed key + destructuring + default', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const k = 'x';
            const obj = { x: 5 };
            const { [k]: v = 10 } = obj as any;
            console.log(v);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('5');
    });
  });

  describe('syntax audit regressions', () => {
    test('async await extraction preserves lazy logical and conditional branches', async () => {
      const fixture = await createFixture({
        'index.ts': `
          async function run(client: null | { end(): void }, flag: boolean) {
            client && (client.end(), await delay());
            true || await skipOr();
            "value" ?? await skipNullish();
            return flag ? await thenBranch() : await elseBranch();
          }
        `,
      });
      cleanup = fixture.cleanup;

      const outFile = join(fixture.dir, 'out.js');
      const transpile = await runZntc([
        join(fixture.dir, 'index.ts'),
        '-o',
        outFile,
        '--target=es5',
      ]);
      expect(transpile.exitCode).toBe(0);

      const output = readFileSync(outFile, 'utf8');
      const clientTemp = output.match(/(_[a-z]+) = client;/)?.[1];
      expect(clientTemp).toBeDefined();
      const clientRead = output.indexOf(`${clientTemp} = client;`);
      // #4042: 군더더기 괄호 제거 — `!(_a)` → `!_a` (단항 operand 가 식별자, 동등).
      const andGuard = output.indexOf(`if (!${clientTemp})`, clientRead);
      const clientEnd = output.indexOf('client.end();');
      const skipOrMatch = output.match(/(_[a-z]+) = true;[\s\S]*?if \(\1\)[\s\S]*?skipOr\(\)/);
      const skipNullishMatch = output.match(
        /(_[a-z]+) = "value";[\s\S]*?if \(\1 != null\)[\s\S]*?skipNullish\(\)/,
      );
      const conditionalGuard = output.indexOf('if (!flag)');
      const thenBranch = output.indexOf('thenBranch()');
      const elseBranch = output.indexOf('elseBranch()');

      expect(clientRead).toBeGreaterThanOrEqual(0);
      expect(andGuard).toBeGreaterThan(clientRead);
      expect(clientEnd).toBeGreaterThan(andGuard);
      expect(skipOrMatch).not.toBeNull();
      expect(skipNullishMatch).not.toBeNull();
      expect(conditionalGuard).toBeGreaterThanOrEqual(0);
      expect(thenBranch).toBeGreaterThan(conditionalGuard);
      expect(elseBranch).toBeGreaterThan(thenBranch);
    });

    test('default 있는 중첩 destructuring 은 verbatim 잔존 없이 valid ES5 lowering (#3979)', async () => {
      // 이전: declarator 의 assignment_pattern 분기가 left 가 중첩 패턴인지 검사 안 해
      // `var { c:c=2 } = ...` / `[c=2]` 리터럴 destructuring 이 ES5 출력에 잔존(invalid).
      const fixture = await createFixture({
        'index.ts': `
          const o = { b: { c: 5 }, d: [7] };
          const { b: { c = 2 } = {} } = o;       // object-in-object + default
          const { d: [e = 9] = [] } = o;          // array-in-object + default
          const [ { a = 1 } = {} ] = [{ a: 8 }];  // object-in-array + default
          console.log(c, e, a);
        `,
      });
      cleanup = fixture.cleanup;

      const outFile = join(fixture.dir, 'out.js');
      const transpile = await runZntc([
        join(fixture.dir, 'index.ts'),
        '-o',
        outFile,
        '--target=es5',
      ]);
      expect(transpile.exitCode).toBe(0);

      // 헬퍼에는 객체를 넘기는 호출이 있으므로 프로그램만 본다.
      const output = readFileSync(outFile, 'utf8').replace(/^var __\w+ = [^]*?^\}\)\(.*$/gm, '');
      expect(output).toContain('__read(');
      // ES5 에 없는 destructuring binding 패턴이 남으면 안 된다. 소스 객체 리터럴
      // (`var o = { b: { c: 5 } }`) 은 binding 이름이 `var` 와 `{` 사이에 있어 매칭 안 됨.
      // 잘못된 잔존(`var { c:c=2 } = ...`, `[c=2]`)은 `var`/`,` 직후 `{`/`[` 형태.
      expect(/(?:var|,)\s*\{[^=]*=/.test(output)).toBe(false); // var { x = ... }
      expect(/(?:var|,)\s*\[[^\]]*=/.test(output)).toBe(false); // var [ x = ... ]

      // 런타임 값 정확성 (es5 출력을 node 로 실행)
      const { stdout } = await runNode(outFile);
      expect(stdout).toBe('5 7 8');
    });

    test('logical nullish assignment reads member value only once', async () => {
      const result = await transpileAndRun(
        `
          const log: string[] = [];
          const obj = {
            _x: 0,
            get x() { log.push("get:" + this._x); return this._x; },
            set x(v: number) { log.push("set:" + v); this._x = v; },
          };
          obj.x ||= 2;
          obj.x &&= 3;
          obj.x ??= 4;
          console.log(JSON.stringify({ x: obj.x, log }));
        `,
        ['--target=es2019'],
      );
      cleanup = result.cleanup;
      expect(result.transpileExitCode).toBe(0);
      expect(result.runStderr).toBe('');
      expect(result.runOutput).toBe(
        JSON.stringify({
          x: 3,
          log: ['get:0', 'set:2', 'get:2', 'set:3', 'get:3', 'get:3'],
        }),
      );
    });

    test('logical assignment preserves complex receiver and computed key single evaluation', async () => {
      const result = await transpileAndRun(
        `
          const log: string[] = [];
          const state = { value: 1 };
          function getObj() {
            log.push("obj");
            return {
              get value() { log.push("get:" + state.value); return state.value; },
              set value(v: number) { log.push("set:" + v); state.value = v; },
            };
          }
          function key() {
            log.push("key");
            return "value";
          }
          getObj()[key()] ??= 9;
          getObj()[key()] &&= 5;
          console.log(JSON.stringify({ value: state.value, log }));
        `,
        ['--target=es2019'],
      );
      cleanup = result.cleanup;
      expect(result.transpileExitCode).toBe(0);
      expect(result.runStderr).toBe('');
      expect(result.runOutput).toBe(
        JSON.stringify({
          value: 5,
          log: ['obj', 'key', 'get:1', 'obj', 'key', 'get:1', 'set:5'],
        }),
      );
    });

    test('derived constructor fields initialize after super assigned through variable initializer', async () => {
      const result = await transpileAndRun(
        `
          const log: string[] = [];
          class Base {
            v: number;
            constructor(v: number) { log.push("base:" + v); this.v = v; }
          }
          class Child extends Base {
            field = log.push("field:" + this.v);
            constructor() {
              log.push("before");
              const result = super(log.push("arg"));
              log.push("after:" + (result === this));
            }
          }
          new Child();
          console.log(JSON.stringify(log));
        `,
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.transpileExitCode).toBe(0);
      expect(result.runStderr).toBe('');
      expect(result.runOutput).toBe(
        JSON.stringify(['before', 'arg', 'base:2', 'field:2', 'after:true']),
      );
    });

    test('derived constructor fields initialize on nested super assignment paths', async () => {
      const result = await transpileAndRun(
        `
          const log: string[] = [];
          class Base {
            v: number;
            constructor(v: number) { log.push("base:" + v); this.v = v; }
          }
          class Child extends Base {
            a = log.push("a:" + this.v);
            b = log.push("b:" + this.v);
            constructor(flag: boolean) {
              log.push("before");
              if (flag) {
                const first = (log.push("branch"), super(7));
                log.push("after:" + (first === this));
              } else {
                super(9);
              }
            }
          }
          new Child(true);
          console.log(JSON.stringify(log));
        `,
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.transpileExitCode).toBe(0);
      expect(result.runStderr).toBe('');
      expect(result.runOutput).toBe(
        JSON.stringify(['before', 'branch', 'base:7', 'a:7', 'b:7', 'after:true']),
      );
    });

    test('static blocks stay interleaved with static fields', async () => {
      const result = await transpileAndRun(
        `
          const log: string[] = [];
          class A {
            static a = log.push("a");
            static { log.push("block:" + this.a); }
            static b = log.push("b");
          }
          console.log(JSON.stringify([A.a, A.b, log]));
        `,
        ['--target=es2019'],
      );
      cleanup = result.cleanup;
      expect(result.transpileExitCode).toBe(0);
      expect(result.runStderr).toBe('');
      expect(result.runOutput).toBe(JSON.stringify([1, 3, ['a', 'block:1', 'b']]));
    });

    test('static fields and multiple static blocks preserve class evaluation order in ES5 class lowering', async () => {
      const result = await transpileAndRun(
        `
          const log: string[] = [];
          class A {
            static a = log.push("a");
            static { log.push("block1:" + this.a); }
            static b = log.push("b");
            static { log.push("block2:" + this.b); }
            static c = log.push("c");
          }
          console.log(JSON.stringify([A.a, A.b, A.c, log]));
        `,
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.transpileExitCode).toBe(0);
      expect(result.runStderr).toBe('');
      expect(result.runOutput).toBe(
        JSON.stringify([1, 3, 5, ['a', 'block1:1', 'b', 'block2:3', 'c']]),
      );
    });

    test('async generator finally yield works when for-await breaks', async () => {
      const result = await transpileAndRun(
        `
          async function* gen() {
            try {
              yield 1;
              yield await Promise.resolve(2);
            } finally {
              yield 3;
            }
          }
          (async () => {
            const out: number[] = [];
            for await (const v of gen()) {
              out.push(v);
              if (v === 2) break;
            }
            console.log(JSON.stringify(out));
          })();
        `,
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.transpileExitCode).toBe(0);
      expect(result.runStderr).toBe('');
      expect(result.runOutput).toBe(JSON.stringify([1, 2]));
    });
  });

  describe('super prop destructuring assignment target (#4244)', () => {
    for (const [name, body, expected] of [
      ['array [super.ab]', '[super.ab] = [7]; return this.ab;', '7'],
      ['object {x:super.ab}', '({ x: super.ab } = { x: 9 } as any); return this.ab;', '9'],
      ['computed [super[k]]', 'const k = "ab"; [super[k]] = [5]; return this.ab;', '5'],
      ['default [super.ab=3]', '[super.ab = 3] = [] as any; return this.ab;', '3'],
      ['nested [[super.ab]]', '[[super.ab]] = [[8]] as any; return this.ab;', '8'],
    ] as [string, string, string][]) {
      test(`${name} es5 → __superSet (Invalid LHS 회피)`, async () => {
        // 회귀: super member 가 destructuring assignment target 이면 READ
        // lowering(`__superGet(...)=v`)으로 빠져 Invalid LHS. __superSet write
        // 로 분기해야.
        const result = await bundleAndRun(
          {
            'index.ts': [
              'class A { ab: any = 0; }',
              `class B extends A { m() { ${body} } }`,
              'console.log(new B().m());',
            ].join('\n'),
          },
          'index.ts',
          ['--target=es5'],
        );
        cleanup = result.cleanup;
        expect(result.exitCode).toBe(0);
        expect(result.runOutput).toBe(expected);
        expect(result.bundleOutput).not.toMatch(/__superGet\([^;]*\) =/);
      });
    }

    test('es2017 + private method 안 super target (force-gate) — Invalid LHS 회피', async () => {
      // 회귀: destructuring 이 native(es2017)라도 extracted private method 의
      // super lowering 활성 → [super.ab] 가 [__superGet(...)]=v Invalid LHS.
      // destructuringTargetHasSuper force-gate 로 lowering 강제.
      const result = await bundleAndRun(
        {
          'index.ts': [
            'class A { ab: any = 0; }',
            'class B extends A { #h() { [super.ab] = [5]; return this.ab; } run() { return this.#h(); } }',
            'console.log(new B().run());',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('5');
      expect(result.bundleOutput).not.toMatch(/__superGet\([^;]*\) =/);
    });
  });

  describe('class private + static + decorator 조합', () => {
    test('private IdentifierName escape spelling preserves lookup and collision safety', async () => {
      const result = await transpileAndRun(
        `
          globalThis._a = 42;
          class EscapedField { #\\u0061 = _a; read() { return this.#a; } }
          const escapedSourceValue = (function () {
            const _\\u0061 = 13;
            class EscapedSourceBinding { #a = _\\u0061; read() { return this.#a; } }
            return new EscapedSourceBinding().read();
          })();
          class PlainField { #b = 2; read() { return this.#\\u0062; } }
          class BracedField { #\\u{63} = 3; read() { return this.#c; } }
          class PrivateIn { #c = 3; has(value) { return #\\u0063 in value; } read() { return this.#c; } }
          class PrivateMethodIn { #\\u006c() {} has(value) { return #l in value; } }
          class UnicodeField { #é = 11; read() { return this.#\\u{e9}; } }
          class EscapedMethod { #\\u0064() { return 4; } read() { return this.#d(); } }
          class PlainMethod { #e() { return 5; } read() { return this.#\\u0065(); } }
          class StaticField { static #\\u0066 = 6; static read() { return StaticField.#f; } }
          class StaticMethod { static #\\u0067() { return 7; } static read() { return this.#g(); } }
          class PrivateAccessor {
            #h = 0;
            get #\\u0069() { return this.#h; }
            set #i(value) { this.#h = value; }
            read() { this.#i = 8; return this.#\\u0069; }
          }
          class StaticCapture {
            static #\\u006a = 9;
            static #reader() { return this.#j; }
            static read() { return this.#reader(); }
          }
          console.log(JSON.stringify([
            new EscapedField().read(),
            escapedSourceValue,
            new PlainField().read(),
            new BracedField().read(),
            new PrivateIn().has(new PrivateIn()),
            new PrivateIn().has({}),
            new PrivateMethodIn().has(new PrivateMethodIn()),
            new PrivateMethodIn().has({}),
            new UnicodeField().read(),
            new EscapedMethod().read(),
            new PlainMethod().read(),
            StaticField.read(),
            StaticMethod.read(),
            new PrivateAccessor().read(),
            StaticCapture.read(),
          ]));
        `,
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.transpileExitCode).toBe(0);
      expect(result.runStderr).toBe('');
      expect(result.runOutput).toBe('[42,13,2,3,true,false,true,false,11,4,5,6,7,8,9]');
    });

    test('private field + static + getter', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class Counter {
              static #count = 0;
              static inc() { Counter.#count++; }
              static get value() { return Counter.#count; }
            }
            Counter.inc(); Counter.inc(); Counter.inc();
            console.log(Counter.value);
          `,
        },
        'index.ts',
        ['--target=es2020'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('3');
    });

    test('private static field 전 compound 연산자 혼합', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class C {
              static #n = 10;
              static run() {
                C.#n++;          // 11
                ++C.#n;           // 12
                C.#n--;           // 11
                --C.#n;           // 10
                C.#n += 5;        // 15
                C.#n -= 3;        // 12
                C.#n *= 2;        // 24
                C.#n /= 4;        // 6
                C.#n %= 4;        // 2
                C.#n **= 3;       // 8
                C.#n |= 1;        // 9
                C.#n &= 12;       // 8
                C.#n ^= 5;        // 13
                C.#n <<= 1;       // 26
                C.#n >>= 2;       // 6
                C.#n >>>= 1;      // 3
              }
              static get v() { return C.#n; }
            }
            C.run();
            console.log(C.v);
          `,
        },
        'index.ts',
        ['--target=es2020'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('3');
    });

    test('private instance field compound 연산자 혼합', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class Box {
              #n = 4;
              run() {
                this.#n++;        // 5
                this.#n += 3;     // 8
                this.#n *= 2;     // 16
                this.#n -= 1;     // 15
                this.#n /= 5;     // 3
              }
              get v() { return this.#n; }
            }
            const b = new Box();
            b.run();
            console.log(b.v);
          `,
        },
        'index.ts',
        ['--target=es2020'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('3');
    });

    test('static + instance private field 동일 클래스 혼합', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class M {
              static #total = 0;
              #local = 0;
              add(n: number) {
                this.#local += n;
                M.#total += n;
              }
              get local() { return this.#local; }
              static get total() { return M.#total; }
            }
            const a = new M(); const b = new M();
            a.add(2); a.add(3); b.add(5);
            console.log(a.local + "," + b.local + "," + M.total);
          `,
        },
        'index.ts',
        ['--target=es2020'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('5,5,10');
    });

    test('private static field compound in static block / nested scope', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class S {
              static #n = 1;
              static {
                S.#n += 10;       // 11
                for (let i = 0; i < 3; i++) S.#n++;   // 14
              }
              static bump() {
                const f = () => { S.#n *= 2; };
                f();
              }
              static get v() { return S.#n; }
            }
            S.bump();             // 28
            console.log(S.v);
          `,
        },
        'index.ts',
        ['--target=es2020'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('28');
    });

    test('private field logical assign (??= ||= &&=) instance/static', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class C {
              #v: number | null = null;
              static #s: number | null = null;
              initV(n: number) { this.#v ??= n; }
              orV(n: number) { this.#v ||= n; }
              andV(n: number) { this.#v &&= (this.#v as number) * n; }
              static initS(n: number) { C.#s ??= n; }
              static orS(n: number) { C.#s ||= n; }
              static andS(n: number) { C.#s &&= (C.#s as number) * n; }
              get v() { return this.#v; }
              static get s() { return C.#s; }
            }
            const c = new C();
            c.initV(10); c.initV(999); c.orV(7); c.andV(3);
            C.initS(5); C.initS(999); C.orS(8); C.andS(4);
            console.log(c.v + "," + C.s);
          `,
        },
        'index.ts',
        ['--target=es2020'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('30,20');
    });

    test('private field ??= 다운레벨 ternary (target=es2019)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class C {
              #v: number | null = null;
              init(n: number) { this.#v ??= n; }
              get v() { return this.#v; }
            }
            const c = new C();
            c.init(42); c.init(0);
            console.log(c.v);
          `,
        },
        'index.ts',
        ['--target=es2019'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('42');
    });

    test('private field **= Math.pow 경유 (target=es2015)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class C {
              #n = 2;
              static #s = 3;
              pow(e: number) { this.#n **= e; }
              static spow(e: number) { C.#s **= e; }
              get v() { return this.#n; }
              static get sv() { return C.#s; }
            }
            const c = new C(); c.pow(5); C.spow(4);
            console.log(c.v + "," + C.sv);
          `,
        },
        'index.ts',
        ['--target=es2015'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('32,81');
    });

    test('private field **=  target=es2016(supported) `**` 유지', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class C {
              #n = 2;
              pow(e: number) { this.#n **= e; }
              get v() { return this.#n; }
            }
            const c = new C(); c.pow(8);
            console.log(c.v);
          `,
        },
        'index.ts',
        ['--target=es2016'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('256');
    });

    test('private field assignment expression 반환값 spec 일치 (#1488)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class C {
              #n = 0;
              static #s = 0;
              inc() { return this.#n++; }              // spec: 0 (이전 값)
              pre() { return ++this.#n; }               // spec: 2
              compound() { return (this.#n += 5); }     // spec: 7
              plain() { return (this.#n = 100); }       // spec: 100
              static sinc() { return C.#s++; }          // static postfix
              static spre() { return ++C.#s; }
            }
            const c = new C();
            const r = [c.inc(), c.pre(), c.compound(), c.plain(), C.sinc(), C.spre()];
            console.log(r.join(","));
          `,
        },
        'index.ts',
        ['--target=es2020'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('0,2,7,100,0,2');
    });

    test('private field logical assign 반환값 (Babel 호환, #1488)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class C {
              #v: number | null = null;
              init(n: number) { const r = (this.#v ??= n); return r; }
              orSet(n: number) { return (this.#v ||= n); }
              andMul(n: number) { return (this.#v &&= (this.#v as number) * n); }
            }
            const c = new C();
            const a = c.init(10);   // null → 10, return 10
            const b = c.init(99);    // 10 유지, return 10
            const d = c.orSet(7);    // truthy 유지, return 10
            const e = c.andMul(3);   // 10 * 3 = 30, return 30
            console.log(a + "," + b + "," + d + "," + e);
          `,
        },
        'index.ts',
        ['--target=es2020'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('10,10,10,30');
    });

    test('private field postfix++ sequence 안에서 연쇄 사용', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class C {
              #n = 0;
              step() { return this.#n++ + this.#n++ + this.#n; }
              get v() { return this.#n; }
            }
            const c = new C();
            const s = c.step();       // 0 + 1 + 2 = 3, final v = 2
            console.log(s + "," + c.v);
          `,
        },
        'index.ts',
        ['--target=es2020'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('3,2');
    });

    test('private field compound + deep template literal 보간', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class Tag {
              #label = "";
              push(s: string) { this.#label += \`[\${s.toUpperCase()}]\`; }
              get v() { return this.#label; }
            }
            const t = new Tag();
            t.push("a"); t.push("b"); t.push("c");
            console.log(t.v);
          `,
        },
        'index.ts',
        ['--target=es2015'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('[A][B][C]');
    });

    test('private field ||=/??= 연쇄 nested class 인스턴스 간 격리', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class Row {
              #label: string | null = null;
              setFirst(s: string) { this.#label ??= s; }
              setIfTruthy(s: string) { this.#label ||= s; }
              get v() { return this.#label; }
            }
            const r1 = new Row(); const r2 = new Row();
            r1.setFirst("a"); r1.setFirst("b"); r1.setIfTruthy("c"); // r1=a
            r2.setIfTruthy("x"); r2.setFirst("y"); r2.setFirst("z"); // r2=x
            console.log(r1.v + "," + r2.v);
          `,
        },
        'index.ts',
        ['--target=es2019'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('a,x');
    });

    test('optional chain + private field read (#1492)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class C {
              #x = 42;
              static #s = 99;
              optRead(o: C | null) { return o?.#x; }
              static sOptRead(o: typeof C | null) { return o?.#s; }
            }
            const c = new C();
            const a = c.optRead(c);          // 42
            const b = c.optRead(null);       // undefined
            const sa = C.sOptRead(C);        // 99
            const sb = C.sOptRead(null);     // undefined
            console.log([a, b, sa, sb].map(v => v === undefined ? "U" : v).join(","));
          `,
        },
        'index.ts',
        ['--target=es2015'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('42,U,99,U');
    });

    test('optional chain 중간에 private field 포함된 체인 (#1492)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class Inner {
              #v = 10;
              getV() { return this.#v; }
            }
            class Outer {
              #inner: Inner | null = new Inner();
              readInner() { return this.#inner?.getV(); }
              nullify() { this.#inner = null; }
            }
            const o = new Outer();
            const a = o.readInner();  // 10
            o.nullify();
            const b = o.readInner();  // undefined
            console.log(a + "," + (b === undefined ? "U" : b));
          `,
        },
        'index.ts',
        ['--target=es2015'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('10,U');
    });

    test('for-of / for-in binding이 private field (#1491)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class C {
              #x = 0;
              #k = "";
              static #s = 0;
              consumeOf(arr: number[]) { for (this.#x of arr) {} }
              consumeIn(obj: any) { for (this.#k in obj) {} }
              consumeDestr(arr: Array<{x: number}>) { for ({x: this.#x} of arr) {} }
              static consumeStatic(arr: number[]) { for (C.#s of arr) {} }
              get vx() { return this.#x; }
              get vk() { return this.#k; }
              static get vs() { return C.#s; }
            }
            const c = new C();
            c.consumeOf([1, 2, 3]); const a = c.vx;                    // 3
            c.consumeIn({ a: 1, b: 2, c: 3 }); const b = c.vk;         // "c"
            c.consumeDestr([{x: 10}, {x: 20}, {x: 30}]); const d = c.vx; // 30
            C.consumeStatic([4, 5, 6]); const e = C.vs;                // 6
            console.log(a + "," + b + "," + d + "," + e);
          `,
        },
        'index.ts',
        ['--target=es2020'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('3,c,30,6');
    });

    test('for-of body가 block이 아닌 single-statement + private target', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class C {
              #x = 0;
              get v() { return this.#x; }
              consume(arr: number[]) {
                // 빈 body: private target 후처리만 실행
                for (this.#x of arr);
              }
            }
            const c = new C();
            c.consume([7, 8, 9]);
            console.log(c.v);
          `,
        },
        'index.ts',
        ['--target=es2020'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('9');
    });

    test('derived class constructor — private field init이 super() 이후 (#1495)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class Base {
              baseVal: number;
              constructor(v: number) { this.baseVal = v; }
            }
            class Derived extends Base {
              #priv = 100;
              #priv2 = 200;
              constructor() {
                super(10);
                this.logInit();
              }
              logInit() { console.log(this.baseVal + "+" + this.#priv + "+" + this.#priv2); }
            }
            new Derived();
          `,
        },
        'index.ts',
        ['--target=es2015'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('10+100+200');
    });

    test('derived class — constructor body 앞에 사용자 statement + super() (#1495)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class P { constructor(public x: number) {} }
            class D extends P {
              #y = 42;
              constructor() {
                const a = 5;
                super(a);
                console.log(this.x, this.#y);
              }
            }
            new D();
          `,
        },
        'index.ts',
        ['--target=es2015'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('5 42');
    });

    test('private method + private field 상호 호출', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class Box {
              #value = 1;
              #double() { return this.#value * 2; }
              expose() { return this.#double(); }
            }
            console.log(new Box().expose());
          `,
        },
        'index.ts',
        ['--target=es2020'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('2');
    });

    test('static block + private static field', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class C {
              static #value: number;
              static {
                C.#value = 42;
              }
              static get v() { return C.#value; }
            }
            console.log(C.v);
          `,
        },
        'index.ts',
        ['--target=es2020'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('42');
    });

    test('class field initializer가 상위 field 참조', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class A {
              x = 10;
              y = this.x + 5;
              z = this.x + this.y;
            }
            console.log(new A().z);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('25');
    });

    test('subclass field가 super 메서드 호출', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class Base { greet() { return 'base'; } }
            class Child extends Base {
              tag = this.greet() + '-child';
            }
            console.log(new Child().tag);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('base-child');
    });
  });

  describe('optional chaining + logical assignment 중첩', () => {
    test('nested optional chaining + ??=', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const obj: any = { a: { b: { c: null } } };
            obj.a.b.c ??= 'default';
            console.log(obj.a.b.c);
          `,
        },
        'index.ts',
        ['--target=es2019'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('default');
    });

    test('optional chaining call + spread arg', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const arr = [1, 2, 3];
            const obj: any = { fn: (...nums: number[]) => nums.reduce((a, b) => a + b, 0) };
            console.log(obj.fn?.(...arr));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('6');
    });

    test('optional chaining null short-circuit', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const a: any = null;
            let calls = 0;
            const fn = () => { calls++; return 1; };
            const r = a?.b(fn());
            console.log(r === undefined && calls === 0);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('true');
    });

    test('?? 좌변에 optional chaining 결과', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const obj: any = { a: { b: undefined } };
            const v = obj?.a?.b ?? obj?.missing?.x ?? 'fallback';
            console.log(v);
          `,
        },
        'index.ts',
        ['--target=es2019'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('fallback');
    });

    test('logical assignment 체인 (||= && &&= 혼합)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const o: any = { a: 0, b: 'x', c: null };
            o.a ||= 5;
            o.b &&= o.b + '!';
            o.c ??= 'def';
            console.log(JSON.stringify(o));
          `,
        },
        'index.ts',
        ['--target=es2020'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('{"a":5,"b":"x!","c":"def"}');
    });

    test('optional chaining 위 delete (ES2020 spec)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const obj: any = { a: { b: 1 } };
            const ok = delete obj?.a?.b;
            console.log(ok && !('b' in obj.a));
          `,
        },
        'index.ts',
        ['--target=es2019'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('true');
    });
  });

  describe('generator / async-await 복합', () => {
    test('generator + destructuring in for-of', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            function* gen(): IterableIterator<[string, number]> {
              yield ['a', 1]; yield ['b', 2]; yield ['c', 3];
            }
            let sum = 0;
            for (const [, v] of gen()) sum += v;
            console.log(sum);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('6');
    });

    test('async function inside try/catch with await', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            async function run(): Promise<string> {
              try {
                await Promise.reject(new Error('boom'));
                return 'ok';
              } catch (e: any) {
                return 'caught:' + e.message;
              } finally {
                // no-op
              }
            }
            run().then((v) => console.log(v));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('caught:boom');
    });

    test('for-await-of (ES2018) → ES2017', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            async function* gen() { yield 1; yield 2; yield 3; }
            async function run() {
              let sum = 0;
              for await (const v of gen()) sum += v;
              return sum;
            }
            run().then((v) => console.log(v));
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('6');
    });

    test('yield* delegate + return value', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            function* inner() { yield 1; yield 2; return 10; }
            function* outer() {
              const r: any = yield* inner();
              yield r;
            }
            const arr: any[] = [];
            for (const v of outer()) arr.push(v);
            console.log(arr.join(','));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('1,2,10');
    });

    test('async generator + try-finally (resource cleanup)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const log: string[] = [];
            async function* gen() {
              try { yield 1; yield 2; } finally { log.push('done'); }
            }
            async function run() {
              for await (const v of gen()) log.push('v:' + v);
              return log.join('|');
            }
            run().then((v) => console.log(v));
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('v:1|v:2|done');
    });
  });

  describe('spread / rest 경계', () => {
    test('spread를 new 표현식 인자로 (+ parameter property)', async () => {
      // 두 직교 기능 동시 검증: spread `...args` 와 TS parameter property `public x` 가
      // ES5 다운레벨링 시 함께 동작하는지. 이전엔 parameter property `this.x = x` 누락으로 실패 (#1471).
      const result = await bundleAndRun(
        {
          'index.ts': `
            class Point { constructor(public x: number, public y: number) {} }
            const args: [number, number] = [3, 4];
            const p = new Point(...args);
            console.log(p.x + p.y);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('7');
    });

    test('multiple spread mixed with literal in array', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const a = [1, 2]; const b = [4, 5];
            const c = [0, ...a, 3, ...b, 6];
            console.log(c.join(','));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('0,1,2,3,4,5,6');
    });

    test('object spread + 동일 키 덮어쓰기 순서', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const a = { x: 1, y: 2 };
            const b = { y: 20, z: 3 };
            const c = { ...a, ...b, x: 100 };
            console.log(JSON.stringify(c));
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('{"x":100,"y":20,"z":3}');
    });

    test('Symbol.iterator로 spread', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const set = new Set([1, 2, 3]);
            const arr = [0, ...set, 4];
            console.log(arr.join(','));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('0,1,2,3,4');
    });
  });

  describe('template literal / tagged template', () => {
    test('generated template functions avoid user names across nested and top-level sites', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const _templateObject = 'user1';
            const _templateObject2 = 'user2';
            const data = 'user-data';
            function tag(strings: TemplateStringsArray) { return strings[0]; }
            function nested() { return tag\`one\`; }
            console.log(nested(), tag\`two\`, _templateObject, _templateObject2, data);
          `,
        },
        'index.ts',
        ['--target=es5', '--minify'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('one two user1 user2 user-data');
    });

    test('tagged template with expressions', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            function tag(strings: TemplateStringsArray, ...values: any[]) {
              return strings.raw.join('|') + '#' + values.join(',');
            }
            const name = 'world';
            console.log(tag\`hello \${name}!\`);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('hello |!#world');
    });

    test('nested template literal', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const a = 'inner';
            const s = \`outer-\${\`mid-\${a}\`}-end\`;
            console.log(s);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('outer-mid-inner-end');
    });

    test('template literal with escape sequences', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const s = \`line1\\nline2\\t\\u{1F600}\`;
            console.log(s.split('\\n').length);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('2');
    });
  });

  describe('regex 다운레벨링', () => {
    test('dotAll flag (/s) → ES2017', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const re = /a.b/s;
            console.log(re.test('a\\nb'));
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('true');
    });

    test('named capture group → strip to positional', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const m = 'abc-123'.match(/(?<word>[a-z]+)-(?<num>\\d+)/);
            console.log(m && m[1] + ':' + m[2]);
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('abc:123');
    });

    test('ES2025 duplicate named capture group → groups map array 병합 (#4198)', async () => {
      // 회귀: 그룹맵이 중복 키 객체({"y":1,"y":2}, last-win)로 emit 되어
      // 첫 분기 매치 시 groups.y === undefined silent miscompile.
      const result = await bundleAndRun(
        {
          'index.ts': `
            const re = /(?<y>\\d{4})-a|(?<y>\\d{4})-b/;
            console.log('2024-a'.match(re)?.groups?.y);
            console.log('2025-b'.match(re)?.groups?.y);
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('2024\n2025');
    });

    test('named group + matchAll → species 가 wrapper 유지, .groups 보존 (#4200)', async () => {
      // 회귀: ctor-side setPrototypeOf 부재 → Symbol.species 폴백으로 matchAll 이
      // plain RegExp 를 재생성 → exec override 우회 → groups 전부 undefined.
      const result = await bundleAndRun(
        {
          'index.ts': `
            const out = [...'a-1 b-2'.matchAll(/(?<w>[a-z])-(?<n>\\d)/g)].map((m) => m.groups.w + m.groups.n);
            console.log(out.join(','));
            console.log('x1y2'.split(/(?<d>\\d)/).join('|'));
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('a1,b2\nx|1|y|2|');
    });

    test('ES2025 duplicate named group + replace $<name> → $1$2 (#4198)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            console.log('2024-a'.replace(/(?<y>\\d{4})-a|(?<y>\\d{4})-b/, '<$<y>>'));
            console.log('2025-b'.replace(/(?<y>\\d{4})-a|(?<y>\\d{4})-b/, '<$<y>>'));
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('<2024>\n<2025>');
    });

    test('ES2025 duplicate named group + \\k<name> backref → (?:\\1\\2) 연접 (#4198)', async () => {
      // 회귀: \k<dup> 가 첫 occurrence 인덱스로만 내려가 두 번째 분기에서
      // 비참여 그룹 backref(빈 문자열 매치)가 되는 silent miscompile.
      const result = await bundleAndRun(
        {
          'index.ts': `
            const re = /(?<y>a)x\\k<y>|(?<y>bb)\\k<y>/;
            console.log('axa'.match(re)?.[0]);
            console.log('bbbb'.match(re)?.[0]);
            console.log(String('bb'.match(re)?.[0]));
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('axa\nbbbb\nundefined');
    });

    test('named group wrapper 를 source 로 재구성(cloneRegExp 패턴) — 크래시 없이 plain regex 동작 (#4207)', async () => {
      // 회귀: buildGroups 가 groups map 부재 시 Object.keys(undefined) TypeError.
      // strip 된 source 로 만든 clone 의 native 동작 = named group 없는 plain regex
      // (groups undefined, $<n> verbatim, 콜백 groups 인자 생략).
      const result = await bundleAndRun(
        {
          'index.ts': `
            const re = /(?<y>\\d{4})-x/g;
            const clone = new (re.constructor as RegExpConstructor)(re.source, re.flags);
            console.log(clone.test('2024-x'));
            clone.lastIndex = 0;
            console.log(String(clone.exec('2024-x')?.groups));
            clone.lastIndex = 0;
            console.log('2024-x'.replace(clone, '[$<y>]'));
            clone.lastIndex = 0;
            console.log('2024-x'.replace(clone, function () { return 'fn:' + arguments.length; }));
            console.log([...'2024-x'.matchAll(re)][0]?.groups?.y);
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('true\nundefined\n[$<y>]\nfn:4\n2024');
    });

    test('escape 표기 그룹 이름 — canonical 동치 (dedup/replace/\\k) (#4201)', async () => {
      // 회귀: 이름 비교가 raw byte 라 (?<y>) 와 (?<\u0079>) 가 다른 이름 취급
      // → 중복 JS 키(last-win) miscompile 재발 + $<y> 재작성 누락 + \k 매칭 실패.
      const result = await bundleAndRun(
        {
          'index.ts': [
            String.raw`const re = /(?<y>\d{4})-a|(?<\u0079>\d{4})-b/;`,
            String.raw`console.log('2024-a'.match(re)?.groups?.y);`,
            String.raw`console.log('2025-b'.replace(re, '<$<y>>'));`,
            String.raw`console.log('aba'.match(/(?<y>a)b\k<\u0079>/)?.[0]);`,
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('2024\n<2025>\naba');
    });

    test('group 이름 __proto__ — computed key 로 emit, proto setter 회피 (#4204)', async () => {
      // 회귀: 객체 리터럴 키 "__proto__" 는 B.3.1 proto setter — own property 가
      // 안 생기고 array 값이면 map prototype 오염 → groups 전체 무효.
      const result = await bundleAndRun(
        {
          'index.ts': [
            String.raw`const re = /(?<__proto__>\d+)-a|(?<__proto__>\d+)-b/;`,
            String.raw`console.log('12-a'.match(re)?.groups?.__proto__);`,
            String.raw`console.log('34-b'.match(re)?.groups?.__proto__);`,
            String.raw`console.log(Object.keys('12-a'.match(re)?.groups ?? {}).length);`,
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('12\n34\n1');
    });

    test('__proto__ 그룹명 — es5 pair mapping + modern computed key + minify (#4204)', async () => {
      // es5 는 pair mapping 을 런타임 helper 가 null-prototype map 으로 바꾼다.
      // modern target 은 computed key 를 쓰며 minify 뒤에도 own property 를 보존한다.
      for (const args of [['--target=es5'], ['--target=es2017', '--minify']]) {
        const result = await bundleAndRun(
          {
            'index.ts': [
              // NOTE: ?\./?? 미사용 — --bundle --minify 의 temp 선언 누락(#4218,
              // 본 fix 와 무관한 pre-existing)에 안 걸리게 plain 접근으로 검증.
              String.raw`const re = /(?<__proto__>\d+)-a|(?<__proto__>\d+)-b/;`,
              String.raw`const m = '12-a'.match(re);`,
              String.raw`const g = m && m.groups;`,
              String.raw`console.log(g && g.__proto__);`,
              String.raw`console.log(g ? Object.keys(g).length : -1);`,
            ].join('\n'),
          },
          'index.ts',
          args,
        );
        await result.cleanup();
        expect(result.exitCode).toBe(0);
        expect(result.runOutput).toBe('12\n1');
      }
    });

    test('ES2025 dup named group gate — es2022 에서 dup 만 strip (#4199)', async () => {
      // named group 자체는 es2018+ 지원이라 기존엔 dup 이 verbatim 패스스루
      // (es2018~es2024 엔진에서 SyntaxError). gate 가 strip 경로를 활성화.
      const result = await bundleAndRun(
        {
          'index.ts': [
            String.raw`const re = /(?<y>\d{4})-a|(?<y>\d{4})-b/;`,
            String.raw`console.log('2024-a'.match(re)?.groups?.y, '2025-b'.match(re)?.groups?.y);`,
            String.raw`console.log('x1'.match(/(?<s>\d)/)?.groups?.s);`,
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2022'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('2024 2025\n1');
      // dup regex 만 wrap, 단일 이름은 native named group 유지
      expect(result.bundleOutput).toContain('__wrapRegExp');
      expect(result.bundleOutput).toContain('(?<s>');
      expect(result.bundleOutput).not.toContain('(?<y>');
    });

    test('(?-s:) 영역 dot 은 dotall 재작성 제외 (#4211)', async () => {
      // 회귀: transform 이 modifier 비트를 무시하고 (?-s:) 안 `.` 도 [\s\S] 로
      // 재작성 → 개행을 오매치하는 silent miscompile.
      const result = await bundleAndRun(
        {
          'index.ts': [
            String.raw`const re = /(?-s:a.b)x./s;`,
            String.raw`console.log(re.test('a\nbxq'), re.test('axbxq'), re.test('axbx\n'));`,
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('false true true');
    });

    test('named backreference \\k<name>', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const re = /(?<dup>a+)b\\k<dup>/;
            console.log(re.test('aabaa'));
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('true');
    });

    test('unicode brace escape \\u{...}', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const re = /\\u{1F600}/u;
            console.log(re.test('😀'));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('true');
    });

    test('sticky flag (/y)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const re = /foo/y;
            re.lastIndex = 4;
            console.log(re.test('xxxxfoo'));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('true');
    });

    test('lookbehind (?<=)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const re = /(?<=\\$)\\d+/;
            const m = 'price $42 here'.match(re);
            console.log(m && m[0]);
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('42');
    });

    test('flags 조합 (giu)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const re = /foo/giu;
            const m = 'FOO foo Foo'.match(re);
            console.log(m && m.length);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('3');
    });
  });

  describe('for-of/for-in binding object rest LHS (#4254)', () => {
    for (const target of ['es2015', 'es2016', 'es2017', 'es5']) {
      test(`for-of binding object rest 가 ${target} 에서 정상 lowering`, async () => {
        // 회귀: for_of native(es2015~17)인데 LHS binding object rest 를
        // lowerDestructuringDeclaration 이 LHS 슬롯에 multi-declarator 로 expand
        // → `for(var _a,a=_a.a,... of)` invalid 문법. body-destructure 로.
        const result = await bundleAndRun(
          {
            'index.ts': [
              'const out: any[] = [];',
              'for (const { a, ...r } of [{ a: 1, b: 2 }, { a: 3, c: 4 }] as any) out.push(a + ":" + Object.keys(r).join(""));',
              'console.log(out.join("|"));',
            ].join('\n'),
          },
          'index.ts',
          [`--target=${target}`],
        );
        cleanup = result.cleanup;
        expect(result.exitCode).toBe(0);
        expect(result.runOutput).toBe('1:b|3:c');
      });
    }

    test('for-of plain destructuring 은 es2017 에서 native 유지 (과트리거 회피)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': ['for (const { a, b } of [{ a: 1, b: 2 }] as any) console.log(a, b);'].join(
            '\n',
          ),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('1 2');
      expect(result.bundleOutput).not.toContain('__rest');
    });

    test('for-of binding object rest + closure capture per-iteration (es2017)', async () => {
      // 회귀(리뷰): lowerForInOfDestructuring var 강등 시 loop/destructure 가
      // 함수스코프 단일 바인딩으로 붕괴 → 모든 closure 가 마지막 iter 값 캡처.
      // block_scoping native(es2015+)면 const 보존해야 per-iteration.
      const result = await bundleAndRun(
        {
          'index.ts': [
            'const fns: any[] = [];',
            'for (const { a, ...r } of [{ a: 1, b: 2 }, { a: 3, c: 4 }] as any) fns.push(() => a + ":" + Object.keys(r).join(""));',
            'console.log(fns.map((f: any) => f()).join("|"));',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('1:b|3:c');
    });

    test('for-of assignment-target object rest LHS (es2015~17, #4254 후속)', async () => {
      // 회귀: `for ({a,...r} of arr)` (LHS=object_assignment_target)가 es2015~17
      // 에서 native 잔존 → 진짜 es2017 엔진 SyntaxError(object rest=ES2018).
      // body 에 `({a,...r} = _ref)` prepend → __rest lowering.
      const result = await bundleAndRun(
        {
          'index.ts': [
            'let a: any, r: any; const out: any[] = [];',
            'for ({ a, ...r } of [{ a: 1, b: 2 }, { a: 3, c: 4 }] as any) out.push(a + ":" + Object.keys(r).join(""));',
            'console.log(out.join("|"));',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('1:b|3:c');
      expect(result.bundleOutput).toContain('__rest');
    });

    test('nested array-target object rest (for ([b, {a,...r}] of), es2017, #4261)', async () => {
      // 회귀: array_assignment_target 안에 중첩된 object rest 가 게이트(top-level
      // object-target rest 만 검사)를 못 통과해 native 잔존 → es2017 SyntaxError.
      // destructuringTargetHasObjectRest 재귀 검출로 lowering.
      const result = await bundleAndRun(
        {
          'index.ts': [
            'let b: any, a: any, r: any; const out: any[] = [];',
            'for ([b, { a, ...r }] of [[1, { a: 2, c: 3 }], [4, { a: 5, d: 6 }]] as any) out.push(b + ":" + a + ":" + Object.keys(r).join(""));',
            'console.log(out.join("|"));',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('1:2:c|4:5:d');
      expect(result.bundleOutput).toContain('__rest');
    });

    test('nested object rest standalone assignment (es2017, #4261 부수)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': [
            'let b: any, a: any, r: any;',
            '([b, { a, ...r }] = [1, { a: 2, c: 3 }] as any);',
            'console.log(b, a, Object.keys(r).join(""));',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('1 2 c');
      expect(result.bundleOutput).toContain('__rest');
    });
  });

  describe('for-of / iteration 경계', () => {
    test('for-of over string (코드포인트)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            let count = 0;
            for (const _ of 'abc') count++;
            console.log(count);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('3');
    });

    test('for-of with destructuring + index via entries', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const arr = ['a', 'b', 'c'];
            const out: string[] = [];
            for (const [i, v] of arr.entries()) out.push(\`\${i}:\${v}\`);
            console.log(out.join(','));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('0:a,1:b,2:c');
    });

    test('break/continue 안의 for-of (ES5 폴리필 동작)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            let sum = 0;
            for (const v of [1, 2, 3, 4, 5]) {
              if (v === 2) continue;
              if (v === 4) break;
              sum += v;
            }
            console.log(sum);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('4');
    });
  });

  describe('identifier \\u{} brace escape es5 다운레벨 (#4243)', () => {
    test('binding/reference/member/destructuring/non-ASCII (es5)', async () => {
      // 회귀: identifier 위치 \u{...}(ES2015 brace escape)가 es5 산출물에 raw
      // 잔존 → 진짜 ES5 엔진 SyntaxError. codegen dot-member 는 span 기반 emit
      // 이라 span+string_ref 둘 다 lowered 필요.
      const result = await bundleAndRun(
        {
          'index.ts': [
            String.raw`var \u{61}b = 5;`,
            String.raw`const o = { cd: 7, caf\u{e9}: 3 } as any;`,
            String.raw`const { \u{63}d } = o;`,
            String.raw`class C { \u{61}b = 7; m() { return this.\u{61}b; } }`,
            String.raw`console.log(\u{61}b, o.\u{63}d, \u{63}d, o.caf\u{e9}, new C().m());`,
          ].join('\n'),
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('5 7 7 3 7');
      // es5 산출물에 brace escape 잔존 0 (진짜 ES5 엔진 SyntaxError 방지).
      expect(result.bundleOutput).not.toContain('\\u{');
    });

    test('es2015 타겟은 \\u{} 보존 (supported, 미-lowering)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': [String.raw`var \u{61}b = 5;`, String.raw`console.log(\u{61}b);`].join('\n'),
        },
        'index.ts',
        ['--target=es2015'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('5');
      expect(result.bundleOutput).toContain('\\u{61}');
    });
  });

  describe('신규 ES feature', () => {
    test('BigInt literal (ES2020) — es2019 target', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const big = 9007199254740993n;
            console.log(typeof big, big.toString());
          `,
        },
        'index.ts',
        ['--target=es2019'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('bigint 9007199254740993');
    });

    test('numeric separator (ES2021)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const n = 1_000_000;
            const hex = 0xFF_FF;
            console.log(n, hex);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('1000000 65535');
    });

    test('exponentiation assignment (**=, ES2016)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            let x = 3;
            x **= 4;
            console.log(x);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('81');
    });

    test('Object.hasOwn (ES2022) — runtime 제공', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const obj = { a: 1 };
            console.log(Object.hasOwn(obj, 'a'), Object.hasOwn(obj, 'b'));
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('true false');
    });

    test('Array.prototype.at (ES2022)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const arr = [10, 20, 30];
            console.log(arr.at(-1), arr.at(0));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('30 10');
    });

    test('private brand check (#x in obj, ES2022)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class Box {
              #v = 1;
              static is(o: any) { return #v in o; }
            }
            const b = new Box();
            console.log(Box.is(b), Box.is({}));
          `,
        },
        'index.ts',
        ['--target=es2020'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('true false');
    });

    test('downleveled private brand checks throw on primitive right operands', async () => {
      const files = {
        'index.ts': `
            class MethodBox {
              #method() {}
              static has(value: any) { return #method in value; }
            }
            class FieldBox {
              #field = 1;
              static has(value: any) { return #field in value; }
            }
            class StaticBox {
              static #field = 1;
              static has(value: any) { return #field in value; }
            }
            class StaticMethodBox {
              static #method() {}
              static has(value: any) { return #method in value; }
            }
            class AccessorBox {
              get #value() { return 1; }
              static has(value: any) { return #value in value; }
            }
            class StaticAccessorBox {
              static get #value() { return 1; }
              static has(value: any) { return #value in value; }
            }
            class MethodSub extends MethodBox {}
            class FieldSub extends FieldBox {}
            class StaticSub extends StaticBox {}
            class StaticMethodSub extends StaticMethodBox {}
            class AccessorSub extends AccessorBox {}
            class StaticAccessorSub extends StaticAccessorBox {}
            const check = (predicate: (value: any) => boolean, value: any) => {
              try { return predicate(value) ? 'true' : 'false'; }
              catch (error) { return error instanceof TypeError ? 'TypeError' : 'other'; }
            };
            const primitives: any[] = [null, undefined, 0, 'x', true, Symbol('x'), 1n];
            const predicates = [MethodBox.has, FieldBox.has, StaticBox.has, StaticMethodBox.has, AccessorBox.has, StaticAccessorBox.has];
            console.log(primitives.map((value) => [
              ...predicates.map((predicate) => check(predicate, value)),
            ].join('/')).join(' '));
            console.log(predicates.map((predicate) => {
              let evaluations = 0;
              return check(predicate, (evaluations++, null)) + ':' + evaluations;
            }).join(' '));
            console.log(
              check(MethodBox.has, new MethodBox()),
              check(FieldBox.has, new FieldBox()),
              check(StaticBox.has, StaticBox),
              check(StaticMethodBox.has, StaticMethodBox),
              check(AccessorBox.has, new AccessorBox()),
              check(StaticAccessorBox.has, StaticAccessorBox),
              check(MethodBox.has, {}),
              check(FieldBox.has, {}),
              check(StaticBox.has, {}),
              check(StaticMethodBox.has, {}),
              check(AccessorBox.has, {}),
              check(StaticAccessorBox.has, {}),
            );
            console.log(predicates.map((predicate) => check(predicate, () => {})).join(' '));
            console.log(
              check(MethodBox.has, new MethodSub()),
              check(FieldBox.has, new FieldSub()),
              check(StaticBox.has, StaticSub),
              check(StaticMethodBox.has, StaticMethodSub),
              check(AccessorBox.has, new AccessorSub()),
              check(StaticAccessorBox.has, StaticAccessorSub),
            );
            const NativeTypeError = TypeError;
            let typeErrorConstructorCalls = 0;
            (globalThis as any).TypeError = function () { typeErrorConstructorCalls++; };
            let nativeTypeError = false;
            try { MethodBox.has(0); }
            catch (error) { nativeTypeError = error instanceof NativeTypeError; }
            (globalThis as any).TypeError = NativeTypeError;
            console.log(nativeTypeError, typeErrorConstructorCalls);
          `,
      };
      const expected = `${Array.from({ length: 7 }, () => Array.from({ length: 6 }, () => 'TypeError').join('/')).join(' ')}\n${Array.from({ length: 6 }, () => 'TypeError:1').join(' ')}\ntrue true true true true true false false false false false false\nfalse false false false false false\ntrue true false false true false\ntrue 0`;
      for (const args of [['--target=es2020'], ['--target=es2020', '--minify']]) {
        const result = await bundleAndRun(files, 'index.ts', args, {
          env: {
            ...process.env,
            ZNTC_DEBUG_SYMBOL_COVERAGE: '1',
            ZNTC_DEBUG_SYNTHETIC_COVERAGE: '1',
          },
        });
        cleanup = result.cleanup;
        try {
          expect(result.exitCode).toBe(0);
          expect(result.runOutput).toBe(expected);
        } finally {
          await result.cleanup();
          cleanup = undefined;
        }
      }
    });

    test('optional catch binding (ES2019)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            try { throw new Error('x'); } catch { console.log('caught'); }
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('caught');
    });

    test('globalThis (ES2020)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            console.log(typeof globalThis);
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('object');
    });

    test('String.prototype.replaceAll (ES2021)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const s = 'a-b-c'.replaceAll('-', '_');
            console.log(s);
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('a_b_c');
    });

    test('Promise.allSettled (ES2020)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            Promise.allSettled([Promise.resolve(1), Promise.reject('e')]).then((r) => {
              console.log(r.map((x) => x.status).join(','));
            });
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('fulfilled,rejected');
    });
  });

  describe('iterator / async cleanup', () => {
    test('for-of break 시 iterator.return() 호출', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const log: string[] = [];
            const it: any = {
              [Symbol.iterator]() { return it; },
              next() { return { value: 1, done: false }; },
              return(v: any) { log.push('return'); return { value: v, done: true }; },
            };
            for (const _ of it) { log.push('iter'); break; }
            console.log(log.join('|'));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('iter|return');
    });

    test('for-of throw 시 iterator.return() 호출', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const log: string[] = [];
            const it: any = {
              [Symbol.iterator]() { return it; },
              next() { return { value: 1, done: false }; },
              return() { log.push('return'); return { done: true }; },
            };
            try { for (const _ of it) { log.push('iter'); throw new Error('x'); } } catch {}
            console.log(log.join('|'));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('iter|return');
    });

    test('for-await-of break + async iterator return()', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const log: string[] = [];
            async function* gen() {
              try { yield 1; yield 2; } finally { log.push('done'); }
            }
            async function run() {
              for await (const _v of gen()) { log.push('iter'); break; }
              return log.join('|');
            }
            run().then((v) => console.log(v));
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('iter|done');
    });

    test('generator throw → catch in body', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            function* gen() {
              try { yield 1; } catch (e: any) { yield 'caught:' + e.message; }
            }
            const g = gen();
            const a = g.next().value;
            const b = g.throw!(new Error('boom')).value;
            console.log(a, b);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('1 caught:boom');
    });

    test('generator return() 종료 시 finally 실행', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const log: string[] = [];
            function* gen() {
              try { yield 1; yield 2; } finally { log.push('done'); }
            }
            const g = gen();
            g.next();
            g.return!(undefined);
            console.log(log.join('|'));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('done');
    });
  });

  describe('es5 computed object-literal 의 string/numeric 키 (#4249)', () => {
    test('computed key + string/numeric 키 공존 → computed member (dot 아님)', async () => {
      // 회귀: lowerComputedProperties 가 비-computed 키를 무조건 _a.key (dot)로
      // emit → `_a."q\"z"`/`_a.10` SyntaxError. string/numeric 은 _a["q\"z"]/
      // _a[10] (computed) 여야.
      const result = await bundleAndRun(
        {
          'index.ts': [
            'const k = "x";',
            'const o = { [k]: 1, "q\\"z": 2, 10: 4, "a b": 5, foo: 3 } as any;',
            'console.log(o["q\\"z"], o[10], o["a b"], o.foo, o.x);',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('2 4 5 3 1');
      // dot 뒤 비-identifier 키가 없어야 (SyntaxError 방지).
      expect(result.bundleOutput).not.toContain('."q');
      // temp 변수(_a/_b…) 의 dot-member 뒤 숫자(`_a.10`)= numeric dotted 회귀.
      expect(result.bundleOutput).not.toMatch(/_[a-z]+\.\d/);
    });
  });

  describe('numeric 프로퍼티 키 (#4241)', () => {
    test('class field/accessor numeric key — defineProperty 정규화', async () => {
      // 회귀: makeMemberFromKeyIdx 가 numeric data 를 string_ref 로 오독 →
      // this[] SyntaxError. buildDefinePropertyKeyArg 는 "1e3" 박제 →
      // 런타임 "1000" 과 불일치.
      const result = await bundleAndRun(
        {
          'index.ts': [
            "class C { 10 = 'ten'; 0x10 = 'hex'; get 1e3() { return 'K'; } }",
            'const c = new C() as any;',
            'console.log(c[10], c[16], c[1000]);',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('ten hex K');
    });

    test('numeric key destructuring 값 읽기', async () => {
      // 회귀: `{ 10: x } = o` 의 값 읽기가 _a[] (빈 span).
      const result = await bundleAndRun(
        {
          'index.ts': [
            'const o = { 10: 99, 20: 7 } as any;',
            'const { 10: x, 20: y } = o;',
            'console.log(x + y);',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('106');
    });

    test('bigint key — numeric 과 동일 .none variant (리뷰 적발)', async () => {
      // 회귀: bigint_literal 도 data=.none — else 경로 string_ref 오독 →
      // class field `this.`(SyntaxError)/destructuring `_a.`. (bigint getter
      // 의 defineProperty 키는 es5 에서만 도달인데 bigint=es2020 이라 비현실,
      // 게다가 bun 파서가 `get 10n()` 미지원이라 field/destructuring 만 검증.)
      const result = await bundleAndRun(
        {
          'index.ts': [
            "class C { 10n = 'ten' }",
            'const c = new C() as any;',
            'const { 10n: x } = { 10n: 9 } as any;',
            'console.log(c[10], x);',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2021'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('ten 9');
    });
  });

  describe('object rest exclusion 키 (#4242)', () => {
    test('quote/numeric/escaped-ident 키 — 정확 제외 (es5)', async () => {
      // 회귀: string `'q"z'`→`"q"z"` SyntaxError, numeric `else=>""` 빈 exclusion
      // (제외 안 됨), escaped ident `\u0061b` es5 잔존. __rest 헬퍼가 String()
      // 정규화하므로 numeric/string 은 노드 패스스루, ident 는 canonical 디코드.
      const result = await bundleAndRun(
        {
          'index.ts': [
            String.raw`const o = { 'q"z': 1, 10: 2, ab: 3, keep: 4 } as any;`,
            String.raw`const { 'q"z': a, 10: b, ab: c, ...r } = o;`,
            "console.log(a, b, c, Object.keys(r).join(','));",
          ].join('\n'),
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('1 2 3 keep');
    });

    test('numeric 키 제외가 실제로 동작 (es5, #4241 후속)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': [
            "const o = { 10: 'x', 20: 'y', 30: 'z' } as any;",
            'const { 10: m, ...rest } = o;',
            "console.log(m, Object.keys(rest).join(','));",
          ].join('\n'),
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('x 20,30');
    });
  });

  describe('함수 파라미터/assignment-target object rest lowering (#4251)', () => {
    test('함수 파라미터 object rest 가 es2017 에서 lowering+동작', async () => {
      // 회귀: param object rest(ES2018)가 es2017 에서 lowering 안 됨(transform
      // dispatch 가 default_params/destructuring=ES2015 만 게이트) → native 잔존,
      // 진짜 es2017 엔진 SyntaxError.
      const result = await bundleAndRun(
        {
          'index.ts': [
            'function f({ a, ...r }: any) { return a + ":" + Object.keys(r).join(","); }',
            'console.log(f({ a: 1, b: 2, c: 3 }));',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('1:b,c');
      expect(result.bundleOutput).toContain('__rest');
    });

    test('assignment-target object rest 가 es2017 에서 lowering+동작', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': [
            'let a: any, r: any;',
            '({ a, ...r } = { a: 1, b: 2, c: 3 } as any);',
            'console.log(a, Object.keys(r).join(","));',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('1 b,c');
      expect(result.bundleOutput).toContain('__rest');
    });

    test('default-param-only 함수는 es2017 에서 미-lowering (과트리거 회피)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': ['function g(a = 5) { return a; }', 'console.log(g(), g(9));'].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('5 9');
      // default 가 body 로 안 내려가야 (es2017 native).
      expect(result.bundleOutput).not.toContain('void 0');
    });

    test('mixed default + object rest (es2017) native 일치', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': [
            'function m(a = 1, { b, ...r }: any) { return a + b + ":" + Object.keys(r).join(","); }',
            'console.log(m(undefined, { b: 2, c: 3, d: 4 }));',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('3:c,d');
    });

    test('object-rest lowering keeps unrelated native defaults outside body var scope', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': [
            'let outside = 3;',
            'function f(value = outside, { a, ...rest }: any) {',
            '  var outside = 4;',
            '  return [value, outside, Object.keys(rest).join(",")];',
            '}',
            'console.log(JSON.stringify(f(undefined, { a: 1, b: 2 })));',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('[3,4,"b"]');
    });

    test('object-rest parameter default stays native and precedes body declarations', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': [
            'let outside = 3;',
            'function f({ a, ...rest }: any = { a: outside, b: 2 }) {',
            '  var outside = 4;',
            '  return [a, outside, Object.keys(rest).join(",")];',
            '}',
            'console.log(JSON.stringify(f(undefined)));',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('[3,4,"b"]');
    });

    test('typed object-rest parameter default stays native', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': [
            'let outside = 3;',
            'function f({ a, ...rest }: any = { a: outside, b: 2 }) {',
            '  var outside = 4;',
            '  return [a, outside, Object.keys(rest).join(",")];',
            '}',
            'console.log(JSON.stringify(f(undefined)));',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('[3,4,"b"]');
    });

    test('later defaults still run after object-rest bindings initialize', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': [
            'function f({ a, ...rest }: any, value = a) {',
            '  return [a, value, Object.keys(rest).join(",")];',
            '}',
            'console.log(JSON.stringify(f({ a: 2, b: 3 }, undefined)));',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('[2,2,"b"]');
    });

    test('later default side effects follow object-rest property reads', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': [
            'const events: string[] = [];',
            'const input = { get a() { events.push("a"); return 1; }, get b() { events.push("b"); return 2; } };',
            'function f({ a, ...rest }: any, value = (events.push("default"), a)) {',
            '  return [value, Object.keys(rest).join(","), events.join("|")];',
            '}',
            'console.log(JSON.stringify(f(input, undefined)));',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('[1,"b","a|b|default"]');
    });

    test('defaults after object rest keep parameter bindings separate from body vars', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': [
            'let outside = 3;',
            'function outer({ a, ...rest }: any, value = outside) {',
            '  var outside = 4;',
            '  return [a, value, outside, Object.keys(rest).join(",")];',
            '}',
            'function parameter({ a, ...rest }: any, value = a) {',
            '  var a = 4;',
            '  return [a, value, Object.keys(rest).join(",")];',
            '}',
            'console.log(JSON.stringify([outer({ a: 1, b: 2 }, undefined), parameter({ a: 1, b: 2 }, undefined)]));',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('[[1,3,4,"b"],[4,1,"b"]]');
    });

    test('moved defaults stay outside dynamic body var scope (#4819)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': [
            'let outside = 3;',
            'function direct({ a, ...rest }, value = outside) {',
            '  var outside = 4;',
            '  eval("outside");',
            '  return [a, value, outside, Object.keys(rest).join(","), this.tag, arguments.length, new.target === direct];',
            '}',
            'function constructed({ a, ...rest }, value = outside) {',
            '  var outside = 4;',
            '  eval("outside");',
            '  return [value, new.target === constructed];',
            '}',
            'function evalVar({ a, ...rest }, value = outside) {',
            '  var outside = 4;',
            '  eval("outside = 7");',
            '  return [value, outside];',
            '}',
            'function sameName({ a, ...rest }, value = a) {',
            '  var a;',
            '  eval("a");',
            '  return [a, value];',
            '}',
            'function sameNameUnmodified({ a, ...rest }, value = outside) {',
            '  var outside = 4, a;',
            '  eval("a");',
            '  return [a, value, outside, rest.b];',
            '}',
            'function sameNameClosure({ a, ...rest }, read = () => a) {',
            '  var a;',
            '  eval("a = 11");',
            '  return [a, read(), rest.b];',
            '}',
            'function sameNameAndHiddenVar({ a, ...rest }, value = outside) {',
            '  var outside = 4, a;',
            '  eval("a = 8; outside");',
            '  return [a, value, outside, rest.b];',
            '}',
            'const proto = { base: 9 };',
            'const object = { __proto__: proto, method({ a, ...rest }, value = outside) {',
            '  var outside = 4;',
            '  eval("outside");',
            '  return [this.tag, super.base, value, outside];',
            '} };',
            'async function asyncDirect({ a, ...rest }, value = outside) {',
            '  var outside = 4;',
            '  await Promise.resolve();',
            '  eval("outside");',
            '  return [value, outside];',
            '}',
            '(async () => {',
            '  const asyncValue = await asyncDirect({ a: 5, b: 6 });',
            '  const directValue = direct.call({ tag: "this-ok" }, { a: 1, b: 2 });',
            '  const constructedValue = new constructed({ a: 6, b: 7 });',
            '  const methodValue = object.method.call({ tag: "method-this" }, { a: 3, b: 4 });',
            '  console.log(JSON.stringify([directValue, constructedValue, evalVar({ a: 2, b: 3 }), sameName({ a: 5 }), sameNameUnmodified({ a: 9, b: 10 }), sameNameClosure({ a: 12, b: 13 }), sameNameAndHiddenVar({ a: 7, b: 8 }), methodValue, asyncValue]));',
            '})();',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe(
        '[[1,3,4,"b","this-ok",1,false],[3,true],[3,7],[5,5],[9,3,4,10],[11,12,13],[8,3,4,8],["method-this",9,3,4],[3,4]]',
      );
    });

    test('unsafe dynamic parameter lowering keeps the original environment (#4819)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': [
            'let outside = 3;',
            'function noArrowWrapper({ a, ...rest }, value = outside) {',
            '  var outside = 4;',
            '  eval("outside");',
            '  return [a, value, outside, rest.b];',
            '}',
            'function* generatorWrapper({ a, ...rest }, value = outside) {',
            '  var outside = 4, a;',
            '  eval("a = 9; outside");',
            '  yield [a, value, outside, rest.b];',
            '}',
            'function parameterEval({ a, ...rest }, value = eval("outside")) {',
            '  var outside = 4;',
            '  eval("outside");',
            '  return [a, value, outside, rest.b];',
            '}',
            'console.log(JSON.stringify([noArrowWrapper({ a: 1, b: 2 }), Array.from(generatorWrapper({ a: 1, b: 2 })), parameterEval({ a: 1, b: 2 })]));',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('[[1,3,4,2],[[9,3,4,2]],[1,3,4,2]]');
      // These combinations cannot use the dynamic-body arrow wrapper or would
      // move a direct eval out of its parameter environment. Retaining native
      // parameter syntax is safer than emitting a behavior-changing lowering.
      expect(result.bundleOutput).toContain('...rest');
      expect(result.bundleOutput).toContain('eval("outside")');
    });

    test('nested parameter object-rest is detected without lowering surrounding defaults', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': [
            'let outside = 3;',
            'function f(value = outside, { nested: { a, ...rest } }: any) {',
            '  var outside = 4;',
            '  return [value, a, Object.keys(rest).join(",")];',
            '}',
            'console.log(JSON.stringify(f(undefined, { nested: { a: 1, b: 2 } })));',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('[3,1,"b"]');
    });

    test('arrow object rest 가 es2017 에서 keep-arrow lowering (this 보존)', async () => {
      // 회귀: arrow object rest 가 es2017 에서 미lowering(arrow 는 변환 안 되고
      // param lowering 경로 부재) → native 잔존. arrow→function 변환은 this 를
      // 깨므로 arrow 유지한 채 param 만 lowering.
      const result = await bundleAndRun(
        {
          'index.ts': [
            'const obj = {',
            '  v: 10,',
            '  m() { return [{ a: 1, b: 2, c: 3 }].map(({ a, ...r }: any) => this.v + a + Object.keys(r).length); },',
            '};',
            'const f = ({ a, ...r }: any) => a + ":" + Object.keys(r).join(",");',
            'console.log(obj.m()[0], f({ a: 1, b: 2, c: 3 }));',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('13 1:b,c');
      expect(result.bundleOutput).toContain('__rest');
    });

    test('arrow object-rest + array-rest 조합 — object 만 lower, array-rest native (es2017)', async () => {
      // surgical 근본해결: array-rest(...rest, ES2015)는 native 유지, object rest
      // (ES2018)만 __rest 로. arrow 엔 arguments 없으므로 arguments 기반 array-rest
      // lowering 은 금지(이전엔 skip → 이제 정상 lowering).
      const result = await bundleAndRun(
        {
          'index.ts': [
            'const f = ({ a, ...r }: any, ...rest: any[]) => a + ":" + Object.keys(r).join("") + ":" + rest.length;',
            'console.log(f({ a: 1, b: 2 }, 7, 8, 9));',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('1:b:3');
      expect(result.bundleOutput).toContain('__rest');
      expect(result.bundleOutput).toMatch(/\(\w+, \.\.\.\w+\) =>/);
      expect(result.bundleOutput).not.toContain('slice.call(arguments');
    });
  });

  describe('object rest 헬퍼 주입 게이트 (#4248)', () => {
    for (const target of ['es2015', 'es2016', 'es2017']) {
      test(`object rest var-decl 이 ${target} bundle 에서 __rest 주입`, async () => {
        // 회귀: object rest(ES2018)는 destructuring 지원 타겟에서도 lowering 되는데
        // prepass 게이트가 u.destructuring(ES2015)만 검사 → bundle 에서 __rest
        // 미등록 ReferenceError. es5 는 우연히 destructuring 게이트로 통과했었음.
        const result = await bundleAndRun(
          {
            'index.ts': [
              'const o = { a: 1, b: 2, c: 3 } as any;',
              'const { a, ...r } = o;',
              "console.log(a, Object.keys(r).join(','));",
            ].join('\n'),
          },
          'index.ts',
          [`--target=${target}`],
        );
        cleanup = result.cleanup;
        expect(result.exitCode).toBe(0);
        expect(result.runOutput).toBe('1 b,c');
      });
    }

    test('rest 없는 plain object pattern 은 es2017 에서 __rest 미생성 (과트리거 회피)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': [
            'const o = { a: 1, b: 2 } as any;',
            'const { a, b } = o;',
            'console.log(a + b);',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('3');
      expect(result.bundleOutput).not.toContain('__rest');
    });
  });

  describe('destructuring 경계', () => {
    test('array hole (sparse) destructuring', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const [, , c] = [1, 2, 3, 4];
            console.log(c);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('3');
    });

    test('object destructuring rename + default', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const { a: x = 10, b: y = 20 } = { a: 1 } as any;
            console.log(x, y);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('1 20');
    });

    test('destructuring in catch binding', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            try { throw { code: 42, msg: 'x' }; } catch ({ code, msg }: any) { console.log(code, msg); }
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('42 x');
    });

    test('nested array+object destructuring + default', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const data = [{ name: 'A' }, { name: 'B', age: 30 }];
            const [{ name: n1 }, { name: n2, age: a2 = 0 }] = data;
            console.log(n1, n2, a2);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('A B 30');
    });

    test('for-of with object destructuring + rename', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const arr = [{ id: 1 }, { id: 2 }];
            const out: number[] = [];
            for (const { id: x } of arr) out.push(x);
            console.log(out.join(','));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('1,2');
    });
  });

  describe('class 추가 케이스', () => {
    test('class expression (named) self-reference', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const C = class Self {
              static make() { return new Self(); }
            };
            console.log(C.make() instanceof C);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('true');
    });

    test('computed method name in class', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const k = 'greet';
            class C { [k]() { return 'hi'; } }
            console.log((new C() as any).greet());
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('hi');
    });

    test('class extends 표현식 (mixin)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const Base = class { greet() { return 'base'; } };
            class C extends Base { tag() { return this.greet() + '!'; } }
            console.log(new C().tag());
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('base!');
    });

    test('super.method()를 arrow function 안에서', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class Base { greet() { return 'base'; } }
            class C extends Base {
              wrap() { const fn = () => super.greet() + '!'; return fn(); }
            }
            console.log(new C().wrap());
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('base!');
    });

    test('new.target in constructor', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class C { name: string; constructor() { this.name = new.target?.name ?? '?'; } }
            console.log(new C().name);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('C');
    });

    test('getter/setter 둘 다 있는 class', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class C {
              _v = 0;
              get v() { return this._v; }
              set v(x: number) { this._v = x * 2; }
            }
            const c = new C(); c.v = 5;
            console.log(c.v);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('10');
    });

    test('static method가 다른 static method 호출', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class M {
              static a() { return 1; }
              static b() { return M.a() + 2; }
            }
            console.log(M.b());
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('3');
    });

    // #1508: class 멤버 직전 leading comment 가 `X.prototype.foo` 토큰 사이에
    // 끼면 syntax error. 원본 member span 을 expression_statement 에 전파해서
    // codegen 이 statement 앞에서 comment 를 flush 하는지 회귀 가드.
    test('member 직전 line comment (#1508 회귀)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class X {
              // leading comment
              foo() { return 1; }
            }
            console.log(new X().foo());
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('1');
    });

    test('여러 member 사이 line/JSDoc comment 혼합 (#1508 회귀)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class Y {
              // c1
              a() { return 1; }
              /**
               * JSDoc
               * @returns number
               */
              b() { return 2; }
              // c3
              static s() { return 3; }
            }
            const y = new Y();
            console.log(y.a() + y.b() + Y.s());
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('6');
    });

    test('class extends 의 member 앞 comment (#1508 회귀)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class Base { b() { return 10; } }
            class Z extends Base {
              // override comment
              b() { return super.b() + 1; }
            }
            console.log(new Z().b());
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('11');
    });

    test('class expression member 앞 comment (#1508 회귀)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const C = class Named {
              // expression member
              run() { return 7; }
            };
            console.log(new C().run());
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('7');
    });

    test('연속 line comment + 마지막 member (#1508 회귀)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class W {
              first() { return 1; }
              // c1
              // c2
              // c3
              last() { return 9; }
            }
            const w = new W();
            console.log(w.first() + w.last());
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('10');
    });

    // #1516: accessor(getter/setter) 와 private method 에도 유사 패턴 —
    // 주석이 `function()` 뒤 / 파라미터 안 / 함수 body 앞 등 내부에 끼는 cosmetic 이슈.
    // AccessorInfo.member_span / PrivateMethodMapping.member_span 전파로 올바른 위치 flush.
    test('getter/setter 앞 주석 (#1516 회귀)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class A {
              _v = 0;
              // getter 앞 주석
              get v() { return this._v; }
              // setter 앞 주석
              set v(x: number) { this._v = x * 2; }
            }
            const a = new A(); a.v = 5;
            console.log(a.v);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('10');
    });

    test('getter only + JSDoc 주석 (#1516 회귀)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class B {
              /**
               * JSDoc for getter
               */
              get value() { return 42; }
            }
            console.log(new B().value);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('42');
    });

    test('private method 앞 주석 (#1516 회귀)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class C {
              // private method 주석
              #bar() { return 7; }
              call() { return this.#bar(); }
            }
            console.log(new C().call());
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('7');
    });

    // #1511: `accessor` 키워드 필드 ES5 lowering — public / private / computed 키 세 경로 완성.
    // public 은 이전부터 지원, private / computed 는 이 PR 에서 드디어 desugar.
    test('accessor #priv 필드 runtime (#1511 private accessor)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class X {
              accessor #count = 10;
              bump(n: number) { this.#count = this.#count + n; return this.#count; }
            }
            const x = new X();
            x.bump(5);
            console.log(x.bump(3));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('18');
    });

    test('accessor [computed] 필드 runtime (#1511 computed accessor)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const k = "dyn";
            class X {
              accessor [k] = 5;
              use(val: number) { (this as any)[k] = val * 2; return (this as any)[k]; }
            }
            console.log(new X().use(10));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('20');
    });

    test('accessor [computed] 키는 한 번만 평가 (#1511 memoization)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            let calls = 0;
            function getKey() { calls++; return "prop"; }
            class X {
              accessor [getKey()] = 1;
            }
            new X();
            new X();
            console.log(calls);  // class 선언 시 한 번만 평가되어야 함
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('1');
    });

    test('static accessor [computed] (#1511)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const key = "tag";
            class Y {
              static accessor [key] = "Y-tag";
            }
            console.log((Y as any)[key]);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('Y-tag');
    });

    // Babel parity: 2023-11-accessors--to-es2015/undecorated-private
    test('accessor #priv - no init + init 혼합 (Babel parity)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class Foo {
              accessor #a;
              accessor #b = 123;
              getA() { return this.#a; }
              setA(v: any) { this.#a = v; }
              getB() { return this.#b; }
              setB(v: any) { this.#b = v; }
            }
            const foo = new Foo();
            let out = [String(foo.getA())];
            foo.setA(123);
            out.push(String(foo.getA()));
            out.push(String(foo.getB()));
            foo.setB(456);
            out.push(String(foo.getB()));
            console.log(out.join(","));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('undefined,123,123,456');
    });

    // Babel parity: 2023-11-accessors--to-es2015/undecorated-public — spec 상 prototype 에
    // getter/setter 가 설치되어야 하고 instance 는 own property 를 갖지 않아야 함.
    test('accessor public - hasOwnProperty 검증 (Babel parity)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class Foo {
              accessor a;
              accessor b = 123;
              accessor ['c'] = 456;
            }
            const foo = new Foo() as any;
            const out: string[] = [];
            out.push("a_inst=" + foo.hasOwnProperty('a'));
            out.push("a_proto=" + Foo.prototype.hasOwnProperty('a'));
            foo.a = 99;
            out.push("a_after_set_inst=" + foo.hasOwnProperty('a'));
            out.push("a_val=" + foo.a);
            out.push("c_inst=" + foo.hasOwnProperty('c'));
            out.push("c_proto=" + Foo.prototype.hasOwnProperty('c'));
            console.log(out.join("|"));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe(
        'a_inst=false|a_proto=true|a_after_set_inst=false|a_val=99|c_inst=false|c_proto=true',
      );
    });

    // Babel parity: 2023-11-accessors--to-es2015/undecorated-static-private
    test('static accessor #priv - no init + init (Babel parity)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class Foo {
              static accessor #a;
              static accessor #b = 123;
              static getA() { return this.#a; }
              static setA(v: any) { this.#a = v; }
              static getB() { return this.#b; }
              static setB(v: any) { this.#b = v; }
            }
            const out = [String(Foo.getA())];
            Foo.setA(123);
            out.push(String(Foo.getA()));
            out.push(String(Foo.getB()));
            Foo.setB(456);
            out.push(String(Foo.getB()));
            console.log(out.join(","));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('undefined,123,123,456');
    });

    // Babel parity: 2023-11-accessors--to-es2015/undecorated-static-public — static 은
    // 클래스 본체에 own property 로 설치됨 (instance 의 prototype 패턴과 다름).
    test('static accessor public - hasOwnProperty on class (Babel parity)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class Foo {
              static accessor a;
              static accessor b = 123;
              static accessor ['c'] = 456;
            }
            const F = Foo as any;
            const out: string[] = [];
            out.push("a=" + F.a);
            F.a = 111;
            out.push("a2=" + F.a);
            out.push("a_own=" + F.hasOwnProperty('a'));
            out.push("b=" + F.b);
            out.push("c=" + F.c);
            out.push("c_own=" + F.hasOwnProperty('c'));
            console.log(out.join("|"));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('a=undefined|a2=111|a_own=true|b=123|c=456|c_own=true');
    });

    // 여러 private accessor 가 같은 클래스에 있을 때 WeakSet/WeakMap 이 각각 분리되어
    // 서로 간섭 없음을 확인.
    test('여러 private accessor 분리 (#1511 edge)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class X {
              accessor #a = 1;
              accessor #b = 10;
              sum() { return this.#a + this.#b; }
              bump() { this.#a += 5; this.#b += 50; return this.sum(); }
            }
            const x = new X();
            console.log(x.bump());
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('66');
    });

    // extends + accessor: 자식 클래스 private accessor 는 부모와 독립 스코프
    test('extends + private accessor 독립 (#1511 edge)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class Base { accessor #k = "base"; getBase() { return this.#k; } }
            class Child extends Base { accessor #k = "child"; getChild() { return this.#k; } }
            const c = new Child();
            console.log(c.getBase() + "|" + c.getChild());
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('base|child');
    });

    // arrow 초기화 안의 this - accessor 의 init 이 생성자에서 평가될 때 this 가
    // instance 에 올바르게 바인딩되어야 함.
    test('accessor init 에 arrow this 캡처 (#1511 edge)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class X {
              base = 10;
              accessor #fn: any = () => this.base * 2;
              call() { return this.#fn(); }
            }
            console.log(new X().call());
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('20');
    });

    // computed key 가 Symbol — runtime primitive 로 결과가 동일한지.
    test('accessor [Symbol.iterator] — Symbol computed key (#1511 edge)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class X {
              accessor [Symbol.iterator]: any = function* (this: any) { yield 1; yield 2; };
            }
            const x = new X() as any;
            const arr = [...x];
            console.log(arr.join(","));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('1,2');
    });

    // mixed — 같은 class 에 public, private, computed accessor + 일반 method 공존.
    test('mixed accessor kinds in one class (#1511 edge)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const k = "dyn";
            class X {
              accessor pub = 1;
              accessor #priv = 2;
              accessor [k] = 3;
              m() { this.pub = 10; this.#priv = 20; (this as any)[k] = 30; return this.pub + this.#priv + (this as any)[k]; }
            }
            console.log(new X().m());
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('60');
    });

    // #1523: ES5 target 에서 get #x() / set #x(v) (private getter/setter) 가 private method 경로로
    // 라우팅되어 중복 WeakSet + `.bind(this) = v` invalid JS 생성. PrivateMethodMapping.kind 추가로
    // get/set 구분 + WeakSet dedupe + call/bind 분기.
    test('private getter + setter 쌍 runtime (#1523 회귀)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class X {
              #store = 10;
              get #x() { return this.#store; }
              set #x(v: number) { this.#store = v * 2; }
              run() { this.#x = 5; return this.#x; }
            }
            console.log(new X().run());
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('10');
    });

    test('private getter only (#1523 회귀)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class Y {
              #v = 42;
              get #only() { return this.#v; }
              read() { return this.#only; }
            }
            console.log(new Y().read());
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('42');
    });

    test('private method + private get/set 공존 (#1523 회귀)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class Z {
              #state = 1;
              get #x() { return this.#state; }
              set #x(v: number) { this.#state = v; }
              #bump() { this.#x = this.#x + 10; }
              run() { this.#bump(); this.#bump(); return this.#x; }
            }
            console.log(new Z().run());
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('21');
    });

    // #1524: class computed getter/setter 의 key expression 이 평가되지 않고 `"[k]"` 리터럴로 emit
    // 되던 버그. emitAccessors 가 computed_property_key 감지 후 inner 를 visit 하도록 수정.
    test('computed getter/setter key expression 평가 (#1524 회귀)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const k = "dyn";
            class X {
              _v = 0;
              get [k]() { return this._v; }
              set [k](val: number) { this._v = val + 100; }
            }
            const x = new X() as any;
            x[k] = 5;
            console.log(x[k]);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('105');
    });

    test('computed getter only — static (#1524 회귀)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const key = "tag";
            class Y {
              static get [key]() { return "Y-tag"; }
            }
            console.log((Y as any)[key]);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('Y-tag');
    });

    test('static getter + 주석 (#1516 회귀)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class D {
              // static getter 주석
              static get tag() { return "D"; }
            }
            console.log(D.tag);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('D');
    });

    // #1507: `new this.#priv...()` 에서 parseNewCallee 가 private identifier prop 에
    // `static_member_expression` 태그를 잘못 붙여 private field lowering 이 미스됨.
    // parser 수정 — private_identifier 면 `private_field_expression` 으로 분기.
    test('new this.#priv() 직접 호출 (#1507 회귀)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class X {
              #Ctor: any = class B { v = 5; };
              make() { return new this.#Ctor(); }
            }
            console.log(new X().make().v);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('5');
    });

    test('new this.#priv.method() dot 체인 (#1507 회귀)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class X {
              #foo: any = { bar: class B { v = 42; } };
              make() { return new this.#foo.bar(); }
            }
            console.log(new X().make().v);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('42');
    });

    test('new this.#priv[key].Ctor() bracket 체인 (#1507 회귀)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class X {
              #doc: any = { win: { Thing: class T { tag = "ok"; } } };
              make() { return new this.#doc["win"].Thing(); }
            }
            console.log(new X().make().tag);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('ok');
    });

    test('happy-dom style `throw new this.#ownerDocument[key].TypeError(...)` (#1507 회귀)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class Dom {
              #ownerDocument: any = { main: { TypeError: class E { msg: string; constructor(m: string) { this.msg = m; } } } };
              fail() {
                try { throw new this.#ownerDocument["main"].TypeError("boom"); }
                catch (e: any) { return e.msg; }
              }
            }
            console.log(new Dom().fail());
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('boom');
    });
  });

  describe('TS-specific', () => {
    test('enum reverse mapping', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            enum Color { Red = 1, Green = 2 }
            console.log(Color[1], Color.Green);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('Red 2');
    });

    test('const enum + as any cast: 값 인라인 + declaration drop (#2193)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const enum Color { Red = 1, Green, Blue = "B" as any }
            console.log(Color.Red, Color.Green, Color.Blue);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('1 2 B');
    });

    test('const enum + satisfies / non-null / type-assertion cast (#2193)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const enum E1 { A = 1 satisfies number, B = "x" satisfies string }
            const enum E2 { A = 5! }
            const enum E3 { A = <number>10 }
            console.log(E1.A, E1.B, E2.A, E3.A);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('1 x 5 10');
    });

    test('const enum inline', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const enum E { A = 10, B = 20 }
            console.log(E.A + E.B);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('30');
    });

    test('string enum', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            enum S { A = 'a', B = 'b' }
            console.log(S.A + S.B);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('ab');
    });

    test('string enum: no reverse mapping (TS spec)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            enum S { X = 'x', Y = 'y' }
            console.log((S as any)['x'], (S as any)['y'], Object.keys(S).length);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('undefined undefined 2');
    });

    test('mixed enum: numeric reverse, string forward-only', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            enum E { A = 1, B = 'b' }
            console.log(JSON.stringify(E));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('{"1":"A","A":1,"B":"b"}');
    });

    test('namespace + enum 조합', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            namespace NS {
              export enum E { X = 1, Y = 2 }
              export const sum = E.X + E.Y;
            }
            console.log(NS.sum);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('3');
    });

    test('parameter property + readonly + 추가 본문', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            class P {
              constructor(public readonly id: number, private name: string) {
                this.name = name.toUpperCase();
              }
              describe() { return this.id + ':' + this.name; }
            }
            console.log(new P(1, 'kim').describe());
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('1:KIM');
    });

    test('type assertion + non-null assertion 조합', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const x: any = '42';
            const n = (x as string)!.length;
            console.log(n);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('2');
    });
  });

  describe('template CRLF cooked 정규화 (#4213)', () => {
    test('es5 template lowering — TV/TRV CR·CRLF→LF + line continuation', async () => {
      // 회귀: buildStringLiteral/buildRawStringLiteral 이 raw CR 를 \r 로
      // 보존 → CRLF(Windows) 소스에서 native cooked(LF 정규화)와 divergence.
      const result = await bundleAndRun(
        {
          'index.ts':
            'const s = `l1\r\nl2`;\n' +
            'console.log(JSON.stringify(s), s.length);\n' +
            'const r = String.raw`r1\r\nr2`;\n' +
            'console.log(JSON.stringify(r));\n',
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('"l1\\nl2" 5\n"r1\\nr2"');
    });

    test('escape pair 원자성 — \\\\+CRLF backspace 오염 가드 + continuation (#4213)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts':
            'const a = `x\\\\\r\ny`;\n' + // \\ + CRLF: escaped backslash 뒤 줄바꿈
            'console.log(JSON.stringify(a));\n' +
            'const c = `m\rn`;\n' + // lone CR
            'console.log(JSON.stringify(c));\n' +
            'const lc = `a\\\r\nb`;\n' + // line continuation
            'console.log(JSON.stringify(lc));\n' +
            'function tag(s: TemplateStringsArray){return JSON.stringify(s[0])+JSON.stringify(s.raw[0]);}\n' +
            'console.log(tag`t1\r\nt2`);\n',
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('"x\\\\\\ny"\n"m\\nn"\n"ab"\n"t1\\nt2""t1\\nt2"');
    });
  });

  describe('replace 재작성 합성 리터럴 \\u{} 다운레벨 (#4214)', () => {
    test('es5 — 합성 string literal 의 brace escape 가 lowering 됨', async () => {
      // 회귀: 재작성 합성 노드가 visit 우회 → \u{...}(ES2015 문법)가 es5
      // 산출물에 잔존해 진짜 ES5 엔진에서 SyntaxError.
      const result = await bundleAndRun(
        {
          'index.ts': [
            String.raw`console.log('xA'.replace(/(?<y>A)/, '<\u{41}> $<y>'));`,
            'console.log("xB".replace(/(?<z>B)/, `[\\u{1F600}] $<z>`));',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('x<A> A\nx[😀] B');
      expect(result.bundleOutput).not.toContain('\\u{');
    });
  });

  describe('const enum string 인라인 escape (#4228)', () => {
    test('quote/escape/brace — 전 타겟 유효 산출물', async () => {
      // 회귀: raw body verbatim 재인용 → 내부 " 미escape 로 전 타겟 SyntaxError,
      // \u{...} 잔존으로 es5 SyntaxError.
      const result = await bundleAndRun(
        {
          'index.ts': [
            String.raw`const enum E { A = '\u{1F600}', Q = 'say "hi"', S = "it's", C = 'a\'b' }`,
            'console.log(E.A, E.Q, E.S, E.C);',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe(`😀 say "hi" it's a'b`);
      expect(result.bundleOutput).not.toContain('\\u{');
    });

    test('멤버 lookup cooked 비교 — E["\\u0041"] 인라인 (#4231)', async () => {
      // 회귀: raw escape 표기 비교라 인라인 실패 + 선언 삭제 → ReferenceError.
      const result = await bundleAndRun(
        {
          'index.ts': [
            String.raw`const enum E { A = 1, 'a b' = 2 }`,
            String.raw`console.log(E['\u0041'], E.A, E['a b'], E['a\u0020b']);`,
          ].join('\n'),
        },
        'index.ts',
        ['--target=esnext'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('1 1 2 2');
    });

    test('quote escape 는 타겟 무관 (esnext — brace 보존)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': [
            String.raw`const enum E { A = '\u{1F600}', Q = 'say "hi"' }`,
            'console.log(E.A, E.Q);',
          ].join('\n'),
        },
        'index.ts',
        ['--target=esnext'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('😀 say "hi"');
    });
  });

  describe('identifier \\u{} escape 합성 키 (#4229)', () => {
    test('es5 class accessor 키 + super prop — brace lowering/canonical', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': [
            String.raw`class C { get \u{61}b() { return 7; } }`,
            String.raw`class D extends C { m() { return super.\u{61}b; } }`,
            'console.log(new D().m());',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('7');
      expect(result.bundleOutput).not.toContain('\\u{');
    });
  });

  describe('regex 추가 엣지', () => {
    test('ES2025 inline modifier 그룹 (?i:) 은 capture 인덱스 비차지 (#4202)', async () => {
      // 회귀: 텍스트 스캐너가 (?i:) 를 capturing 으로 오집계 → groups map 이
      // {"y": 2} 로 +1 시프트 → groups.y undefined / $<y> 빈 치환.
      const result = await bundleAndRun(
        {
          'index.ts': `
            console.log('ID42'.match(/(?i:id)(?<y>\\d+)/)?.groups?.y);
            console.log('ID42'.replace(/(?i:id)(?<y>\\d+)/, '[$<y>]'));
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('42\n[42]');
    });

    test('named group + lookbehind 조합', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const re = /(?<=\\$)(?<num>\\d+)/;
            const m = '$42'.match(re);
            console.log(m && m[0], m && m[1]);
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('42 42');
    });

    test('non-capturing group + alternation', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const re = /(?:foo|bar)\\d+/g;
            const m = 'foo1 bar2 baz3'.match(re);
            console.log(m && m.join(','));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('foo1,bar2');
    });

    test('regex in dynamic RegExp() constructor', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const re = new RegExp('(?<n>\\\\d+)', 'g');
            const m = 'a1 b2'.match(re);
            console.log(m && m.join(','));
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('1,2');
    });

    test('multiple named groups + replace string $<name>', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const r = '2020-01-15'.replace(/(?<y>\\d{4})-(?<m>\\d{2})-(?<d>\\d{2})/, '$<d>/$<m>/$<y>');
            console.log(r);
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('15/01/2020');
    });

    test('const 변수 regex + replace의 $<name> 추적', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const re = /(?<y>\\d{4})-(?<m>\\d{2})-(?<d>\\d{2})/;
            console.log('2020-01-15'.replace(re, '$<d>/$<m>/$<y>'));
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('15/01/2020');
    });

    test('template literal replacement (보간 없음)의 $<name>', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const r = 'hello'.replace(/(?<word>\\w+)/, \`<$<word>>\`);
            console.log(r);
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('<hello>');
    });

    test('const 변수 regex + template literal 조합', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const re = /(?<a>\\w+)-(?<b>\\d+)/;
            console.log('foo-42'.replace(re, \`[$<b>:$<a>]\`));
          `,
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('[42:foo]');
    });

    test('template replacement 에 " / 개행 — 정적 재작성 bail, 런타임 경로로 정상 (#4203)', async () => {
      // 회귀: template 본문을 " 재인용 시 escape 없이 verbatim emit → 본문에
      // " 또는 raw 개행이 있으면 SyntaxError 산출물. bail 후엔 template 그대로
      // 유지되어 __wrapRegExp Symbol.replace 가 런타임에 동일 의미로 처리.
      const result = await bundleAndRun(
        {
          'index.ts': [
            'console.log("x9".replace(/(?<y>\\d+)/, `a"b $<y>`));',
            'console.log("x9".replace(/(?<y>\\d+)/, `l1',
            'l2 $<y>`));',
          ].join('\n'),
        },
        'index.ts',
        ['--target=es2017'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('xa"b 9\nxl1\nl2 9');
    });

    test('let 변수 regex는 추적 안 됨 (재할당 가능)', async () => {
      // let 은 재할당 가능 → 추적 비활성. ES2018+ 타겟이라 named group 그대로 유지.
      const result = await bundleAndRun(
        {
          'index.ts': `
            let re = /(?<n>\\d+)/;
            console.log('a1'.replace(re, '<$<n>>'));
          `,
        },
        'index.ts',
        ['--target=es2018'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('a<1>');
    });

    test('regex literal escape in character class', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const re = /[\\u0041-\\u005A]/;
            console.log(re.test('A'), re.test('a'));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('true false');
    });
  });

  describe('cross-target matrix (같은 코드, 여러 target)', () => {
    const code = `
      class Counter {
        count = 0;
        inc(n: number = 1) { this.count += n; return this; }
      }
      const c = new Counter();
      c.inc().inc(2).inc();
      const arr = [c.count, ...[c.count + 1]];
      console.log(arr.join(','));
    `;
    const targets = ['es5', 'es2015', 'es2017', 'es2020'] as const;
    for (const t of targets) {
      test(`동일 코드 — target=${t}`, async () => {
        const result = await bundleAndRun({ 'index.ts': code }, 'index.ts', [`--target=${t}`]);
        cleanup = result.cleanup;
        expect(result.exitCode).toBe(0);
        expect(result.runOutput).toBe('4,5');
      });
    }
  });

  describe('추가 일반 엣지 케이스', () => {
    test('arrow returning object literal `() => ({})`', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const fn = (x: number) => ({ value: x * 2 });
            console.log(fn(5).value);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('10');
    });

    test('logical assignment in deep member access', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const obj: any = { a: { b: { c: null } } };
            obj.a.b.c ??= compute();
            function compute() { return 42; }
            console.log(obj.a.b.c);
          `,
        },
        'index.ts',
        ['--target=es2020'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('42');
    });

    test('try-catch-finally + return: finally가 catch보다 우선', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            function fn(): string {
              try {
                throw new Error('boom');
              } catch (e: any) {
                return 'caught:' + e.message;
              } finally {
                return 'finally-wins';
              }
            }
            console.log(fn());
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('finally-wins');
    });

    test('generator + yield in for loop with break', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            function* g() {
              for (let i = 0; i < 10; i++) {
                if (i === 5) break;
                yield i;
              }
            }
            const arr = [];
            for (const v of g()) arr.push(v);
            console.log(arr.join(','));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('0,1,2,3,4');
    });

    test('generator + for loop continue skips odd', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            function* g() {
              for (let i = 0; i < 6; i++) {
                if (i % 2 === 1) continue;
                yield i;
              }
            }
            const arr: any[] = [];
            for (const v of g()) arr.push(v);
            console.log(arr.join(','));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('0,2,4');
    });

    test('generator + while loop with break', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            function* g() {
              let i = 0;
              while (i < 10) {
                if (i === 3) break;
                yield i;
                i++;
              }
            }
            const arr: any[] = [];
            for (const v of g()) arr.push(v);
            console.log(arr.join(','));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('0,1,2');
    });

    test('generator + 중첩 for loop, inner break만', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            function* g() {
              for (let i = 0; i < 3; i++) {
                for (let j = 0; j < 10; j++) {
                  if (j === 2) break;
                  yield i * 10 + j;
                }
              }
            }
            const arr: any[] = [];
            for (const v of g()) arr.push(v);
            console.log(arr.join(','));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('0,1,10,11,20,21');
    });

    test('generator + labeled outer break', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            function* g() {
              outer: for (let i = 0; i < 3; i++) {
                for (let j = 0; j < 10; j++) {
                  if (i === 1 && j === 1) break outer;
                  yield i * 10 + j;
                }
              }
            }
            const arr: any[] = [];
            for (const v of g()) arr.push(v);
            console.log(arr.join(','));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('0,1,2,3,4,5,6,7,8,9,10');
    });

    test('generator + for-of with break', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            function* g() {
              for (const n of [1, 2, 3, 4, 5]) {
                if (n === 4) break;
                yield n * 10;
              }
            }
            const arr: any[] = [];
            for (const v of g()) arr.push(v);
            console.log(arr.join(','));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('10,20,30');
    });

    test('tagged template + 다중 expression', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            function tag(strs: TemplateStringsArray, ...vals: any[]): string {
              let out = '';
              for (let i = 0; i < strs.length; i++) {
                out += strs[i];
                if (i < vals.length) out += '<' + vals[i] + '>';
              }
              return out;
            }
            const a = 1, b = 2, c = 3;
            console.log(tag\`x=\${a},y=\${b},z=\${c}\`);
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('x=<1>,y=<2>,z=<3>');
    });

    test('computed class method name + key 표현식', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const k = 'greet';
            class C {
              [k + '!']() { return 'hi'; }
              [\`get_\${k}\`]() { return 'getter'; }
            }
            const c: any = new C();
            console.log(c['greet!'](), c['get_greet']());
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('hi getter');
    });

    test('async arrow + try-catch-finally', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const fn = async () => {
              try { return await Promise.resolve('a'); }
              catch (e) { return 'err'; }
              finally { /* no-op */ }
            };
            fn().then(v => console.log(v));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('a');
    });

    test('destructuring in for-of with rest', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const data: number[][] = [[1, 2, 3], [4, 5, 6]];
            const out: string[] = [];
            for (const [first, ...rest] of data) {
              out.push(first + ':' + rest.join('+'));
            }
            console.log(out.join('|'));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('1:2+3|4:5+6');
    });

    test('Symbol.iterator 직접 구현 + spread + for-of', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const obj = {
              [Symbol.iterator]() {
                let i = 0;
                return {
                  next() { return i < 3 ? { value: i++, done: false } : { value: undefined, done: true }; }
                };
              }
            };
            const a = [...(obj as any)];
            const b: number[] = [];
            for (const v of obj as any) b.push(v);
            console.log(a.join(','), b.join(','));
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('0,1,2 0,1,2');
    });

    test('async generator + yield* 위임 (ES2018+)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            async function* inner() { yield 1; yield 2; }
            async function* outer() { yield 0; yield* inner(); yield 3; }
            (async () => {
              const arr: number[] = [];
              for await (const v of outer()) arr.push(v);
              console.log(arr.join(','));
            })();
          `,
        },
        'index.ts',
        ['--target=es2018'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('0,1,2,3');
    });

    test('nullish coalescing chain with falsy values', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const a = 0;
            const b = '';
            const c = false;
            const d = null;
            console.log(a ?? 'A', b ?? 'B', c ?? 'C', d ?? 'D');
          `,
        },
        'index.ts',
        ['--target=es2019'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('0  false D');
    });

    test('class extends 표현식 (computed class)', async () => {
      const result = await bundleAndRun(
        {
          'index.ts': `
            const mixin = (Base: any) => class extends Base { extra() { return 'mixin'; } };
            class P { greet() { return 'hi'; } }
            class C extends mixin(P) {}
            const c: any = new C();
            console.log(c.greet(), c.extra());
          `,
        },
        'index.ts',
        ['--target=es5'],
      );
      cleanup = result.cleanup;
      expect(result.exitCode).toBe(0);
      expect(result.runOutput).toBe('hi mixin');
    });
  });

  describe('미해결 (알려진 한계)', () => {
    test.todo('named capture group의 .groups 객체 접근 (Hermes regex 한계)', () => {
      // const m = 'abc'.match(/(?<x>a)/);
      // expect(m?.groups?.x).toBe('a');
      // 현재 named group을 strip만 하므로 groups 객체가 생성되지 않음
    });

    test.todo('regex /v flag (ES2024 unicodeSets) 다운레벨링');
  });
});
