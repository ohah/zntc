---
'@zntc/core': patch
'@zntc/server': patch
'@zntc/web': patch
---

In `zntc dev --lazy`, opening a route in one tab no longer adds its styles to the initial page in other tabs. Editing those styles updates only tabs that loaded the route.
