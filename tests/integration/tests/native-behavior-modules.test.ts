import { afterAll, describe, expect, test } from 'bun:test';
import { execFile } from 'node:child_process';
import { readFile, symlink } from 'node:fs/promises';
import { join } from 'node:path';
import { createFixture, ZNTC_BIN } from './helpers';

type Files = Record<string, string>;

function run(command: string, args: string[], cwd: string): Promise<string> {
  return new Promise((resolve) => {
    execFile(command, args, { cwd, timeout: 60_000 }, (error, stdout, stderr) => {
      const failure = error ? `\n[exit ${error.code}] ${stderr.trim().split('\n').slice(-4)}` : '';
      resolve(stdout + failure);
    });
  });
}

/** The first file of each graph is its entry. */
const graphs: Record<string, { modes: string[][]; files: Files[] }> = {
  'a namespace exported by a module that require() loads': {
    modes: [
      ['--format=cjs'],
      ['--format=cjs', '--minify'],
      ['--format=iife'],
      ['--format=cjs', '--target=es5'],
      ['--format=cjs', '--platform=react-native'],
      ['--format=cjs', '--platform=react-native', '--minify'],
    ],
    files: [
      {
        'e.cjs':
          "const o={get Reg(){return require('./reg.mjs').Reg}};console.log(o.Reg.f(),o.Reg.v,Object.keys(o.Reg).join());\n",
        'reg.mjs': "import * as Reg from './impl.mjs';globalThis.reg=Reg;Reg.f();export {Reg};\n",
        'impl.mjs': 'export function f(){return v+1};export let v=1;\n',
      },
      {
        'e.cjs': "const {Reg}=require('./reg.mjs');Reg.inc();console.log(Reg.v);\n",
        'reg.mjs': "import * as Reg from './impl.mjs';export {Reg};\n",
        'impl.mjs': 'export let v=1;export const inc=()=>++v;\n',
      },
      {
        'e.cjs':
          "const m=require('./reg.mjs');console.log(m.Other.v,m.default.v,Object.keys(m).filter(k=>k!=='__esModule').join());\n",
        'reg.mjs':
          "import * as Reg from './impl.mjs';console.log(typeof Reg);export {Reg as Other,Reg as default};\n",
        'impl.mjs': 'export let v=1;\n',
      },
      {
        'e.cjs': "const {Reg}=require('./reg.mjs');console.log(Reg.a,Reg.v);\n",
        'reg.mjs': "import * as Reg from './impl.mjs';console.log(typeof Reg);export {Reg};\n",
        'impl.mjs': "export * from './c.cjs';export let v=1;\n",
        'c.cjs': 'exports.a=5;\n',
      },
      {
        'e.cjs': "const {Reg}=require('./reg.mjs');console.log(Reg.a,Reg.default.a);\n",
        'reg.mjs': "import * as Reg from './c.cjs';console.log(typeof Reg);export {Reg};\n",
        'c.cjs': 'exports.a=5;\n',
      },
    ],
  },
  'a package that lists the files with side effects': {
    modes: [
      ['--format=cjs'],
      ['--format=iife', '--target=es5'],
      ['--format=cjs', '--platform=react-native'],
      ['--format=cjs', '--platform=react-native', '--minify'],
    ],
    files: ['e.mjs', 'e.cjs'].flatMap((entry) =>
      ["globalThis.log=['fx'];export {};\n", "globalThis.log=['fx'];\n"].map((setup) => ({
        [entry]:
          entry === 'e.mjs'
            ? "import {x} from './user.mjs';console.log(x,log.join());\n"
            : "const {x}=require('./user.mjs');console.log(x,log.join());\n",
        'user.mjs': "import 'pkg';import 'pkg';export const x=1;log.push('user');\n",
        'node_modules/pkg/package.json':
          '{"name":"pkg","type":"module","main":"index.js","sideEffects":["*.fx.js","again.js","index.js"]}',
        'node_modules/pkg/index.js': "import './again.js';export * from './b.js';\n",
        'node_modules/pkg/again.js': "import './a.fx.js';import './index.js';\n",
        'node_modules/pkg/a.fx.js': setup,
        'node_modules/pkg/b.js': 'export const b=1;\n',
      })),
    ),
  },
  'a file with a folded expression requires another': {
    modes: [
      ['--format=cjs', '--minify-syntax'],
      ['--format=cjs', '--minify'],
      ['--format=cjs', '--minify-syntax', '--target=es5'],
      ['--format=cjs', '--minify-syntax', '--platform=react-native'],
    ],
    files: [
      'get: function() { return N; } });\nfunction Inner() { return 1; }\nconst N = Inner;\n',
      'value: function() { return 1; } });\n',
    ].map((rest) => ({
      'e.mjs': "import {root} from './root.cjs';console.log(root());\n",
      'root.cjs':
        "exports.root = root;\nconst n = require('./n.cjs');\nfunction root() { return 'a' === 'b' ? 0 : n.N(); }\n",
      'n.cjs': `Object.defineProperty(exports, 'N', { enumerable: true, ${rest}`,
    })),
  },
  'a barrel with code of its own between files without side effects': {
    modes: [
      ['--format=cjs'],
      ['--format=cjs', '--minify'],
      ['--format=iife', '--target=es5'],
      ['--format=cjs', '--platform=react-native'],
      ['--format=cjs', '--platform=react-native', '--minify'],
    ],
    files: [
      'if (log) { f(); }',
      'const y = { f };y.f();',
      'let y;y = f;log.push(typeof y);',
      'const y = f;',
      'class Y extends C {}',
      'export { f };const y = `${C.name}`;',
    ].flatMap((code) =>
      // A call or an assignment runs in both, a condition only in the first (docs/DECISIONS.md, D114). A plain
      // number would be copied into its reader, and then no name comes through the file.
      (code.startsWith('if') ? ['["index.js"]'] : ['["index.js"]', 'false']).map((sideEffects) => ({
        'e.cjs':
          "globalThis.log=[];const {read}=require('./user.mjs');console.log(read(),log.join());\n",
        'user.mjs': "import {a} from 'pkg';export const read=()=>a;\n",
        'node_modules/pkg/package.json': `{"name":"pkg","type":"module","main":"index.js","sideEffects":${sideEffects}}`,
        'node_modules/pkg/index.js': `import {f, C} from './f.js';\n${code}\nexport {a} from './a.js';\n`,
        'node_modules/pkg/f.js': "export function f(){log.push('f')}export class C{}\n",
        'node_modules/pkg/a.js': "export const a=Number('1');\n",
      })),
    ),
  },
  'modules that only import() reaches': {
    modes: [
      ['--format=esm'],
      ['--format=esm', '--minify'],
      ['--format=iife'],
      ['--format=iife', '--target=es2017', '--minify'],
      ['--format=cjs'],
      ['--format=cjs', '--minify'],
    ],
    files: [
      {
        'e.mjs':
          "console.log('entry');const m=await import('./mid.mjs');console.log(m.w,new m.L().k);for await(const x of m.default())console.log(x);\n",
        'mid.mjs':
          "import {v,K} from './dep.mjs';console.log('mid');export const w=v;export class L extends K{};export default async function*g(){yield*[1,v]}\n",
        'dep.mjs': "console.log('dep');export const v=42;export class K{get k(){return 'K'}}\n",
      },
      {
        'e.mjs': "console.log('entry');if(globalThis.never)import('./mid.mjs');\n",
        'mid.mjs': "import './dep.mjs';console.log('mid');\n",
        'dep.mjs': "console.log('dep');\n",
      },
      {
        'e.mjs': "import('./mid.mjs').then(m=>console.log(m.w,m.default));console.log('sync');\n",
        'mid.mjs': "import {v} from './dep.mjs';export const w=v;export default v;\n",
        'dep.mjs': 'export const v=await new Promise(r=>setTimeout(()=>r(42),3));\n',
      },
      {
        'e.mjs': "const m=await import('./barrel.mjs');m.inc();console.log(m.v,m.n,m.ns.v);\n",
        'barrel.mjs':
          "export {v} from './dep.mjs';export * from './n.mjs';export * as ns from './dep.mjs';\n",
        'dep.mjs': 'export const v=await Promise.resolve(42);\n',
        'n.mjs': 'export let n=1;export const inc=()=>++n;\n',
      },
      {
        'e.mjs': "import('./rejected.mjs').catch(e=>console.log('caught',e.message));\n",
        'rejected.mjs': "await Promise.reject(new Error('boom'));\n",
      },
      {
        'e.mjs':
          "import {lang} from './i18n.mjs';import {shared} from './shared.mjs';console.log(lang,shared);\n",
        'i18n.mjs': "export const lang=(await import('./en.mjs')).default;\n",
        'en.mjs': "import {shared} from './shared.mjs';export default 'en-'+shared;\n",
        'shared.mjs': "export const shared='S';console.log('shared');\n",
      },
    ],
  },
  'names that strict code reserves': {
    modes: [
      ['--format=esm'],
      ['--format=esm', '--target=es5'],
      ['--format=esm', '--minify'],
      ['--format=cjs'],
      ['--format=iife'],
    ],
    files: [
      {
        'e.mjs': "import {v,f} from './dep.cjs';console.log(v,JSON.stringify(f(2)));\n",
        'package.json': '{"name":"p"}',
        'dep.cjs':
          "var package=require('./package.json');exports.v=package.name||'none';exports.f=function(static){var let=static+1;return {static,let,package:typeof package}};\n",
      },
      {
        'e.js':
          'var await=1,yield=2,package$1=3,package=4;function g(await,public){return await+public}console.log(await,yield,package$1,package,g(5,010));\n',
      },
      {
        'e.cjs':
          "class A{static static=1}try{throw 08}catch(static){console.log(static,A.static,'\\101')}\n",
      },
    ],
  },
  'dead branches in wrapped modules': {
    modes: [
      [],
      ['--minify'],
      ['--target=es5'],
      ['--target=es5', '--minify'],
      ['--format=cjs'],
      ['--format=iife', '--minify'],
    ],
    files: [
      {
        'e.mjs': "import {go} from './b.cjs';go();\n",
        'b.cjs':
          "const m=require('./m.mjs');exports.go=()=>console.log(m.get(),m.q,m.set(4),m.get());\n",
        'm.mjs':
          'if(false){var q=5;for(var i of []){}}\nexport const get=()=>[q,typeof i].join();export const set=v=>q=v;export {q};\n',
      },
      {
        'e.mjs':
          "import {DEV} from './c.mjs';if(DEV){var q=1;function z(){}}else console.log('p');console.log(q);if(!DEV){console.log('k')}else var y=2;console.log(y);\n",
        'c.mjs': 'export const DEV=false;\n',
      },
      {
        'e.mjs': "import * as n from './m.mjs';console.log(n.q,n.r);\n",
        'm.mjs': "import {DEV} from './c.mjs';if(DEV){var q=1}else{var r=2}export {q,r};\n",
        'c.mjs': 'export const DEV=false;\n',
      },
      {
        'e.cjs':
          "const {DEV}=require('./c.cjs');if(DEV){var q=1}console.log(q);if(false){for(const a of [1]){var z=a}}console.log(z);\n",
        'c.cjs': 'exports.DEV=false;\n',
      },
      {
        'e.cjs':
          'exports.f=function(){if(false){for(const a of [1]){var z=a;try{var t=1}catch{}}}return [z,t]};console.log(exports.f());\n',
      },
      {
        'e.cjs':
          'async function f(){if(false){for await(const a of []){var z=await a}}await 0;return z}f().then(x=>console.log(x));function* g(){if(false){var y=yield 1}yield y}console.log([...g()]);\n',
      },
    ],
  },
  'CommonJS files read this, arguments and return': {
    modes: [
      [],
      ['--minify'],
      ['--target=es5'],
      ['--target=es2015'],
      ['--format=cjs'],
      ['--platform=node', '--format=cjs'],
    ],
    files: [
      { 'input.cjs': 'console.log(this===module.exports,typeof arguments,arguments.length)' },
      { 'input.cjs': 'exports.a=1;console.log(JSON.stringify(this))' },
      { 'input.cjs': 'this.a=1;console.log(JSON.stringify(module.exports))' },
      { 'input.cjs': 'console.log(require("./b.cjs").x)', 'b.cjs': 'this.x=5' },
      {
        'input.cjs': 'console.log(JSON.stringify(require("./b.cjs")))',
        'b.cjs': '(function(root){root.x=6})(this)',
      },
      {
        'input.cjs': 'console.log(JSON.stringify(require("./b.cjs")))',
        'b.cjs': '(()=>{this.x=7})()',
      },
      {
        'input.cjs': 'console.log(JSON.stringify(require("./b.cjs")))',
        'b.cjs': 'var f=()=>()=>this;exports.q=f()()===exports',
      },
      {
        'input.cjs': 'console.log(JSON.stringify(require("./b.cjs")))',
        'b.cjs':
          'exports.n=arguments.length;exports.r=arguments[1]===require;exports.e=arguments[0]===exports;exports.m=arguments[2]===module',
      },
      {
        'input.cjs': 'console.log(JSON.stringify(require("./b.cjs")))',
        'b.cjs': 'module.exports={t:this===module.exports,k:Object.keys(this)}',
      },
      {
        'input.mjs': 'import b from "./b.cjs";console.log(JSON.stringify(b))',
        'b.cjs': 'this.x=5;class A{static y=1;z=this}exports.w=new A().z!==this',
      },
      {
        'input.mjs': 'import * as b from "./b.cjs";console.log(b.default.x)',
        'b.cjs': '"use strict";this.x=5',
      },
      { 'input.cjs': 'var a=1;console.log(globalThis.a,this.a);b=2;console.log(globalThis.b)' },
      { 'input.cjs': 'return console.log("top")' },
      { 'input.mjs': 'console.log(this===undefined,typeof this)' },
      { 'input.mjs': 'const f=()=>this;console.log(f())' },
      { 'input.cjs': 'function f(){return typeof this}console.log(f())' },
      { 'input.cjs': 'console.log(require("./b.js").x)', 'b.js': 'var self=this;self.x=9' },
      {
        'input.cjs':
          'console.log(typeof __filename,typeof __dirname,typeof require,typeof module,typeof exports)',
      },
      { 'input.cjs': 'console.log("a");return;console.log("b")' },
      { 'input.js': 'console.log("a");return;console.log("b")' },
      {
        'input.cjs': 'require("./b.cjs");console.log("after")',
        'b.cjs': 'console.log("b1");if(1)return;console.log("b2")',
      },
      {
        'input.cjs': 'require("./b.js");console.log("after")',
        'b.js': 'console.log("b1");return 5;console.log("b2")',
      },
      {
        'input.mjs': 'import "./b.cjs";console.log("after")',
        'b.cjs': 'console.log("b1");{return}console.log("b2")',
      },
      {
        'input.mjs': 'import b from "./b.cjs";console.log(b.x)',
        'b.cjs': 'exports.x=1;return;exports.x=2',
      },
      {
        'input.mjs': 'import "./b.js";console.log("after")',
        'b.js': 'console.log("b1");return;console.log("b2")',
      },
      { 'input.cjs': 'function f(){return 1}console.log(f());for(;;){return}' },
      { 'input.cjs': 'var x=1;try{return}finally{console.log("fin",x)}' },
    ],
  },
  'this at the top of an ES module is undefined': {
    modes: [
      ['--format=esm'],
      ['--format=esm', '--minify'],
      ['--format=esm', '--target=es5'],
      ['--format=esm', '--target=es2015'],
    ],
    files: [
      {
        'input.mjs':
          'import "./b.mjs";console.log(this,(()=>this)(),typeof this,this?.x);class A{x=this;[(console.log(this),"k")]=1;static s=this===A;static{console.log(this===A)}m(){return this}}console.log(new A().m()===undefined,A.s);const o={m(){return this===o},get g(){return this===o},[typeof this]:1};console.log(o.m(),o.g,o.undefined);(function(){console.log(typeof this)})();function f(a=()=>this){return a()}console.log(f.call(3))',
        'b.mjs': 'export const q=1;console.log(this===undefined);export default this',
      },
      {
        'input.mjs':
          'import h from "./b.mjs";console.log(h({a:1}).default.a,h(Object.assign({a:1},{__esModule:true})).a)',
        'b.mjs':
          'var __importDefault=(this&&this.__importDefault)||function(mod){return (mod&&mod.__esModule)?mod:{default:mod}};export default __importDefault',
      },
      {
        'input.cjs': 'const h=require("./b.cjs");console.log(h.q({a:1}).default.a)',
        'b.cjs':
          '"use strict";var __importDefault=(this&&this.__importDefault)||function(mod){return (mod&&mod.__esModule)?mod:{default:mod}};Object.defineProperty(exports,"__esModule",{value:true});exports.q=__importDefault',
      },
      {
        'input.mjs':
          'const a=async()=>{await 0;console.log(this)};a();console.log(`${this}`,this??1,void this,!this)',
      },
      {
        'input.cjs': 'require("./b.cjs");console.log(JSON.stringify(require("./b.cjs")))',
        'b.cjs':
          'const f=async()=>{await 0;this.y=2};f();this.x=[...arguments].length;const g=()=>arguments[2].exports===this;this.z=g();{let k=3;this.k=()=>k+arguments.length;this.kk=this.k()}',
      },
      {
        'input.mjs': 'import x from "./b.js";console.log(x.root===undefined,typeof x)',
        'b.js': '(function(root){root.v=1})(this);var q=5',
      },
      {
        'input.mjs': 'const b=await import("./b.js");console.log(JSON.stringify(b.default))',
        'b.js': 'this.v=1',
      },
      {
        'input.mjs': 'const b=await import("./b.js");console.log(JSON.stringify(b.default))',
        'b.js': 'this.v=1;if(this.v)return;this.v=2',
      },
      {
        'input.cjs':
          'exports=module.exports={a:1};console.log(this===exports,Object.keys(this).length)',
      },
      {
        'input.mjs': 'import b from "./b.cjs";console.log(JSON.stringify(b))',
        'b.cjs': 'exports=module.exports={a:1};this.lost=1;exports.b=Object.keys(this)',
      },
      { 'input.cjs': 'console.log(eval("this===exports"),eval("typeof module"))' },
      {
        'input.mjs': 'import b from "./b.cjs";console.log(JSON.stringify(b))',
        'b.cjs': 'var arguments;exports.n=arguments.length',
      },
    ],
  },
  'this at the top of an ES module that becomes a script': {
    modes: [[], ['--minify'], ['--target=es5'], ['--format=cjs']],
    files: [{ 'input.mjs': 'export {};console.log(this, (() => this)(), typeof this);\n' }],
  },
  'exports copied or forwarded from CommonJS': {
    modes: [[], ['--minify'], ['--target=es5'], ['--format=cjs']],
    files: [
      {
        'index.js':
          "import num from './re-num.js';import str from './re-str.js';import nil from './re-nil.js';console.log(num,str,nil);",
        're-num.js': "import n from './num.cjs'; export default n;",
        're-str.js': "import s from './str.cjs'; export default s;",
        're-nil.js': "import n from './nil.cjs'; export default n;",
        'num.cjs': 'module.exports = 42;',
        'str.cjs': 'module.exports = "hello";',
        'nil.cjs': 'module.exports = null;',
        'package.json': '{"type":"module"}',
      },
      {
        'index.js': "import a from './a.js';import b from './b.js';console.log(a === b);",
        'a.js': "import x from './shared.cjs'; export default x;",
        'b.js': "import x from './shared.cjs'; export default x;",
        'shared.cjs': 'module.exports = { id: 1 };',
        'package.json': '{"type":"module"}',
      },
      {
        'index.js': 'import myFn from "./reexport.js";\nconsole.log(typeof myFn + ":" + myFn());',
        'reexport.js': 'import { helper } from "./cjs-lib.cjs";\nexport default helper;',
        'cjs-lib.cjs': 'exports.helper=function() { return "ok"; };',
        'package.json': '{"type":"module"}',
      },
      {
        'index.js':
          "import d from './mid.js';import {inc,c} from './src.js';inc();console.log(d,c);",
        'mid.js': "import {c} from './src.js';export default c;",
        'src.js': 'export let c=1;export function inc(){c++}',
        'package.json': '{"type":"module"}',
      },
      {
        'index.js': "import d,{z} from './mid.js';console.log(d.id,z);export {d};",
        'mid.js': "import s from './s.cjs';export default s;export const z=s.id+1;",
        's.cjs': 'module.exports={id:1}',
        'package.json': '{"type":"module"}',
      },
      {
        'index.js':
          "import * as m from './mid.js';console.log(m.default.id,Object.keys(m).join());",
        'mid.js': "import s from './s.cjs';export default s;",
        's.cjs': 'module.exports={id:1}',
        'package.json': '{"type":"module"}',
      },
      {
        'index.js':
          "export {default as q} from './mid.js';import {q as r} from './b.js';console.log(r.id);",
        'b.js': "export {default as q} from './mid.js'",
        'mid.js': "import s from './s.cjs';export default s;",
        's.cjs': 'module.exports={id:1}',
        'package.json': '{"type":"module"}',
      },
      {
        'index.js': "import {go} from './r.cjs';console.log(go());",
        'r.cjs': "exports.go=()=>{const m=require('./mid.js');return m.default.id+m.k}",
        'mid.js':
          "import s,{id as k} from './s.cjs';import t from './mid2.js';export default s;export {k};",
        'mid2.js': "import s from './s.cjs';export default s;",
        's.cjs': 'exports.id=1',
        'package.json': '{"type":"module"}',
      },
      {
        'index.js': "import {go} from './r.cjs';console.log(go());",
        'r.cjs':
          "exports.go=()=>{const m=require('./mid.js');return [m.k,m.d.id,m['x-y'],m.ns.id].join()}",
        'mid.js':
          "import d,{id as k,'x-y' as z} from './s.cjs';import * as ns from './s.cjs';export {k,d,z as 'x-y',ns};",
        's.cjs': "exports.id=1;exports['x-y']=4",
        'package.json': '{"type":"module"}',
      },
      {
        'index.js': "import d,{v,inc} from './mid.js';inc();console.log(d,v);",
        'mid.js': "import {c,inc} from './src.js';export default c;export {c as v,inc};",
        'src.js': 'let c=1;export {c};export function inc(){c++}',
        'package.json': '{"type":"module"}',
      },
      {
        'index.js': "import d from './mid.js';import {b} from './src.js';console.log(d(),b);",
        'mid.js': "import {f} from './src.js';export default f;",
        'src.js': 'export function f(){return 1}export const b=2;',
        'package.json': '{"type":"module"}',
      },
    ],
  },
  'helper and wrapper names next to direct eval': {
    modes: [['--format=esm'], ['--format=esm', '--minify'], ['--format=esm', '--target=es2017']],
    files: [
      {
        'e.mjs':
          "async function load(){const __toESM='s';console.log(__toESM);const m=await import('./d.cjs');return m.default.value}console.log(await load());",
        'd.cjs': 'module.exports={value:13}',
      },
      {
        'e.mjs':
          "async function load(){const __toESM='source';eval('console.log(__toESM)');const m=await import('./d.cjs');return m.default.value}console.log(await load());",
        'd.cjs': 'module.exports={value:13}',
      },
      {
        'e.mjs':
          "async function load(q){let v0=0,v1=1,v2=2,v3=3,v4=4,v5=5,v6=6,v7=7,v8=8,v9=9,v10=10,v11=11,v12=12,v13=13,v14=14,v15=15,v16=16,v17=17,v18=18,v19=19,v20=20,v21=21,v22=22,v23=23,v24=24,v25=25,v26=26,v27=27,v28=28,v29=29,v30=30,v31=31,v32=32,v33=33,v34=34,v35=35,v36=36,v37=37,v38=38,v39=39,v40=40,v41=41,v42=42,v43=43,v44=44,v45=45,v46=46,v47=47,v48=48,v49=49,v50=50,v51=51,v52=52,v53=53,v54=54,v55=55,v56=56,v57=57,v58=58,v59=59,v60=60,v61=61,v62=62,v63=63,v64=64,v65=65,v66=66,v67=67,v68=68,v69=69,v70=70,v71=71,v72=72,v73=73,v74=74,v75=75,v76=76,v77=77,v78=78,v79=79;const m=await import('./d.cjs');v1+=q;return [m.default.value,v0,v1,v79,v0+v1+v2+v3+v4+v5+v6+v7+v8+v9+v10+v11+v12+v13+v14+v15+v16+v17+v18+v19+v20+v21+v22+v23+v24+v25+v26+v27+v28+v29+v30+v31+v32+v33+v34+v35+v36+v37+v38+v39+v40+v41+v42+v43+v44+v45+v46+v47+v48+v49+v50+v51+v52+v53+v54+v55+v56+v57+v58+v59+v60+v61+v62+v63+v64+v65+v66+v67+v68+v69+v70+v71+v72+v73+v74+v75+v76+v77+v78+v79].join()}console.log(await load(2));",
        'd.cjs': 'module.exports={value:13}',
      },
      {
        'e.mjs':
          "async function load(q){const $tE='source';eval('console.log($tE)');const m=await import('./d.cjs');return m.default.value}console.log(await load(2));",
        'd.cjs': 'module.exports={value:13}',
      },
      {
        'e.mjs':
          "function f(require_d,exports_w,init_w){eval('0');return import('./d.cjs').then(m=>[m.default.value,require_d])}console.log(await f(1));import('./w.mjs').then(w=>console.log(w.x));",
        'd.cjs': "module.exports={value:13};exports.w=()=>require('./w.mjs')",
        'w.mjs': 'export const x=4',
      },
      {
        'e.mjs':
          "function f(require_d,exports_w,init_w){return import('./d.cjs').then(m=>[m.default.value,require_d,exports_w])}console.log(await f(1,2));const g=init_w=>import('./w.mjs').then(w=>console.log(w.x,init_w));g(3)",
        'd.cjs': "module.exports={value:13};exports.w=()=>require('./w.mjs')",
        'w.mjs': 'export const x=4',
      },
      {
        'e.mjs':
          "const $tE='top';async function load(){const __toESM='s';eval('console.log(__toESM,$tE)');const m=await import('./d.cjs');return m.default.value}console.log(await load());import * as ns from './d.cjs';console.log(ns.default.value)",
        'd.cjs': 'module.exports={value:13}',
      },
    ],
  },
  'Node Buffer capability checks': {
    modes: [[], ['--minify'], ['--target=es5'], ['--format=cjs', '--minify']],
    files: [
      {
        'e.cjs': "const m=require('./l.cjs');console.log(m.r);",
        'l.cjs':
          'var b=require("buffer");var B=b.Buffer;function al(){}var al=B;var s=al.allocUnsafe;al.allocUnsafe=undefined;if(B.from && B.alloc && B.allocUnsafe && B.allocUnsafeSlow)exports.r="native";else exports.r="fb";al.allocUnsafe=s;',
      },
      {
        'e.cjs': "const m=require('./l.cjs');console.log(m.r);",
        'l.cjs':
          'var b=require("buffer");var B=b.Buffer;var al=B;var s=al.allocUnsafe;al.allocUnsafe=undefined;if(B.from && B.alloc && B.allocUnsafe && B.allocUnsafeSlow)exports.r="native";else exports.r="fb";al.allocUnsafe=s;',
      },
      {
        'e.cjs': "const m=require('./l.cjs');console.log(m.r,m.x===undefined);",
        'l.cjs':
          'var b=require("buffer");var B=b.Buffer;function cp(a,c){for(var k in a)c[k]=a[k]}if(B.from && B.alloc && B.allocUnsafe && B.allocUnsafeSlow){exports.r="native"}else{cp(b,exports);exports.r=SB}function SB(){}cp(B,SB);exports.y=1;',
      },
      {
        'e.cjs': "const m=require('./l.cjs');console.log(m.r,typeof m.S.from);",
        'l.cjs':
          'var b=require("buffer");var B=b.Buffer;function cp(a,c){for(var k in a)c[k]=a[k]}if(B.from && B.alloc && B.allocUnsafe && B.allocUnsafeSlow){exports.r="native"}else{cp(b,exports);exports.r=SB}function SB(){}cp(B,SB);exports.S=SB;',
      },
      {
        'e.cjs': "const m=require('./l.cjs');console.log(m.r);",
        'l.cjs':
          'var b=require("buffer");var B=b.Buffer;var log=[];function cp(a,c){for(var k in a)c[k]=a[k];log.push(1)}if(B.from && B.alloc && B.allocUnsafe && B.allocUnsafeSlow){exports.r=log}else{exports.r=SB}function SB(){}cp(B,SB);',
      },
      {
        'e.cjs': "const m=require('./l.cjs');console.log(m.f(),m.g());",
        'l.cjs':
          'var b=require("buffer");var B=b.Buffer;exports.f=function(){if(B.from && B.alloc && B.allocUnsafe && B.allocUnsafeSlow)var p=1;else{var q=2}return [p,q].join()};exports.g=function(){var s=B.allocUnsafe;B.allocUnsafe=undefined;try{return exports.f()}finally{B.allocUnsafe=s}};',
      },
      {
        'e.cjs': "const m=require('./l.cjs');console.log(m.n===require('buffer'),m.w);",
        'l.cjs':
          'var b=require("buffer");var B=b.Buffer;var n2=b,c2=B;if(B.from && B.alloc && B.allocUnsafe && B.allocUnsafeSlow)var n=n2;else var w=1;if(B.from && B.alloc && B.allocUnsafe && B.allocUnsafeSlow){var z=c2}else{var u=function(){}}module.exports={n:n,w:[w,u,typeof z].join()};',
      },
    ],
  },
};

