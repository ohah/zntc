---
"@zntc/core": patch
---

`--minify` 가 함수 안의 `require()` 를 다른 함수의 호출로 바꾸던 문제를 고쳤습니다. 함수 안에서 불러온 CommonJS 모듈의 짧은 이름이 그 함수의 지역 이름과 겹칠 수 있었습니다. `debug` 처럼 함수 안에서 `require()` 하는 패키지가 minify 뒤 `Cannot read properties of undefined` 로 멈췄습니다.
