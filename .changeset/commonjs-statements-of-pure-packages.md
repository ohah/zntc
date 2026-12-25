---
"@zntc/core": patch
---

`"sideEffects": false` 패키지의 CommonJS 파일에서 필요한 문장이 빠지던 문제를 고쳤습니다. 쓰이는 파일은 맨 위의 호출과 대입을 그대로 실행하고, 파일이 스스로 읽는 export(`exports.c = exports.b + 1`)도 남습니다. `validator` 를 `import()` 하면 `Cannot set properties of undefined` 로 멈췄습니다.
