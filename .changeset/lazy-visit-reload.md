---
'@zntc/core': patch
---

Keep the page open when `zntc dev --lazy` first loads a route with its own stylesheet. The browser now keeps the application state while the server starts watching the route for edits.
