---
"@zntc/core": patch
---

Source maps and error messages name the right line after a Flow comment block (`/*:: … */`) and after a comment over several lines between the attributes of a JSX tag. An unclosed Flow comment block is now an error.
