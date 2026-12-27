---
'@zntc/core': minor
'@zntc/web': minor
---

PostCSS·Sass·CSS Modules를 쓰는 앱을 더 이상 임시 폴더에 통째로 복사하지 않습니다. 원본은 있는 자리에서 읽고 만든 CSS만 임시 폴더에 씁니다. 파일이 많은 앱일수록 `zntc build`와 `zntc dev`의 시작이 빨라집니다. 파일이 25,000개인 앱에서 빌드가 약 11초에서 1.6초로 줄었습니다.

같이 바뀐 것:

- metafile과 플러그인에 임시 폴더 대신 실제 파일의 경로가 나옵니다. 스타일의 `onLoad`에는 처리된 내용이 있는 파일의 경로가 갑니다.
- 앱 밖의 `.scss`, `.module.css`를 쓰면 소스맵에 임시 폴더의 경로가 들어가 빌드할 때마다 결과가 달라지던 문제를 고쳤습니다.
- 소스가 그대로인데도 빌드할 때마다 청크 파일의 이름이 바뀔 수 있던 문제를 고쳤습니다. `--jsx-dev`의 파일 이름과 styled-components의 `componentId`에도 임시 폴더가 섞여 있었습니다.
- `--disk-cache`가 이런 앱에서는 한 번도 맞지 않고 빌드할 때마다 파일만 늘어나던 문제를 고쳤습니다.
- `runBeforeMain`의 파일을 앱에서도 불러오면 두 번 실행되던 문제를 고쳤습니다.
- `look.css`와 `look.scss`가 함께 있으면 `look.css`를 불러도 `look.scss`의 결과가 나오던 문제를 고쳤습니다.
- 개발 서버에서 스타일시트를 삭제해도 `public`에서 가져온 같은 이름의 소스맵은 유지됩니다.
- `import.meta.glob('./*.js')`에 CSS Modules와 Sass용으로 만든 파일이 섞이던 문제를 고쳤습니다.
- PostCSS 플러그인이 `@import "./look.css"`를 직접 읽는 경우 `look.scss`만 있으면 이제 찾지 못합니다. 오류 문구가 `look.scss`를 알려 줍니다. 스크립트나 다른 Sass 파일에서 불러 주세요.
- `@zntc/web`의 `prepareAppCssPipelineRoot`는 `prepareAppStyles`로 바뀌었고, `runPostcssForAppDev`, `transformCssPreprocessors`, `transformCssModules`, `cssPreprocessorProxyPath`, `blameOriginals`, `cleanupPostcssTempRoot`를 없앴습니다.