/** Values that a module assigns again, read through CommonJS files that keep the module layout. */
const preserved: Files[] = [
  {
    'entry.mjs':
      "import K,{late,update,obj} from './shared.mjs';import * as ns from './shared.mjs';console.log(late);update();console.log(late,ns.late,typeof K,obj.n);",
    'provider.cjs': 'module.exports={seed:42};',
    'shared.mjs':
      "import p from './provider.cjs';export let late=0;await 0;late=p.seed;export function update(){late++}export default class K{};export const obj={n:1};",
  },
  {
    'entry.mjs':
      "import K,{late,update,obj} from './shared.mjs';import * as ns from './shared.mjs';console.log(late);update();console.log(late,ns.late,typeof K,obj.n);",
    'provider.cjs': 'module.exports={seed:42};',
    'shared.mjs':
      "import p from './provider.cjs';export let late=0;late=p.seed;export function update(){late++}export default class K{};export const obj={n:1};",
  },
  {
    'entry.mjs':
      "import c from './c.cjs';import {late,update,obj} from './shared.mjs';console.log(late);update();console.log(late,c.late,obj.n);",
    'c.cjs': "module.exports=require('./shared.mjs');",
    'shared.mjs': 'export let late=1;export function update(){late++}export const obj={n:1};',
  },
  {
    'entry.mjs':
      "import c from './c.cjs';import {late,update,obj,f,setf} from './shared.mjs';console.log(late,f(),f.name);update();setf();console.log(late,c.late,obj.n,f());",
    'c.cjs': "module.exports=require('./shared.mjs');",
    'shared.mjs':
      'export let late=1;export function update(){late++;[late]=[late]}export let obj={n:1};export let f=()=>1;export function setf(){f=()=>2}',
  },
  {
    'entry.mjs':
      "import K,{late,update,obj,sh} from './mid.mjs';console.log(late);update();console.log(late,sh.late,typeof K,obj.n);",
    'provider.cjs': 'module.exports={seed:42};',
    'shared.mjs':
      "import p from './provider.cjs';export let late=0;await 0;late=p.seed;export function update(){late++}export default class K{};export const obj={n:1};",
    'mid.mjs':
      "export {late,update,obj} from './shared.mjs';export {default} from './shared.mjs';export * as sh from './shared.mjs';",
  },
  {
    'entry.mjs':
      "import K,{late,update,obj} from './shared.mjs';import * as ns from './shared.mjs';console.log(late);update();console.log(late,ns.late,typeof K,obj.n);",
    'provider.cjs': 'module.exports={seed:42};',
    'shared.mjs':
      'let q=1;await 0;q=2;function up(){q++}export {q as late,up as update,q as default};export const obj={n:1}',
  },
  {
    'entry.mjs':
      "import c from './c.cjs';import * as ns from './shared.mjs';import {late} from './shared.mjs';const all=ns;function f(late2,exports_shared){return ns.late+late}console.log(ns.late,all.late,f());ns.update();console.log(ns.late,all.late,c.late,f(),Object.keys(all).join());",
    'c.cjs': "module.exports=require('./shared.mjs');",
    'shared.mjs': 'export let late=1;export function update(){late++}export const obj={n:1};',
  },
  {
    'entry.mjs':
      "import c from './c.cjs';import * as ns from './shared.mjs';import {late} from './shared.mjs';const all=ns;function f(late2,exports_shared){return ns.late+late}console.log(ns.late,all.late,f());ns.update();console.log(ns.late,all.late,c.late,f(),Object.keys(all).join());",
    'c.cjs': 'module.exports={late:2}',
    'shared.mjs':
      'export let late=1;await 0;export function update(){late++}export const obj={n:1};',
  },
  {
    'entry.mjs':
      "import {v,up} from './a.mjs';import {v as w,up as u2} from './b.mjs';import * as B from './b.mjs';up();u2();u2();console.log(v,w,B.v);",
    'a.mjs': 'await 0;export let v=1;export const up=()=>{v++}',
    'b.mjs': 'await 0;export let v=10;export const up=()=>{v++}',
  },
  {
    'entry.mjs':
      "import c from './c.cjs';import d,{f,g,swap,'odd name' as o} from './shared.mjs';import * as ns from './shared.mjs';swap();console.log(f()===undefined,g(),o(),d(),ns['odd name'](),c.g===g);",
    'c.cjs': "module.exports=require('./shared.mjs');",
    'shared.mjs':
      "export let f=function(){return this};export let g=function(){return 1};export const swap=()=>{g=function(){return this===undefined?2:3}};export default function d(){return 7}export {d as 'odd name'}",
  },
];

