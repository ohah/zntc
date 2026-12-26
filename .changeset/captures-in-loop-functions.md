---
'@zntc/core': patch
---

`let` 이 없는 타깃(ES5, Safari 10, React Native 등)으로 빌드할 때, 클로저가 변수를 붙잡는 반복문 안에서 쓴 `arguments` 와 `new.target` 이 바깥 함수의 값이 아니라 반복문을 위해 만든 함수의 값이 되던 문제를 고칩니다. 클래스를 그대로 두는 타깃에서 그런 반복문 안의 `super` 가 문법 오류를 내던 문제도 고칩니다.
