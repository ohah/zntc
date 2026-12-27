---
"@zntc/core": patch
---

The development server reuses the module graph for edits to already requested lazy routes when the requested paths and dependencies stay the same. It rediscovers the graph when another route loads or an import changes. Repeated builds also reuse identical namespace reads.