/** `DROP1`, `DROP2`… are exports nothing reads. */
const shaken: Files[] = [
  {
    'e.mjs': "import {used,w} from './lib.mjs';\nconsole.log(used);\n",
    'lib.mjs': 'const plain={a:1};\nexport const w=plain.DROP1;\nexport const used=1;\n',
  },
  {
    'e.mjs': "import {used,w} from './lib.mjs';\nconsole.log(used);\n",
    'lib.mjs':
      'const o={get p(){return 1}};\nconst plain={a:1};\nexport const w=plain.DROP1;\nexport const used=1;\n',
  },
  {
    'e.mjs': "import {used} from './lib.mjs';\nconsole.log(used);\n",
    'lib.mjs': "const DROP2='x'.length;const k=DROP2+1;\nexport const w=k;\nexport const used=1;\n",
  },
  {
    'e.mjs': "import {used} from './lib.mjs';\nconsole.log(used());\n",
    'lib.mjs': "export const w=(a)=>{return 'DROP1'+a};\nexport const used=()=>1;\n",
  },
  {
    'e.mjs': "import {w} from './lib.mjs';\nconsole.log('m');\n",
    'lib.mjs':
      'export const o={get p(){return 1}};\nconst plain={a:1};\nexport const w=plain.DROP1;\n',
  },
  {
    'e.mjs': "import {w} from './lib.mjs';\nconsole.log('m');\n",
    'lib.mjs': 'const plain={a:1};\nexport const w=plain.DROP1;\n',
  },
  {
    'e.mjs': "import {w} from './lib.mjs';\nconsole.log('m');\n",
    'lib.mjs':
      'const plain={get a(){return 1}};\nexport const w=plain.a;\nexport const v={DROP1:1}\n',
  },
  {
    'e.mjs': "import {used} from './lib.mjs';\nconsole.log(used());\n",
    'lib.mjs': 'export default {DROP1:1};\nexport const used=()=>1;\n',
  },
  {
    'e.mjs': "import {a,b} from './lib.mjs';\na();a();console.log(b());\n",
    'lib.mjs':
      'let n=0;\nexport const a=()=>++n;\nexport const b=()=>n;\nexport const DROP1=()=>n;\n',
  },
  {
    'e.mjs': "import {used} from './lib.mjs';\nconsole.log(used());\n",
    'lib.mjs': "import {z} from './z.mjs';\nexport const used=()=>z;\nexport const DROP1=z;\n",
    'z.mjs': 'export const z=4;export const DROP2=5;\n',
  },
  {
    'e.mjs': "import * as ns from './lib.mjs';\nexport const go=1;\nconsole.log(ns.late);\n",
    'lib.mjs': "import {go} from './e.mjs';\nexport let DROP2=1;\nexport const late=3;\n",
  },
  {
    'e.mjs': "import {c,inc} from './lib.mjs';\ninc();console.log(c);\n",
    'lib.mjs': 'export let c=0;export function inc(){c++}export const DROP1=1;\n',
  },
  {
    'e.mjs': "import {used} from './lib.mjs';\nconsole.log(used());\n",
    'lib.mjs':
      "export let a=()=>1;const b=a;a=()=>3;a.k='x';b.z=1;\nexport const used=()=>[b.z,a.k].join();\n",
  },
  {
    'e.mjs': "import {used} from './lib.mjs';\nconsole.log(used());\n",
    'lib.mjs': 'const base={};export const alias=base;alias.k=1;export const used=()=>base.k;\n',
  },
];

