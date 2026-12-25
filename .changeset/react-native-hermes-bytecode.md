---
"@zntc/core": minor
"@zntc/react-native": minor
---

`zntc bundle --platform=react-native --hermes-bytecode` 로 Hermes 바이트코드를 만듭니다. 프로젝트의 React Native 가 쓰는 `hermesc` 를 찾아 쓰고, 소스맵을 원본까지 이어지게 합치며, debug ID 를 유지합니다. JS 에서는 `@zntc/react-native` 의 `compileHermesBytecode` 와 `findHermesCompiler` 를 쓸 수 있습니다.
