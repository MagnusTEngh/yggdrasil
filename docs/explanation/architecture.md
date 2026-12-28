---
what: How Flux starts from the admin repo, what each folder in both repos is for, and what an app's Flux job can reach
when: you need to know how the parts of the project fit together, or where a file belongs
---

# Architecture Overview

!!! warning "Only runs on the test cluster so far"
    The test cluster proves the layout on this page with a fake admin repo. Folders marked "planned" don't exist yet.

## Purpose

Yggdrasil runs apps for friends and family on a Kubernetes cluster at home. Everything it runs is described in Git, and Flux makes the cluster match.

## Two repos

This repo is public and holds everything that can be shared. The admin repo, Mímisbrunnr, is private and holds what can't. The reasons are in the [decision record](../adr/0001-one-public-repo-and-one-private-repo.md).

Flux reads the admin repo first, and that points it to this one. This repo never refers back, so it works with any admin repo, including the fake one in `tests/cluster/admin-repo/`.

### This repo

| Folder | What belongs there |
| --- | --- |
| `apps/` (planned) | One folder per app instance |
| `infrastructure/` (planned) | One folder per platform part, such as network, storage and login |
| `nodes/` | One [machine file](../reference/machine-file.md) per machine, plus shared Talos settings |
| `tests/` | The test cluster, with fake values |
| `docs/` | Documentation for everyone |

### The admin repo

| Folder | What belongs there |
| --- | --- |
| `cluster/` | Where Flux starts: how Flux is set up, where this repo is, and the order things are installed in |
| `infrastructure/` | Encrypted values that this repo leaves open, such as the domain |
| `apps/` | Encrypted secrets, one folder per app instance |
| `nodes/` | Encrypted Talos secrets, and addresses. The cluster never reads this folder |

### Where does a file belong?

- A secret, address or person's name goes in the admin repo, encrypted if it is a secret.
- Everything else goes here. Where it needs a private value, write a name such as `${domain}`, and add the value to the admin repo **before** merging here.

## How Flux starts

The platform admin installs the Flux Operator, and makes two secrets by hand: the cluster key and a login that can only read the admin repo. Then they apply `cluster/flux-instance.yaml` from the admin repo. Flux does the rest, in this order:

1. **`platform-values`** decrypts the values in the admin repo's `infrastructure/`.
2. **`apps`** fills those values into this repo's files, and makes a space for each app with a Flux job of its own.
3. **`app-secrets`** decrypts each app's secrets into that app's space.
4. Each app's own Flux job installs the app. An app that starts before its secrets arrive waits for them.

A missing value stops the Flux job that needs it, with a message that names the value. It is never left empty.

## What an app's Flux job can reach

Each app has its own namespace, with its own Flux job and its own copy of the address of this repo. The job:

- reads values and secrets only from its own namespace. It can't ask for the platform's by name.
- changes things only in its own namespace, because it uses a service account that has no rights elsewhere
- can't use the admin repo as a source

This depends on `multitenant: true` in `cluster/flux-instance.yaml`, which turns on [Flux's lockdown](https://fluxcd.io/flux/installation/configuration/multitenancy/). `tests/cluster/sample/space/` shows the files that make up such a space.

## Technology Stack

| Area | Technology | Purpose |
| --- | --- | --- |
| Operating system | Talos Linux | Runs Kubernetes and nothing else |
| Network | Cilium | Connects apps and keeps them apart |
| GitOps | Flux, installed by the Flux Operator | Makes the cluster match Git |
| Secrets | sops with age | Keeps secrets encrypted in the admin repo |
