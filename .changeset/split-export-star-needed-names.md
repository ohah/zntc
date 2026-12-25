---
"@zntc/core": patch
---

여러 파일로 나누는 출력(`--splitting`, `--preserve-modules`)에서 `export * from` 으로 다시 내보내는
파일도 쓰이는 문장만 출력합니다. 지금까지는 파일 전체를 출력하면서 안 쓰이는 문장의 import 는 지워서,
Redux Toolkit 을 쓰는 앱이 "weakMapMemoize is not defined" 로 멈출 수 있었습니다.
