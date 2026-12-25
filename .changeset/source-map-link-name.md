---
"@zntc/core": patch
---

npm CLI 와 JS API 로 만든 단일 번들의 `//# sourceMappingURL` 에 맵의 파일명만 적습니다. `outfile` 의 경로가 그대로 들어가 맵을 찾지 못했고, 절대 경로를 주면 빌드한 컴퓨터의 디렉터리가 번들에 남았습니다. 맵의 `file` 도 파일명만 적습니다.
