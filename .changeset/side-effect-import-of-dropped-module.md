---
'@zntc/core': patch
---

`import 'pkg'` 가 가리키는 파일에 부수 효과가 없어 번들에서 빠지면, 실행할 때 `ReferenceError: init_... is not defined` 로 죽던 문제를 고쳤습니다. 이제 그 파일이 불러오는 파일 가운데 부수 효과가 있는 것을 순서대로 실행합니다.

`package.json` 의 `sideEffects` 에 일부 파일만 적은 패키지에서 생겼습니다. `expo-asset` 이 그런 패키지라, Expo 앱의 릴리스 번들이 시작하지 못했습니다.