/** Statements that only exist in the type system, next to a guarded import: extension, source, output. */
const typed: [string, string, string][] = [
  [
    'ts',
    "import d from './d';class A{m(a:number):void;m(a:string):void;m(a:any){console.log(a)}}new A().m(d as any)",
    '5\n',
  ],
  [
    'ts',
    "import d from './d';abstract class A{abstract q():void;abstract z:number;k(){return 1}}class B extends A{q(){}z=2}console.log(d,new B().k(),new B().z)",
    '5 1 2\n',
  ],
  [
    'ts',
    "import d from './d';class A{declare x:number;[k:string]:any;constructor();constructor(a?:any){console.log(a)}}console.log(d,'x' in new A(d as any))",
    '5\n5 false\n',
  ],
  [
    'ts',
    "import d from './d';function g(){type Q=number;interface R{};function h(a:number):void;function h(a:any){return a}return h(1)}console.log(d,g())",
    '5 1\n',
  ],
  [
    'js',
    "/** @flow */\nimport d from './d';class A{+x:number;static +y:string;m<T>(a:T):T{return a}}console.log(d,'x' in new A(),new A().m(1))",
    '5 false 1\n',
  ],
  [
    'js',
    "/** @flow */\nimport d from './d';function g(){type Q=number;opaque type R=number;return 1}console.log(d,g())",
    '5 1\n',
  ],
  [
    'js',
    "/** @flow */\nimport d from './d';class A{declare x:number;}console.log(d,'x' in new A())",
    '5 false\n',
  ],
  [
    'ts',
    "import d from './d';class A{constructor(readonly a:number){}}console.log(d,new A(3).a)",
    '5 3\n',
  ],
  ['ts', "import d from './d';export default interface Foo{};console.log(d)", '5\n'],
  [
    'ts',
    "import d from './d';function f(this:any,a:number){return a}console.log(d,f.length)",
    '5 1\n',
  ],
  [
    'js',
    "/** @flow */\nimport d from './d';function f(this:any,a:number){return a}console.log(d,f.length)",
    '5 1\n',
  ],
  [
    'ts',
    "import d from './d';if(d)type X=number;for(const q of [1]){type Y=number;console.log(q)}label:{interface W{}}",
    '1\n',
  ],
  ['ts', "class A{declare x:number}console.log('x' in new A())", 'false\n'],
  [
    'ts',
    "class A{static declare y:number;declare x:number;q=1}console.log('x' in new A(),'y' in A,new A().q)",
    'false false 1\n',
  ],
  [
    'js',
    "/** @flow */\nclass A{+x:number;-y:string}console.log('x' in new A(),'y' in new A())",
    'false false\n',
  ],
  ['js', "/** @flow */\nclass A{declare x:number}console.log('x' in new A())", 'false\n'],
  ['js', "/** @flow */\nclass A{x:number}console.log('x' in new A())", 'true\n'],
  ['ts', "class A{x:number}console.log('x' in new A())", 'true\n'],
  [
    'ts',
    'class B{constructor(){this.x=5}}class A extends B{declare x:number}console.log(new A().x)',
    '5\n',
  ],
  [
    'ts',
    "const A=class{declare x:number;static declare z:number;y=2};console.log('x' in new A(),'z' in A,new A().y)",
    'false false 2\n',
  ],
  [
    'ts',
    "abstract class A{abstract x:number;abstract get g():number;abstract accessor q:number;y=1}class B extends A{x=1;get g(){return 2}q=3};console.log('x' in A.prototype,new B().x)",
    'false 1\n',
  ],
  [
    'ts',
    "import d from './d';var x:number=1;function f(a:string,b?:number):void{console.log(a,b)}f('q');console.log(d,x as any,x!,<any>x)",
    'q undefined\n5 1 1 1\n',
  ],
  [
    'ts',
    "import d from './d';declare function g():void;declare var z:number;interface I{a:number}\nexport interface J{}\nabstract class Q{};console.log(d)",
    '5\n',
  ],
  [
    'ts',
    "import d from './d';import type {T} from './t';import {type U} from './t';export type {T};function f<T>(a:T){return a}console.log(d,f<number>(1),d satisfies any)",
    '5 1 5\n',
  ],
  [
    'ts',
    "import d from './d';function o(a:number):void;function o(a:string):void;function o(a:any){console.log(a)}o(d as any)",
    '5\n',
  ],
  ['ts', "import {T} from './t';import d from './d';var q:T;console.log(d)", '5\n'],
  [
    'js',
    "/** @flow */\nimport d from './d';var x:number=1;function f(a:string,b?:number):void{console.log(a,b)}f('q');console.log(d,(x:any),x as any)",
    'q undefined\n5 1 1\n',
  ],
  [
    'js',
    "/** @flow */\nimport d from './d';declare function g():void;declare var z:number;declare type W=number;declare class K{}\nexport interface J{}\nconsole.log(d)",
    '5\n',
  ],
  [
    'js',
    "/** @flow */\nimport d from './d';import type {T} from './t';import {type U} from './t';export type {T};function f<T>(a:T):T{return a}console.log(d,f<number>(1))",
    '5 1\n',
  ],
  [
    'js',
    "/** @flow */\nimport d from './d';import typeof D from './d';function p(x:mixed):boolean%checks{return !!x}console.log(d,p(1))",
    '5 true\n',
  ],
  [
    'js',
    "/** @flow */\nimport d from './d';declare export function f():void;\nopaque type O=string;export opaque type P:string=string;console.log(d)",
    '5\n',
  ],
];

