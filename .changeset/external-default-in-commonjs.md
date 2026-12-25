---
"@zntc/core": patch
---

With `--format=cjs`, `import styled from "styled-components"` of an external package gives its default export. For packages that were compiled from ES modules (`__esModule`) it was the object with all exports, so `styled.div` was undefined. `import * as all` has a `default` now, as in Node.
