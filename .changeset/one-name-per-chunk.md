---
"@zntc/core": patch
---

`--minify` 와 `--splitting` 을 함께 쓸 때 한 청크 안에서 짧은 이름이 두 번 선언되던 문제를 고쳤습니다.
`export * from` 으로 다시 내보내는 파일은 통째로 출력되는데, 그 안의 안 쓰이는 선언은 원래 이름으로
남고 같은 이름이 다른 선언에도 주어져 "Identifier 'ka' has already been declared" 로 멈췄습니다.
