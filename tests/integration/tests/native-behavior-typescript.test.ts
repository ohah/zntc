import { afterAll, describe, expect, test } from 'bun:test';
import { execFile } from 'node:child_process';
import { writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { createFixture, ZNTC_BIN } from './helpers';

// TypeScript programs with the output they print after `tsc`. Where `tsc` itself strays from
// the language (a decorated class in a loop or in `{ A }`), the value is the one Node gives the
// same class without decorators.
const modes = [
  ['--target=es2022'],
  ['--target=es2017'],
  ['--target=es5'],
  ['--target=es5', '--bundle', '--minify'],
];

// The one group built without `--experimental-decorators`.
const standardDecorators = 'standard class decorators that name their class';

const programs: Record<string, [source: string, expected: string][]> = {
  'names shared by types, values and keywords': [
    [
      'namespace A{export interface I{v:number}export type N=number}class A{v:A.N=1}const a:A.I=new A();console.log(a.v)',
      '1',
    ],
    ['namespace A.B{export type T=1}enum A{x=4}console.log(A.x)', '4'],
    [
      'namespace N{export type T=1;export namespace M{export interface I{}}}import T=N.T;import I=N.M.I;const x:T=1;const y:I={};console.log(x,typeof y)',
      '1 object',
    ],
    ['namespace N{export const v={a:2}}import A=N.v;import a=A.a;console.log(a)', '2'],
    ['import type {A} from "./missing";function A(){return 1}const b:A=A();console.log(b)', '1'],
    ['import {type A} from "./missing";class A{x=2}console.log(new A().x)', '2'],
    ['import type A=require("./missing");let A=3;console.log(A)', '3'],
    [
      'class C{async:number=1;static:string="s";get?:number;set!:number;static static:number=2;static async<T>(v:T){return v}}const c=new C();console.log(c.async,c.static,C.static,C.async(5))',
      '1 s 2 5',
    ],
    [
      'class C{constructor(public readonly:number,private readonly async=2){}sum(){return this.readonly+this.async}}console.log(new C(1).sum())',
      '3',
    ],
    [
      'class C{static bare:number;static set:number=1}const D=class{static bare:number};console.log("bare" in C,C.set,"bare" in D)',
      'false 1 false',
    ],
    [
      'const t:boolean=true;const f=t?(1):(x:number)=>x;const g=t?(x:number):number=>x+1:0;const h=t?[(x:number):number=>x*2]:[];console.log(f,(g as any)(1),h[0](3))',
      '1 2 6',
    ],
    ['type async=number;type of<T>=T;const a:async=1,b:of<string>="b";console.log(a,b)', '1 b'],
  ],
  'class heritage runs before computed keys': [
    [
      'const l:any[]=[];const h=(v?:any)=>(l.push("h"),v||Object),k=(n="m")=>(l.push("k"+n),n);const O={get P(){l.push("P");return class{x=1}}};let q=1;class A extends h(){[k()]=1}console.log(l+"",new A().m)',
      'h,km 1',
    ],
    [
      'const l:any[]=[];const h=(v?:any)=>(l.push("h"),v||Object),k=(n="m")=>(l.push("k"+n),n);const O={get P(){l.push("P");return class{x=1}}};let q=1;class A extends O.P{[k()]=1;static [k("s")]=2;[k("f")](){return super.x}}console.log(l+"",new A().m,A.s,new A().x)',
      'P,km,ks,kf 1 2 1',
    ],
    [
      'const l:any[]=[];const h=(v?:any)=>(l.push("h"),v||Object),k=(n="m")=>(l.push("k"+n),n);const O={get P(){l.push("P");return class{x=1}}};let q=1;class A extends (class{y=2}){[k()]=1}console.log(l+"",new A().m,new A().y,Object.getPrototypeOf(A).name==="")',
      'km 1 2 true',
    ],
    [
      'const l:any[]=[];const h=(v?:any)=>(l.push("h"),v||Object),k=(n="m")=>(l.push("k"+n),n);const O={get P(){l.push("P");return class{x=1}}};let q=1;const A=class extends h(class{z(){return 5}}){[k()]=super.z();static [k("s")]=super.name};console.log(l+"",new A().m,typeof A.s,A.name)',
      'h,km,ks 5 string A',
    ],
    [
      'const l:any[]=[];const h=(v?:any)=>(l.push("h"),v||Object),k=(n="m")=>(l.push("k"+n),n);const O={get P(){l.push("P");return class{x=1}}};let q=1;function f(this:any){const s=this;class A extends h(this.B){[k()]=1;[(l.push(typeof this.B),"w")]=2}return new A()}const r=f.call({B:class{b=7}});console.log(l+"",r.m,r.w,r.b)',
      'h,km,function 1 2 7',
    ],
    [
      'const l:any[]=[];const h=(v?:any)=>(l.push("h"),v||Object),k=(n="m")=>(l.push("k"+n),n);const O={get P(){l.push("P");return class{x=1}}};let q=1;class A extends h(class{static s(){return 3}}){static [k()]=super.s();static [k("v")]=this.m+1}console.log(l+"",A.m,A.v)',
      'h,km,kv 3 4',
    ],
    [
      'const l:any[]=[];const h=(v?:any)=>(l.push("h"),v||Object),k=(n="m")=>(l.push("k"+n),n);const O={get P(){l.push("P");return class{x=1}}};let q=1;function*g(){const A=class extends (yield 1){[yield 2]=3};return new A()}const it=g();it.next();it.next(class{b=7});const r=it.next("m").value as any;console.log(r.m,r.b)',
      '3 7',
    ],
    [
      'const l:any[]=[];const h=(v?:any)=>(l.push("h"),v||Object),k=(n="m")=>(l.push("k"+n),n);const O={get P(){l.push("P");return class{x=1}}};let q=1;class A extends h(class{static c=1}){#p=1;[k()]=this.#p;static #q=super.c;static [k("v")]=this.#q}console.log(l+"",new A().m,A.v)',
      'h,km,kv 1 1',
    ],
  ],
  'a decorated class name in its own body': [
    [
      'const l=[];const d=(n:string)=>{l.push("e:"+n);return (...a:any[])=>{l.push("a:"+n);}};function r(c:any){return class extends c{static z=9}}@r class A{static a=1;static f=()=>A.z;static g(){return A===this}}console.log(A.z,(A as any).f(),A.name,(A as any).g())',
      '9 9  true',
    ],
    [
      'const l=[];const d=(n:string)=>{l.push("e:"+n);return (...a:any[])=>{l.push("a:"+n);}};function r(c:any){return class extends c{static z=9}}@r class A{static b=A.make();static z=1;static make(){return new A().v}v=3;static c=[A.z,(()=>A.z)()].join();static late=()=>A.z;m(){return {A}}}console.log((A as any).b,(A as any).c,(A as any).late(),(new A() as any).m().A===A)',
      '3 1,1 9 true',
    ],
    [
      'const l=[];const d=(n:string)=>{l.push("e:"+n);return (...a:any[])=>{l.push("a:"+n);}};function p(t:any,k:any,i:number){l.push(i)}class A{static n=0;constructor(@p x:any){A.n++}}new A(1);console.log(A.n,l+"")',
      '1 0',
    ],
    [
      'const cs:any[]=[];for(const i of [1,2]){const r=(c:any)=>class extends c{static z=i};@r class A{who(){return (A as any).z}}cs.push(new A())}console.log(cs.map(c=>c.who())+"")',
      '1,2',
    ],
    [
      'const r=(c:any)=>class extends c{static z=5};@r class A{static inner(){@r class B{static me(){return [(A as any).z,(B as any).z]}}return (B as any).me()}}console.log((A as any).inner()+"")',
      '5,5',
    ],
    [
      'const r=(c:any)=>class extends c{static z=5};@r class A{t(){return typeof A}n(){return A?.name}u(){try{(A as any)=1}catch(e:any){return e.name}}}const a:any=new A();console.log(a.t(),a.u())',
      'function TypeError',
    ],
    [
      'const r=(c:any)=>class extends c{static z=5};@r class A{t(){return 1}}console.log((A as any).z,new A().t())',
      '5 1',
    ],
    [
      'const r=(c:any)=>class extends c{static z=5};@r export class A{t(){return (A as any).z}}@r export default class B{t(){return (B as any).z}}console.log(new A().t(),new B().t())',
      '5 5',
    ],
    [
      'const r=(c:any)=>class extends c{};@r class A{static #p=1;static g(){return A.#p}static h=A.#p+1}try{console.log(A.g())}catch(e:any){console.log(e.name)}console.log((A as any).h)',
      'TypeError\n2',
    ],
  ],
  'merged namespaces and enums': [
    [
      'namespace N.M{export const enum E{A=1}}namespace N.M{export const x=1}console.log(N.M.x)',
      '1',
    ],
    ['namespace N.M{export const enum E{A=1}}namespace N{export const x=1}console.log(N.x)', '1'],
    [
      'namespace N{export namespace M{export const enum E{A=1}}}namespace N.M{export const x=1}console.log(N.M.x)',
      '1',
    ],
    ['namespace N.M{}namespace N.M{export const x=1}console.log(N.M.x)', '1'],
    ['namespace N.M{export type T=1}namespace N.M{export const x:T=1}console.log(N.M.x)', '1'],
    [
      'namespace N.M{export const enum E{A="q"}}namespace N.M{export const x=E.A}namespace N{export const z=M.E.A}console.log(N.M.x,N.z)',
      'q q',
    ],
    [
      'namespace A.B{export const enum E{X=2}}namespace A.B{export namespace C{export const y=E.X*2}}console.log(A.B.C.y)',
      '4',
    ],
    ['namespace N{}namespace N{export const x=1}console.log(N.x)', '1'],
    ['namespace N{export type T=1}namespace N{export const x=1}console.log(N.x)', '1'],
    [
      'namespace N.M{export const x=1}namespace N.M{export const enum E{A=1}}console.log(N.M.x)',
      '1',
    ],
    [
      'namespace A.B.C{export interface I{}}namespace A.B.C{export const x=1}namespace A.B{export const y=C.x+1}console.log(A.B.C.x,A.B.y)',
      '1 2',
    ],
    [
      'namespace N{export namespace M{export type T=1}export namespace M{export const enum E{A=1}}export const x=1}console.log(N.x)',
      '1',
    ],
    [
      'namespace N{export const enum E{A=1,B=A<<2}}namespace N{export const x=E.B}console.log(N.x)',
      '4',
    ],
    [
      'namespace N{export const enum E{A=1}export const y=E.A}namespace N{export const x=N.E.A}console.log(N.x,N.y,N.E.A)',
      '1 1 1',
    ],
    ['namespace N{const enum E{A=1}export const y=E.A}console.log(N.y)', '1'],
    [
      'namespace N{export enum E{A=1}}namespace N{export enum E{B=E.A+4}export const x=E.B}console.log(N.x)',
      '5',
    ],
    [
      'namespace N{export const v=1;export let w=2}namespace N{export const x=v+w;w=5}console.log(N.x,N.w)',
      '3 5',
    ],
    [
      'namespace N{export const enum E{A=1}}namespace N{const E={A:7};export const x=E.A}console.log(N.x)',
      '7',
    ],
    [
      'const enum G{Z=3}namespace N{export const enum E{A=G.Z}}namespace N{export const enum F{Q=E.A*2}export const x=F.Q}console.log(N.x)',
      '6',
    ],
    ['enum E{A=1}enum E{B=5,C=A+B}console.log(E.C)', '6'],
    ['const enum E{A=1}const enum E{B=5,C=A+B}console.log(E.C,E.A)', '6 1'],
    [
      'namespace N{export const enum E{A=1}}namespace N{export const enum E{B=E.A+4,C=A}export const x=E.B+E.C}console.log(N.x)',
      '6',
    ],
    [
      'namespace N{export const enum E{A=1}}const enum F{Q=N.E.A+1,R=N.E["A"]}console.log(F.Q,F.R)',
      '2 1',
    ],
    [
      'namespace N{export const enum E{A=1}}namespace N{const enum E{A=9}export const x=E.A}console.log(N.x,N.E.A)',
      '9 1',
    ],
    [
      'namespace N{export enum E{A=1}}namespace N{export enum E{B=A+4,C}export const x=E.B}console.log(N.x,N.E.C)',
      '5 6',
    ],
    [
      'export namespace N{export const enum E{A=1,B="s"}}export namespace N{export const x=E.A+E.B;export const f=()=>E["B"]}console.log(N.x,N.f(),N.E.A)',
      '1s s 1',
    ],
    [
      'namespace N{export const enum E{A=1}}namespace M{export const enum E{A=2}}namespace N{export const x=E.A}namespace M{export const x=E.A}console.log(N.x,M.x)',
      '1 2',
    ],
    [
      'namespace N{export const enum E{A=1}}namespace N{export function f(E:{A:number}){return E.A}}console.log(N.f({A:8}))',
      '8',
    ],
    [
      'export enum E{A}export namespace E{export const q=1}export namespace E{export const r=2}console.log(E.A,E.q,E.r)',
      '0 1 2',
    ],
    ['export namespace E{export const q=1}export enum E{A}console.log(E.A,E.q)', '0 1'],
    ['enum E{A}namespace E{export const q=1}console.log(E.A,E.q)', '0 1'],
    [
      'namespace N{export function f(){return 1}export namespace f{export const q=1}export class C{}export namespace C{export const z=3}}console.log(N.f(),N.f.q,N.C.z)',
      '1 1 3',
    ],
    [
      'namespace N{export enum E{A}export namespace E{export const q=1}}console.log(N.E.A,N.E.q)',
      '0 1',
    ],
    [
      'namespace N{function f(){return 1}namespace f{export const q=1}export const r=f()+f.q}console.log(N.r)',
      '2',
    ],
    [
      'namespace N{export namespace M{export const a=1}export namespace M{export const b=a+1}}console.log(N.M.a,N.M.b)',
      '1 2',
    ],
  ],
  'legacy decorators on accessor fields and quoted names': [
    [
      'const l:any[]=[];const d=(n:string)=>(t:any,k:any,p?:any)=>{l.push(n+":"+typeof t+":"+String(k)+":"+typeof p?.get)};class C{@d("a")accessor b=1;@d("s")static accessor b=2;@d("q")accessor "x-y"=3;@d("n")accessor 5=4;@d("m")m(){}}const c:any=new C();console.log(l.join(),c.b,(C as any).b,c["x-y"],c[5])',
      'a:object:b:function,q:object:x-y:function,n:object:5:function,m:object:m:undefined,s:function:b:function 1 2 3 4',
    ],
    [
      'const l:any[]=[];const d=(n:string)=>(t:any,k:any,p?:any)=>{l.push(n+":"+typeof t+":"+String(k)+":"+typeof p?.get)};const w=(t:any,k:any,p:any)=>({...p,get(){return p.get.call(this)+100}});class C{@w accessor b=1;@w static accessor s=1}const c=new C();c.b=5;C.s=7;console.log(c.b,C.s)',
      '105 107',
    ],
    [
      'const l:any[]=[];const d=(n:string)=>(t:any,k:any,p?:any)=>{l.push(n+":"+typeof t+":"+String(k)+":"+typeof p?.get)};const f=(x:string)=>{l.push(x);return x};class C{[f("m")](){}@d("a")accessor [f("k")]=1;@d("b")static accessor [f("s")]=2}const c:any=new C();console.log(l.join(),c.k,(C as any).s)',
      'm,k,s,a:object:k:function,b:function:s:function 1 2',
    ],
    [
      'const l:any[]=[];const d=(n:string)=>(t:any,k:any,p?:any)=>{l.push(n+":"+typeof t+":"+String(k)+":"+typeof p?.get)};class B{}@(d as any)("c")class C extends B{@d("a")accessor b=1;constructor(){super();this.b++}}console.log(l.join(),new C().b)',
      'a:object:b:function,c:function:undefined:undefined 2',
    ],
    [
      'const l:any[]=[];const d=(n:string)=>(t:any,k:any,p?:any)=>{l.push(n+":"+typeof t+":"+String(k)+":"+typeof p?.get)};class C{@d("a")"q-k"(){}@d("b")5(){}@d("c")"p-q"=1;@d("e")6=2;@d("g")0x10(){}}console.log(l.join())',
      'a:object:q-k:undefined,b:object:5:undefined,c:object:p-q:undefined,e:object:6:undefined,g:object:16:undefined',
    ],
    [
      'const l:any[]=[];const d=(n:string)=>(t:any,k:any,p?:any)=>{l.push(n+":"+typeof t+":"+String(k)+":"+typeof p?.get)};class C{accessor #b=1;accessor b=2;static accessor b=3;accessor "x-y"=4;accessor x_y=5;g(){return this.#b}}const c:any=new C();c["x-y"]++;console.log(c.g(),c.b,(C as any).b,c["x-y"],c.x_y)',
      '1 2 3 5 5',
    ],
    [
      'const l:any[]=[];const d=(n:string)=>(t:any,k:any)=>{l.push(k.length)};class C{@d("a")nnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnn(){}}console.log(l.join())',
      '300',
    ],
  ],
  [standardDecorators]: [
    [
      'const d:any=(f:any)=>(c:any)=>{d.f=f};@d(()=>C)class C{static a=1}console.log(d.f()===C,C.a)',
      'true 1',
    ],
    [
      'const d:any=(f:any)=>(c:any)=>{d.f=f;return class extends c{z=1}};@d(()=>C)class C{}console.log(d.f()===C,(new C() as any).z)',
      'true 1',
    ],
    [
      'const d:any=(f:any)=>(c:any)=>{d.f=f};@d({v:()=>C})class C{static p:number;static q=(C.p=2)}console.log(d.f.v()===C,C.p)',
      'true 2',
    ],
    [
      'const d:any=(f:any)=>(c:any)=>{d.f=f};function g(){@d(()=>{const D=C;return D})class C{}return d.f()===C}console.log(g())',
      'true',
    ],
    [
      'const d:any=(f:any)=>(c:any)=>{d.f=f};@d(()=>{let C=5;return C})class C{}console.log(d.f())',
      '5',
    ],
    [
      'const d:any=(f:any)=>(c:any)=>{d.f=f};@d(()=>C)export class C{m(){return C}}console.log(d.f()===C,new C().m()===C)',
      'true true',
    ],
  ],
  'decorators run in tsc order': [
    [
      'const l=[];const d=(n:string)=>{l.push("e:"+n);return (...a:any[])=>{l.push("a:"+n);}};@d("c1")@d("c2")class A{@d("i1")a=1;@d("s1")static b=(l.push("sb"),2);@d("m1")m(@d("p1")x:any,@d("p2")y:any){}@d("sm")static sm(){}static{l.push("blk")}@d("g")get g(){return 1}constructor(@d("cp")z:any){}@d("i2")c=1;static q=l.push("q")}console.log(l.join())',
      'sb,blk,q,e:i1,a:i1,e:m1,e:p1,e:p2,a:p2,a:p1,a:m1,e:g,a:g,e:i2,a:i2,e:s1,a:s1,e:sm,a:sm,e:c1,e:c2,e:cp,a:cp,a:c2,a:c1',
    ],
    [
      'const l=[];const d=(n:string)=>{l.push("e:"+n);return (...a:any[])=>{l.push("a:"+n);}};const k=(n:string)=>{l.push("k:"+n);return n};class A{@d("a")[k("a")]=1;[k("b")]=2;@d("c")static [k("c")]=l.push("sc");@d("m")[k("m")](){} static [k("z")]=l.push("sz")}console.log(l.join())',
      'k:a,k:b,k:c,k:m,k:z,sc,sz,e:a,a:a,e:m,a:m,e:c,a:c',
    ],
    [
      'const l=[];const d=(n:string)=>{l.push("e:"+n);return (...a:any[])=>{l.push("a:"+n);}};function r(c:any){return class extends c{static z=9}}@r class A{static a=1;static f=()=>A.z;static g(){return A===this}}console.log(A.z,(A as any).f(),A.name,(A as any).g())',
      '9 9  true',
    ],
    [
      'const l=[];const d=(n:string)=>{l.push("e:"+n);return (...a:any[])=>{l.push("a:"+n);}};const B=(@d("x") class{static q=l.push("q")});console.log(l.join())',
      'q',
    ],
    [
      'const l=[];const d=(n:string)=>{l.push("e:"+n);return (...a:any[])=>{l.push("a:"+n);}};class A extends (l.push("h"),Object){@d("m")[(l.push("k"),"m")](){}static s=l.push("s")}console.log(l.join())',
      'h,k,s,e:m,a:m',
    ],
    [
      'const l=[];const d=(n:string)=>{l.push("e:"+n);return (...a:any[])=>{l.push("a:"+n);}};@d("c")class A{static #p=l.push("p");@d("m")m(){return A.#p}static s=l.push("s");static{l.push("b")}}console.log(l.join())',
      'p,s,b,e:m,a:m,e:c,a:c',
    ],
  ],
};

function run(command: string, args: string[], cwd: string): Promise<string> {
  return new Promise((resolve) => {
    execFile(command, args, { cwd, timeout: 60_000 }, (error, stdout, stderr) => {
      const failure = error ? `\n[exit ${error.code}] ${stderr.trim().split('\n').slice(-4)}` : '';
      resolve(stdout.trim() + failure);
    });
  });
}

describe('TypeScript programs behave as tsc output does', () => {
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
          for (const [index, [source, expected]] of queue) {
            const input = `input${index}.ts`;
            await writeFile(join(dir, input), source);
            for (const [i, mode] of modes.entries()) {
              const output = `output${index}-${i}.js`;
              const args = [
                input,
                ...mode,
                ...(group === standardDecorators ? [] : ['--experimental-decorators']),
                '--use-define-for-class-fields=false',
              ];
              const build = await run(ZNTC_BIN, [...args, '-o', output], dir);
              const actual = await run('node', [output], dir);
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
