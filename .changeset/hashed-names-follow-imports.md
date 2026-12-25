---
"@zntc/core": patch
---

Give a split file a new name whenever its contents change. The hash in the name left out the names of the chunks that a file imports, so after a change in a lazy page the entry had other contents under the same name. A browser with the old entry in its cache then asked for a page that was no longer on the server. The names of all files that import another chunk change once with this version.
