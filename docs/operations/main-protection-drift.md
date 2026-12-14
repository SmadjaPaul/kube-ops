# Main branch protection drift check

`main` is governed by a GitHub ruleset, not by classic branch protection.
The read-only drift check lives in `homelab-infra`:
`scripts/verify-main-protection.py`, run daily by the
`verify-main-protection` workflow. It checks the effective rules of kube-ops
`main` (pull request, required checks, no deletion, no force-push, no bypass).

Run it by hand from a `homelab-infra` worktree:

```sh
python3 -I scripts/verify-main-protection.py
```

Restoring a drifted rule remains an explicit repository-owner action. The
check never changes GitHub settings.
