---
"@zntc/core": patch
---

React Native 번들에서 같은 모듈을 여러 번 `require()` 하거나 `import` 하면 매번 같은 객체를 받습니다. 전에는 호출할 때마다 export 를 전부 옮긴 새 객체를 만들었습니다. 순환 참조 중에 가져온 객체에도 나중에 추가된 export 가 보입니다.
