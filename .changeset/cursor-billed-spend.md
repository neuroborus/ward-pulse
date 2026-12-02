---
"@wardpulse/app": patch
---

Cursor Team spend now counts only what Cursor's billing ledger charges. Usage billed at USD 0, such as plan-included usage on non-Enterprise teams, adds nothing.

Cursor Team request history now refreshes even when billing reaches a retrieval limit or Cursor throttles billing requests. Spend and budget percentages stay unavailable, with the reason shown in the expense status.
