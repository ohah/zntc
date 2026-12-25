---
'@zntc/core': patch
---

개발 중에 `export *`로 다시 내보내는 파일이 뒤쪽 파일의 새 export를 알지 못하던 문제를 고쳤습니다.

`export * from './leaf'`만 있는 파일은 글자가 바뀌지 않아서 다시 만들지 않았습니다. 그래서 `leaf`에 export를 더하면 `import * as all from './barrel'`이나 `require('./barrel')`에서 `undefined`였고, 개발 서버를 다시 켜야 보였습니다. 이제 다시 내보내는 이름이 바뀌면 그 파일도 새로 만들어 갱신에 함께 보냅니다. 뒤쪽 파일이 CommonJS여도 마찬가지입니다.