const dropped: [string, string][] = [
  ['DEV:{var q=1;console.log("x")}console.log(q)', 'undefined\n'],
  [
    'function f(){DEV:{for(var i of [1]);var {a,b}={}}return [i,a,b]}console.log(f())',
    '[ undefined, undefined, undefined ]\n',
  ],
  ['if(1)DEV:var q=1;console.log(q)', 'undefined\n'],
  ['DEV:{var q=1}var q;console.log(q)', 'undefined\n'],
  ['DEV:{var q=1}console.log(1)', '1\n'],
  ['function f(q){DEV:{var q=1}return q}console.log(f(4))', '4\n'],
  ['DEV:{function g(){}}console.log(typeof g)', 'undefined\n'],
  ['function f(){DEV:{var q=1}return eval("typeof q")}console.log(f())', 'undefined\n'],
  ['const f=()=>{DEV:for(;;){var z=1;break DEV}return z};console.log(f())', 'undefined\n'],
  ['var r=[];for(const x of [1])DEV:{var y=x}r.push(y);console.log(r)', '[ undefined ]\n'],
];

describe('module graphs behave as they do in Node', () => {
  const cleanups: (() => Promise<void>)[] = [];
  const fixture = async (files: Files) => {
    const { dir, cleanup } = await createFixture(files);
    cleanups.push(cleanup);
    return dir;
  };
  afterAll(async () => {
    for (const cleanup of cleanups) await cleanup();
  });

  for (const [group, { modes, files }] of Object.entries(graphs)) {
    test(
      group,
      async () => {
        const failures: string[] = [];
        await Promise.all(
          files.map(async (graph) => {
            const dir = await fixture(graph);
            const entry = Object.keys(graph)[0];
            const expected = await run('node', [entry], dir);
            for (const [i, mode] of modes.entries()) {
              const output = `output${i}.${mode.includes('--format=esm') ? 'mjs' : 'cjs'}`;
              const args = ['--bundle', entry, '--platform=node', ...mode, '-o', output];
              const build = await run(
                ZNTC_BIN,
                mode.some((arg) => arg.startsWith('--format')) ? args : [...args, '--format=iife'],
                dir,
              );
              const actual = await run('node', [output], dir);
              if (actual !== expected)
                failures.push(
                  `${mode.join(' ')}\n${JSON.stringify(graph)}\nexpected ${expected}\nactual ${actual}\n${build}`,
                );
            }
          }),
        );
        expect(failures).toEqual([]);
      },
      { timeout: 120_000 },
    );
  }

  test(
    'reassigned exports stay live in preserved CommonJS modules',
    async () => {
      for (const files of preserved) {
        const dir = await fixture(files);
        const expected = await run('node', ['entry.mjs'], dir);
        const build = await run(
          ZNTC_BIN,
          [
            '--bundle',
            'entry.mjs',
            '--preserve-modules',
            '--platform=node',
            '--format=cjs',
            '--outdir',
            'out',
          ],
          dir,
        );
        const actual = await run('node', [join('out', 'entry.js')], dir);
        expect(actual, `${JSON.stringify(files)}\n${build}`).toBe(expected);
      }
    },
    { timeout: 120_000 },
  );

  for (const target of ['es5', 'es2020']) {
    test(
      `unused exports disappear --target=${target}`,
      async () => {
        for (const files of shaken) {
          const entry = Object.keys(files)[0];
          const dir = await fixture(files);
          const expected = await run('node', [entry], dir);
          const build = await run(
            ZNTC_BIN,
            ['--bundle', entry, '--format=iife', `--target=${target}`, '-o', 'out.cjs'],
            dir,
          );
          expect(await run('node', ['out.cjs'], dir), `${JSON.stringify(files)}\n${build}`).toBe(
            expected,
          );
          expect(await readFile(join(dir, 'out.cjs'), 'utf8')).not.toMatch(/DROP\d/);
        }
      },
      { timeout: 120_000 },
    );
  }

  for (const mode of [
    ['--target=es5'],
    ['--target=es2015'],
    ['--platform=react-native', '--minify'],
  ]) {
    test(
      `type-only statements leave nothing behind ${mode.join(' ')}`,
      async () => {
        for (const [extension, source, expected] of typed) {
          const entry = `entry.${extension}`;
          const dir = await fixture({
            'd.js': '/** @flow */\nexport default 5;\n',
            't.ts': 'export type T=number;export type U=string;export var v=1',
            [entry]: source,
          });
          const build = await run(
            ZNTC_BIN,
            ['--bundle', entry, '--flow', ...mode, '--format=cjs', '-o', 'out.cjs'],
            dir,
          );
          expect(await run('node', ['out.cjs'], dir), `${source}\n${build}`).toBe(expected);
        }
      },
      { timeout: 120_000 },
    );
  }

  test(
    '--drop-labels keeps the `var` names other code reads',
    async () => {
      for (const [source, expected] of dropped) {
        for (const mode of [[], ['--minify'], ['--target=es5'], ['--bundle']]) {
          const dir = await fixture({ 'entry.cjs': source });
          const build = await run(
            ZNTC_BIN,
            ['entry.cjs', '--drop-labels=DEV', ...mode, '-o', 'out.cjs'],
            dir,
          );
          expect(await run('node', ['out.cjs'], dir), `${mode.join(' ')} ${source}\n${build}`).toBe(
            expected,
          );
        }
      }
    },
    { timeout: 120_000 },
  );

  test('a bundle warns when direct eval cannot read a renamed variable', async () => {
    const warnings = async (other: string) => {
      const dir = await fixture({
        'entry.mjs': "import {g} from './a.mjs';import {h} from './b.mjs';console.log(g(),h());",
        'a.mjs': "const v=1;export function g(){return eval('v')}",
        'b.mjs': other,
        'w.mjs': 'export const w=3;',
      });
      const args = [ZNTC_BIN, '--bundle', 'entry.mjs', '-o', 'out.mjs'];
      return Bun.spawnSync(args, { cwd: dir }).stderr.toString();
    };
    expect(await warnings("const v=2;export function h(){return eval('v')}")).toContain('ZNTC0108');
    // Without eval here, this module's variable is the one that gets a new name.
    expect(await warnings('const v=2;export function h(){return v}')).not.toContain('ZNTC0108');
    // An import has no variable of its own in a bundle.
    expect(
      await warnings("import {w} from './w.mjs';export function h(){return eval('w')}"),
    ).toContain('ZNTC0108');
    expect(
      await warnings("import {w} from './w.mjs';export function h(){return w+eval('1')+'w'}"),
    ).not.toContain('ZNTC0108');
  });

  test(
    'React Native reads undefined from a module that is still loading',
    async () => {
      const graphs: [Files, string][] = [
        [
          {
            'e.js':
              "const m=require('./fetch.js');console.log(early,m.fetch,m.Late(),m.default);\n",
            'fetch.js':
              "require('./lazy.js');\nexport const fetch=globalThis.lazy;\nexport const other=2;\nexport class K{}\nexport const Late=()=>other;\nexport default 3;\n",
            'lazy.js':
              "Object.defineProperty(globalThis,'lazy',{get(){const m=require('./fetch.js');globalThis.early=[m.fetch,m.other,m.K,m.default].map(String).join();return 'native'}});\n",
          },
          'undefined,undefined,undefined,undefined native 2 3\n',
        ],
        [
          {
            'e.js': "require('./a.js');\n",
            'a.js':
              "import {later} from './b.js';const use=later;export const a='a';console.log(use());\n",
            'b.js':
              "import {a} from './a.js';const early=[a,typeof a,{a}.a].join();export const later=()=>a+early;\n",
          },
          'a,undefined,\n',
        ],
      ];
      for (const [files, expected] of graphs) {
        for (const mode of [[], ['--minify'], ['--dev']]) {
          const dir = await fixture(files);
          const build = await run(
            ZNTC_BIN,
            ['--bundle', 'e.js', '--platform=react-native', ...mode, '-o', 'out.cjs'],
            dir,
          );
          expect(await run('node', ['out.cjs'], dir), `${mode.join(' ')}\n${build}`).toBe(expected);
        }
      }
    },
    { timeout: 120_000 },
  );

  test('a file imported through a symbolic link is bundled', async () => {
    const dir = await fixture({
      'entry.mjs': "import { value } from './linked.mjs';\nconsole.log(value);\n",
      'real/value.mjs': 'export const value = 5;\n',
    });
    await symlink(join('real', 'value.mjs'), join(dir, 'linked.mjs'));
    const build = await run(
      ZNTC_BIN,
      ['--bundle', 'entry.mjs', '--format=iife', '-o', 'out.cjs'],
      dir,
    );
    expect(await run('node', ['out.cjs'], dir), build).toBe('5\n');
  });
});
