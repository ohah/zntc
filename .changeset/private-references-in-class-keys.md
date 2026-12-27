---
'@zntc/core': patch
---

Lower private references in closures saved by computed class keys, including the decorator output in `puppeteer-core`. Keep key evaluation after the superclass and before static initialization. Classes created in a loop now keep their own computed field names when a key captures a private member.
