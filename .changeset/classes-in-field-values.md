---
"@zntc/core": patch
---

Build classes for es2015 to es2021 with a static field and another field whose value holds a class, as in `class Panel { static count = 0; #view = class { static name = "view"; }; }`. The build was refused.
