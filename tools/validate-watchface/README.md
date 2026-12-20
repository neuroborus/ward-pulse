# Watch Face Validation

Validates the canonical WFF XML with Google's Watch Face Format validator 1.7.1.
It reuses the JAR cached under `${XDG_CACHE_HOME:-$HOME/.cache}/wardpulse/` when its
checksum matches the SHA-256 pinned in `validate.sh`. Otherwise, it fetches the JAR
from Google's official `release` on GitHub. The gate fails if the download does not match
the pinned checksum or the WFF is invalid.

Run from the repository root:

```sh
just validate-watchface
```

The validator also runs as part of `just check-watchface` and watch-face CI.
