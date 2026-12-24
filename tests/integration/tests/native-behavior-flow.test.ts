import { afterAll, describe, expect, test } from 'bun:test';
import { execFile } from 'node:child_process';
import { mkdir, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { createFixture, ZNTC_BIN } from './helpers';

// Flow programs, each beside plain JavaScript that prints the same thing.
const modes = [
  [],
  ['--minify'],
  ['--target=es5'],
  ['--target=es2015'],
  ['--bundle'],
  ['--target=es5', '--bundle', '--minify'],
];

const programs: Record<string, [flow: string, plain: string][]> = {
  'match statements and expressions': [
    [
      'function g(a){match(a){1=>{return "one"} 2=>{return "two"} _=>{return "other"}}}console.log(g(1),g(2),g(3))',
      'function g(a){if(a===1)return "one";if(a===2)return "two";return "other"}console.log(g(1),g(2),g(3))',
    ],
    [
      'const o=[];for(const a of [1,2,3,4]){match(a){1=>{continue} 3=>{break} _=>{o.push(a)}}o.push("x"+a)}console.log(o.join())',
      'const o=[];for(const a of [1,2,3,4]){if(a===1)continue;if(a===3)break;o.push(a);o.push("x"+a)}console.log(o.join())',
    ],
    [
      'class A{v=5;m(a){match(a){1=>{console.log(this.v)} _=>{console.log(arguments.length)}}}}new A().m(1);new A().m(2)',
      'class A{v=5;m(a){if(a===1)console.log(this.v);else console.log(arguments.length)}}new A().m(1);new A().m(2)',
    ],
    [
      'class A{v=5;m(a){return match(a){1=>this.v,_=>arguments.length}}}console.log(new A().m(1),new A().m(2,3))',
      'class A{v=5;m(a){return a===1?this.v:arguments.length}}console.log(new A().m(1),new A().m(2,3))',
    ],
    [
      'class A{v=5;m(a){return match(a){{x:const y}=>this.v+y,_=>0}}}console.log(new A().m({x:1}),new A().m(2))',
      'class A{v=5;m(a){return a&&a.x?this.v+a.x:0}}console.log(new A().m({x:1}),new A().m(2))',
    ],
    ['match(3){1=>{} const x=>{const y=x+1;console.log(x,y)}}', 'console.log(3,4)'],
    [
      'match([1,2]){[const a,const b]=>{const c=a+b;(()=>console.log(c))()} _=>{}}',
      'console.log(3)',
    ],
    [
      'const r=[];match({k:"a",n:2}){{k:"b"}=>{r.push(1)} {k:"a",n:const n} if(n>5)=>{r.push(2)} {k:"a",...const rest}=>{r.push(rest.n)}}console.log(r.join())',
      'console.log("2")',
    ],
    [
      'function f(a){let t=0;match(a){1=>{let t=9;t++} _=>{t=1}}return t}console.log(f(1),f(2))',
      'console.log(0,1)',
    ],
    [
      'async function f(a){match(a){1=>{await 0;return "a"} _=>{return await Promise.resolve("b")}}}f(1).then(v=>f(2).then(w=>console.log(v,w)))',
      'setTimeout(()=>console.log("a","b"))',
    ],
    [
      'function*f(a){match(a){1=>{yield 1;yield 2} _=>{yield 3}}yield 4}console.log([...f(1)].join(),[...f(2)].join())',
      'console.log("1,2,4","3,4")',
    ],
    [
      'async function f(a){const r=match(a){1=>await Promise.resolve("a"),_=>"b"};return r}f(1).then(v=>f(2).then(w=>console.log(v,w)))',
      'setTimeout(()=>console.log("a","b"))',
    ],
    [
      'function*f(a){const r=match(a){1=>yield 1,_=>2};yield r}const i=f(1);i.next();console.log(i.next(7).value,[...f(2)].join())',
      'console.log(7,"2")',
    ],
    [
      'const f=(a)=>{match(a){"x"=>{match(1){1=>{return "in"}}} _=>{return "out"}}return "after"};console.log(f("x"),f("y"))',
      'console.log("in","out")',
    ],
    ['out:for(;;){match(1){1=>{break out}}}console.log("done")', 'console.log("done")'],
    [
      'const fs=[];for(const i of [1,2])match(i){const x=>{fs.push(()=>x)}}console.log(fs.map(f=>f()).join())',
      'console.log("1,2")',
    ],
    [
      'let n=0;match(n++){0=>{console.log("zero",n)} _=>{console.log("no")}}',
      'console.log("zero",1)',
    ],
    ['match(1){1=>{var v=5}}console.log(v)', 'console.log(5)'],
    ['match(1){1=>{function q(){return 4}console.log(q())}}', 'console.log(4)'],
    ['if(1)match(1){1=>{console.log("if")}}else console.log("else")', 'console.log("if")'],
    ['const x=match("b"){"a"|"b"=>1,_=>2};console.log(x)', 'console.log(1)'],
    ['match(5){1|5=>{console.log("ok")}}', 'console.log("ok")'],
    ['match(1){1=>console.log("e"),_=>0}', 'console.log("e")'],
    ['match(1){1=>{}}\n(console.log("p"))', 'console.log("p")'],
    ['label:match(1){1=>{break label}}console.log("l")', 'console.log("l")'],
    [
      'class B{m(){return 3}}class C extends B{m(a){match(a){1=>{return super.m()} _=>{}}return match(a){{q:const q}=>super.m()+q,_=>0}}}console.log(new C().m(1),new C().m({q:1}))',
      'console.log(3,4)',
    ],
    [
      'switch(1){case 1:match(2){2=>{break}}console.log("no")}console.log("sw")',
      'console.log("sw")',
    ],
    [
      'const x=match(5){1=>{a:1},_=>{b:2}};console.log(JSON.stringify(x))',
      'console.log(JSON.stringify({b:2}))',
    ],
    [
      'try{match("z"){"a"=>{}}}catch(e){console.log(e)}',
      `console.log("Match: No case succesfully matched. Make exhaustive or add a wildcard case using '_'. Argument: z")`,
    ],
    [
      'try{const q=match("z"){"a"=>1};console.log(q)}catch(e){console.log(typeof e)}',
      'console.log("string")',
    ],
    [
      'function f(v){return match(v){{type:"a",value:const v}=>v,{type:"b",list:[const h,...const t]}=>h+t.length,[]=>"empty",[_]=>"one",null=>"null",undefined=>"undef",-1=>"neg",true|false=>"bool","s" as const s=>s,const n if(n>10)=>"big",_=>"other"}}console.log([{type:"a",value:1},{type:"b",list:[1,2,3]},[],[1],null,undefined,-1,false,"s",11,5].map(f).join())',
      'console.log([1,3,"empty","one","null","undef","neg","bool","s","big","other"].join())',
    ],
    [
      'class P{constructor(x){this.x=x}}const f=v=>match(v){P{x:0}=>"zero",P{x:const x}=>"p"+x,NaN=>"nan",{"a-b":const q}=>q,{1:const o}=>o,_=>"no"};console.log(f(new P(0)),f(new P(2)),f(NaN),f({"a-b":3}),f({1:4}),f({}),f(null))',
      'console.log("zero","p2","nan",3,4,"no","no")',
    ],
    [
      'const o={a:{b:2}};const r=match(o.a.b){1=>"x",2=>"y",_=>"z"};console.log(r)',
      'console.log("y")',
    ],
    [
      'const E={A:"a",B:"b"};const f=v=>match(v){E.A=>1,E["B"]=>2,_=>3};console.log(f("a"),f("b"),f("c"))',
      'console.log(1,2,3)',
    ],
    [
      'const f=(a,b)=>match(a,b){[1,2]=>"12",[1,_]=>"1_",_=>"__"};console.log(f(1,2),f(1,3),f(2,2))',
      'console.log("12","1_","__")',
    ],
    [
      'const {a,...r}=match({a:1,b:2,c:3}){{a:const a,...const rest}=>({a,...rest}),_=>({})};console.log(a,JSON.stringify(r))',
      'console.log(1,JSON.stringify({b:2,c:3}))',
    ],
    [
      'const f=v=>match(v){{k:undefined}=>"has",_=>"none"};console.log(f({k:undefined}),f({}))',
      'console.log("has","none")',
    ],
    [
      'const f=v=>match(v){{k:_}=>"has",_=>"none"};console.log(f({k:undefined}),f({}))',
      'console.log("has","none")',
    ],
    [
      'async function f(v){return match(v){{p:const p}=>await p,_=>0}}f({p:Promise.resolve(3)}).then(console.log)',
      'console.log(3)',
    ],
    [
      'function*f(v){return match(v){{p:const p}=>(yield p)+this.k,_=>0}}const i=f.call({k:1},{p:3});console.log(i.next().value,i.next(4).value)',
      'console.log(3,5)',
    ],
    [
      'var match=(x)=>x+1;console.log(match(1));match(2);{console.log("b")}',
      'console.log(2);console.log("b")',
    ],
    ['const match=(x)=>x;const y=match(3)\n{console.log(y)}', 'console.log(3)'],
    [
      'const _m1=1,_m2=2;match(_m1+_m2){3=>{console.log("ok",_m1,_m2)} _=>{}}',
      'console.log("ok",1,2)',
    ],
    ['switch(1){case 1:{match(1){_=>{console.log("a")}}}}', 'console.log("a")'],
    [
      'const f=v=>{match(v){1|2=>{return "low"} 3=>{} _=>{throw "x"}}return "end"};console.log(f(1),f(3));try{f(9)}catch(e){console.log(e)}',
      'console.log("low","end");console.log("x")',
    ],
    [
      'let s="";for(const v of [1,2,3]){match(v){const x if(x%2)=>{s+=x;continue} _=>{}}s+="-"}console.log(s)',
      'console.log("1-3")',
    ],
  ],
  'match beside names it uses itself': [
    [
      "function classify(value) {\n const Array = { isArray: () => false };\n const matched = match (value) { [const first] => first, _ => 0 };\n return [matched, Array.isArray([])].join(' ');\n}\nconsole.log(classify([4]));",
      'console.log("4 false")',
    ],
    [
      "function f(Array, v){return match(v){[1]=>'a',_=>'b'}}console.log(f(0,[1]))",
      'console.log("a")',
    ],
    [
      'function f(v){match(v){[1]=>{var Array=1}_=>{}}return typeof Array}console.log(f([1]))',
      'console.log("number")',
    ],
    ["class Array{}console.log(match([1]){[1]=>'a',_=>Array})", 'console.log("a")'],
    ["function Number(){}console.log(match(0/0){NaN=>'nan',_=>Number})", 'console.log("nan")'],
    [
      "function f(){try{throw 1}catch(Number){return match(0/0){NaN=>'nan',_=>Number}}}console.log(f(),match(NaN){NaN=>1,_=>2})",
      'console.log("nan 1")',
    ],
    [
      "function f({Array:[Number]}){return match([0/0]){[NaN]=>'x',_=>Number}}console.log(f({Array:[3]}))",
      'console.log("x")',
    ],
    ["console.log(match({Array:[1]}){{Array:[1]}=>'k',_=>0});const Array=1", 'console.log("k")'],
  ],
  'component and hook declarations': [
    [
      'function React(){} React.forwardRef=f=>(p,r)=>f(p,r);component C(ref,x: number,...{a, b: c}: P) {return [ref,x,a,c].join()}\nconsole.log(C({x:1,a:2,b:3},"R"))',
      'console.log("R,1,2,3")',
    ],
    [
      'const React={forwardRef:f=>(p,r)=>f(p,r)};export default component D(ref,...p: P) {return ref+JSON.stringify(p)}\nconsole.log(D({x:1},"R"))',
      `console.log('R{"x":1}')`,
    ],
    [
      'export default component D(x: number, ...p: P) {return x+JSON.stringify(p)}\nconsole.log(D({x:1,y:2}))',
      `console.log('1{"y":2}')`,
    ],
    ['async component D(x: number) {return await x}\nD({x:1}).then(console.log)', 'console.log(1)'],
    [
      'async hook useD(x: number) {return await x}\nuseD({x:1}).then(console.log)',
      'console.log(1)',
    ],
    [
      'export default async component D(x: number) {return await x}\nD({x:1}).then(console.log)',
      'console.log(1)',
    ],
    [
      'component D(for as f = 3, "a-b" as g?: string, h as {i} = {i:5}) {return [f,g,i].join()}\nconsole.log(D({"a-b":2}),D({for:1}))',
      'console.log("3,2,5","1,,5")',
    ],
    ['component D(...{a, b}: P) {return a+b}\nconsole.log(D({a:1,b:2}))', 'console.log(3)'],
  ],
  'types that disappear': [
    [
      'type O={readonly a:T,writeonly b:T,readonly 1:T,readonly:T};type M<in K,out V>={[P in K]?:V,[P in K]-?:V};type I=O?.["a"]?.["b"];type N=??O;type U=[O,...];opaque type Q super O extends M<O,O>=O;console.log(1)',
      'console.log(1)',
    ],
    [
      'declare class A<T> extends B<T> mixins C implements D{a:T,proto b:T;static c():void}declare function f(string,x:T,...Array<T>):void;declare hook useA():void;class K{readonly x:number=1;static readonly y:number=2;readonly z:number}console.log(new K().x,K.y,"z" in new K())',
      'console.log(1,2,false)',
    ],
    [
      'const f=():{x:string=>void}=>({x(){console.log("x")}});const g=(x:mixed):implies x is string=>typeof x==="string";f().x();console.log(g("a"))',
      'console.log("x");console.log(true)',
    ],
  ],
};

function run(command: string, args: string[], cwd: string): Promise<string> {
  return new Promise((resolve) => {
    execFile(command, args, { cwd, timeout: 60_000 }, (error, stdout, stderr) => {
      const failure = error ? `\n[exit ${error.code}] ${stderr.trim().split('\n').slice(-4)}` : '';
      resolve(stdout + failure);
    });
  });
}

describe('Flow programs behave as the JavaScript they stand for', () => {
  const cleanups: (() => Promise<void>)[] = [];
  afterAll(async () => {
    for (const cleanup of cleanups) await cleanup();
  });

  for (const [group, cases] of Object.entries(programs)) {
    test(
      group,
      async () => {
        const { dir, cleanup } = await createFixture({ 'package.json': '{"type":"module"}' });
        cleanups.push(cleanup);
        const failures: string[] = [];
        const queue = cases.entries();
        const worker = async () => {
          for (const [index, [source, plain]] of queue) {
            const cwd = join(dir, String(index));
            await mkdir(cwd, { recursive: true });
            await writeFile(join(cwd, 'input.js'), source);
            await writeFile(join(cwd, 'plain.js'), plain);
            const expected = await run('node', ['plain.js'], cwd);
            for (const [i, mode] of modes.entries()) {
              const output = `output${i}.js`;
              const build = await run(ZNTC_BIN, ['input.js', '--flow', ...mode, '-o', output], cwd);
              const actual = await run('node', [output], cwd);
              if (actual !== expected)
                failures.push(
                  `${mode.join(' ')}\n${source}\nexpected ${expected}\nactual ${actual}\n${build}`,
                );
            }
          }
        };
        await Promise.all(Array.from({ length: 6 }, worker));
        expect(failures).toEqual([]);
      },
      { timeout: 180_000 },
    );
  }
});
