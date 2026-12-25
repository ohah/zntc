---
"@zntc/core": patch
---

플러그인이 돌려준 내용을 항상 파일 대신 씁니다.

- `onLoad` 의 `contents: ''` 와 `onTransform`·Vite 플러그인의 빈 `code` 는 무시되고 디스크의 파일이 번들에 들어갔습니다. 이제 빈 모듈이 됩니다.
- `loader: 'json'` 이면 돌려준 내용과 관계없이 디스크의 파일을 읽었습니다.
- `loader: 'file'`·`'copy'` 로 돌려준 내용은 JavaScript 로 해석되어 깨졌습니다. 이제 그 내용이 출력 파일이 됩니다.
