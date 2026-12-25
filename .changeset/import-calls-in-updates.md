---
"@zntc/core": patch
"@zntc/web": patch
"@zntc/react-native": patch
---

개발 중에 `import()` 가 있는 파일을 저장한 뒤에도 그 `import()` 가 동작합니다. 예전에는 갱신된 코드가 서버에 없는 파일을 요청하거나(웹) 앱의 변수를 찾지 못했습니다(React Native). 새 파일을 `import()` 하거나 아직 불러오지 않은 파일을 고쳐도 됩니다.

`--bundle --dev` 와 `devMode` 빌드도 파일을 나누지 않으면 `import()` 대상을 번들에 함께 담습니다.
