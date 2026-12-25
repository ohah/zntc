---
"@zntc/core": minor
---

The dev and preview servers no longer answer other websites. They check the requested host, send CORS headers only to pages on the same machine, and never serve `.env` files, keys, certificates, `.git` or the zntc configuration. Allow tunnels and custom domains with `--allowed-hosts` or `server.allowedHosts`.
