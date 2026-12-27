---
what: Why everyone's apps live in one public repo, with secrets in a separate private repo
when: you decide where a file belongs, or consider separate tenants or a repo per friend
---

# One public repo for the platform and apps, one private repo for secrets

Friends should be able to run their own apps without separate tenants, and pull requests from outsiders must be safe. We keep the platform and everyone's app instances in this public repo, and keep encrypted secrets, addresses and names in the admin repo, a private repo named Mímisbrunnr. Access is decided by access groups per app instance.

The cluster reads the admin repo first, which points to this one. This repo stays generic, so the test cluster can run it with fake values.

## Considered Options

- **Separate tenants with a repo each:** friends would not need approval for changes, but it needs far more setup. One folder per app instance keeps this move possible later.
- **One private repo:** simplest for one person. GitHub cannot give read-only access to a private personal repo, so every friend could push changes.

## Consequences

- The platform admin approves every change, and that review is the main safety check.
- Anyone can see which apps run and how they are set up. Secret scanning is needed.
- Flux handles each app instance separately, with only its own secrets and only its own space. Sharing one setup would let a friend's app ask for platform passwords by name.
- The cluster follows `main` directly, so merging is releasing and reverting is undoing.
