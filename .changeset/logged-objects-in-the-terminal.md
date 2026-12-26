---
"@zntc/react-native": patch
---

`console.log` of a React Native app shows up in the terminal of the dev server again when it logs an object, a number, an error or anything else that is not text. Such lines were dropped.
