---
'@zntc/core': minor
'@zntc/web': minor
---

앱 폴더 밖의 스타일도 앱 안의 스타일과 똑같이 처리합니다. 공용 폴더나 워크스페이스 패키지의 `.scss`, `.module.css`, 일반 CSS를 JS·CSS·HTML에서 바로 쓸 수 있고, 앱의 Sass·PostCSS 설정이 적용됩니다. `node_modules`에 설치된 패키지의 `.scss`와 `.module.css`도 import할 수 있습니다.

같이 바뀐 것:

- `@import`된 CSS를 고치면 새로고침 없이 스타일만 바뀝니다.
- PostCSS·Sass·CSS Modules를 쓰는 앱의 오류가 임시 폴더 대신 사용자 파일의 경로를 알려 줍니다.
- 감시 이벤트의 오류 항목에 오류 종류(`code`)가 들어갑니다.
- `@zntc/web`의 `rewriteSassReferences`, `rewriteCssModuleReferences`, `isStyleReferenceSource`, `runPostcssIfConfigured`를 없앴습니다. 이제 번들러가 경로를 해석할 때 처리된 스타일을 고릅니다.
