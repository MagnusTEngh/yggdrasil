---
what: Which app updates merge by themselves, when, which version is picked, and what to expect when an update breaks an app
when: you own an app, choose an image, or review an update from Renovate
---

# Updates

!!! warning "Not on the real cluster yet"
    Renovate already works this way in this repo, but no apps run yet. The nightly backup isn't built.

[Renovate](https://docs.renovatebot.com/) looks for new versions of apps and platform parts. It opens one pull request for each app instance or platform part, so each can be undone alone.

## What merges by itself

| Update | Who merges it |
| --- | --- |
| Patch or minor version of an app, such as 1.2.0 to 1.2.1 or 1.3.0 | Renovate |
| Major version of an app, such as 1.2.0 to 2.0.0 | The platform admin |
| Any app update without a known release date | The platform admin |
| The same version of an app with a new fingerprint, because its makers built it again | The platform admin |
| Every platform part, such as Talos, Kubernetes, Flux, the network or a database | The platform admin |
| Everything else, such as the tools for the checks | The platform admin |

A version that starts with 0, such as 0.1.0 to 0.2.0, counts as a minor update too, although its makers may change anything in it.

Renovate merges only when every [check](checks.md) has passed on the newest `main`. A failed check stops that one update and nothing else.

Updates merge between 03:00 and 09:00 UTC, after the nightly backup, so that a bad one loses as little data as possible. Renovate comes by about every four hours and merges one update each time, so expect one or two a night.

## Seven days first

Renovate waits until a version is seven days old, because most harmful releases are found within a week.

Only some places say when an image was released. Docker Hub does, and GitHub's registry (`ghcr.io`) [doesn't](https://docs.renovatebot.com/key-concepts/minimum-release-age/). An update without a date gets its pull request at once, with a note to check its age. If the makers of your app publish on both, use the image from Docker Hub.

## Which version is picked

Each version waits its own seven days, and Renovate picks the newest one that is done waiting.

If 1.3.0 is seven days old and 1.3.1 is not, Renovate picks **1.3.0**, even if 1.3.1 repairs it. When 1.3.1 is seven days old, the open pull request changes to it, or a new one is opened if 1.3.0 was merged.

If both 1.3.0 and 2.0.0 are ready, each gets its own pull request. Talos and Kubernetes also get one for each minor version, because they must not skip any.

Renovate has to understand the version. It understands `1.2.0`, `v1.2.0` and `1.2.0-alpine`, but not `release-1.2.0` or `1.2.0-ls5`. An image with such a version never gets an update, and nobody is told.

## When an update breaks your app

Tell the platform admin. They undo the update first, which keeps your data. If that isn't enough, they restore your app from the newest backup, and up to 24 hours can be lost. No extra backup is made before an update.

If your app often breaks, ask the platform admin to switch it to manual. Then its updates wait for them.

[Development](../how-to/development.md#renovate) explains how Renovate finds versions.
