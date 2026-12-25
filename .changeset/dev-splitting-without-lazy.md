---
"@zntc/core": patch
---

개발 빌드에 코드 분할을 켜고 lazy 컴파일을 켜지 않으면 "EsmRuntimeFactoryNameMissing" 으로 빌드가
멈추던 문제를 고쳤습니다. 이 조합은 파일 하나를 만드는 보통의 개발 빌드와 같습니다.
