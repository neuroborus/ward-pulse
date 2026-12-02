---
"@wardpulse/app": patch
---

Count Anthropic Organization reporting Week and Month spend through the last completed UTC
day, because the Console cost report never includes the day in progress. These periods can
now show their amounts, with the last day counted, instead of always staying unavailable. Anthropic
Organization reporting has no Today budget, so the Dashboard, Budget limits, Alert
thresholds, Watchface and Widget no longer offer one; a Today limit, threshold or selection
saved earlier stays stored without being used. This corrects the 0.1.0 note that current-day
Anthropic costs were included.
