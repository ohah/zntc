---
"@zntc/core": patch
---

A `package.json` that is not valid JSON or cannot be read is named with its path, line and column. Such a file counted as missing without a word: the import of the package failed with "Cannot resolve module" only, or the build went on without the settings of the file. It is an error when an import of that package cannot be resolved, otherwise a warning.
