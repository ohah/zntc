---
"@zntc/core": patch
---

React Native 번들이 의존 모듈을 시작할 때마다 함수를 새로 만들지 않습니다. `__zntc_guarded(function(){return init_a();})` 가 `__zntc_guarded(init_a)` 가 됩니다.
