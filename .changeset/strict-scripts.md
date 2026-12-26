---
"@zntc/core": patch
---

ES 모듈로 만든 스크립트(`iife` · `umd` · `amd`)와 CommonJS 파일도 strict 모드로 실행합니다. 전에는 `export function me() { return this }` 의 `me()` 가 `undefined` 대신 전역 객체를 돌려주고, 선언하지 않은 이름에 대입하면 오류 대신 전역 변수가 생겼습니다. strict 가 아닌 CommonJS 파일이 함께 있으면 그 파일은 그대로 두고 ES 모듈만 strict 함수 안에 넣습니다.
