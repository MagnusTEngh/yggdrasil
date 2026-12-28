---
what: Which app updates merge by themselves, when, which version is picked, and what to expect when an update breaks an app
when: you own an app, review an update from Renovate, or change .github/renovate.json
---

# Updates

[Renovate](https://docs.renovatebot.com/) looks for new versions of everything in this repo. It opens one pull request for each app instance or platform part, so each can be undone alone.

## What merges by itself

| Update | Who merges it |
| --- | --- |
| Patch or minor version of an app, such as 1.2.0 to 1.2.1 or 1.3.0 | Renovate |
| Major version of an app, such as 1.2.0 to 2.0.0 | The platform admin |
| Any app update without a known release date | The platform admin |
| The same version of an app with a new fingerprint, because its makers built it again | The platform admin |
| Every platform part, such as Talos, Kubernetes, Flux, the network or a database | The platform admin |

Renovate merges only when every [check](checks.md) has passed on the newest `main`. A failed check stops that one update and nothing else.

Updates merge between 03:00 and 09:00 UTC, after the nightly backup, so that a bad one loses as little data as possible. Renovate comes by about every four hours and merges one update each time, so expect one or two a night.

## Seven days first

Renovate waits until a version is seven days old, because most harmful releases are found within a week.

Only some places say when an image was released. Docker Hub does, and GitHub's registry (`ghcr.io`) [doesn't](https://docs.renovatebot.com/key-concepts/minimum-release-age/). An update without a date gets its pull request at once, with a note to check its age. If the makers of your app publish on both, use the image from Docker Hub.

## Which version is picked

Each version waits its own seven days, and Renovate picks the newest one that is done waiting.

If 1.3.0 is seven days old and 1.3.1 is not, Renovate picks **1.3.0**, even if 1.3.1 repairs it. When 1.3.1 is seven days old, the open pull request changes to it, or a new one is opened if 1.3.0 was merged.

If both 1.3.0 and 2.0.0 are ready, each gets its own pull request.

## When an update breaks your app

Tell the platform admin. They undo the update first, which keeps your data. If that isn't enough, they restore your app from the newest backup, and up to 24 hours can be lost. No extra backup is made before an update.

If your app often breaks, ask the platform admin to switch it to manual. Then its updates wait for them.

## What Renovate finds

`.github/renovate.json` decides all of this, and `tests/renovate/test_renovate.py` proves it.

| Version | How it is found |
| --- | --- |
| Image in an app file | The `image` line |
| Images and Helm charts in `infrastructure/` | The normal lines of Kubernetes and Flux |
| GitHub Actions | The `uses` lines |
| Any other version | A comment on the line above, as below |

```bash
# renovate: datasource=helm depName=cilium registryUrl=https://helm.cilium.io
CILIUM_VERSION=1.20.6
```

This comment works in `flake.nix`, `nodes/shared/versions.yaml` and the scripts and YAML files in `tests/cluster/`. In `flake.nix`, each checksum of a GitHub release also has the release behind it, such as `# siderolabs/talos v1.15.0`, so that both change together.

`flake.lock` is updated by hand, because Nix can't wait seven days.
