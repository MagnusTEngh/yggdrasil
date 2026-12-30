---
what: How Flux starts from the admin repo, how an app file becomes a running app, what each folder in both repos is for, and what an app's Flux job can reach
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
| `apps/` (planned) | One folder per app instance, with only its [app file](../reference/app-file.md) |
| `infrastructure/` | One folder per platform part, such as network, storage and login. So far `apps/`, which runs the app files, `storage/`, which gives apps [volumes of a fixed size](../adr/0004-fixed-size-volumes-with-lvm.md), and `debugging-agents/`, which says what [debugging agents](debugging-agents.md) may read |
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
2. **`debugging-agents`** installs what debugging agents may read.
3. **`apps`** installs `infrastructure/apps/`, which finds the app files and makes a space for each app with a Flux job of its own.
4. **`app-secrets`** decrypts each app's secrets into that app's space.
5. Each app's own Flux job installs the app. An app that starts before its secrets or storage arrive waits for them.

Meanwhile, **`storage`** installs `infrastructure/storage/`. The others don't wait for it, so a problem with storage doesn't stop their updates.

A missing value stops the Flux job that needs it, with a message that names the value. It is never left empty.

## From app file to running app

A new folder in `apps/` is found by itself. Nothing else has to be edited.

1. `find-apps.yaml` finds each folder and makes a namespace with the folder's name. In it, it puts a copy of the chart in `infrastructure/apps/chart/` together with the app file. This is one of Flux's [ArtifactGenerators](https://fluxcd.io/flux/components/source/artifactgenerators/).
2. `run-apps.yaml` gives each namespace a service account for Flux, another one for backups, and a Flux job, here a `HelmRelease`, which installs that chart.
3. The chart checks the app file and turns it into Kubernetes files. For an app with [nightly backups](../reference/backups.md) it also makes a job, `templates/backup.yaml`, which runs in the app's space with an account that can only stop and start the app. A mistake in the file stops only that app. The check on pull requests uses the same chart, so both give the same messages.

A folder without an app file, or with a name the platform uses, stops updates for every app. The check refuses both before they are merged.

When a folder is removed, Flux stops the app but keeps its namespace, so its data isn't deleted by mistake. The app's storage is marked to stay as well, and is used again if the folder comes back.

An app that isn't described by an app file, such as a game server, has its Kubernetes files written by hand. `tests/cluster/sample/` shows such an app and its space. Give every container a limit for `ephemeral-storage` as the chart does, because nothing checks that yet.

## What an app's Flux job can reach

Each app has its own namespace, with its own Flux job and its own copy of what it installs. The job:

- reads values and secrets only from its own namespace. It can't ask for the platform's by name.
- changes things only in its own namespace, because it uses a service account that has no rights elsewhere. The role `app-job` in `infrastructure/apps/app-job.yaml` lists the few kinds of files it can install, so add a kind there if an app needs it. The role `app-internet` beside it is only for apps with an app file. It can't make Flux jobs or sources, because those could reach further. The only right it can hand out is to let debugging agents read its own logs, and `log-access.yaml` refuses the rest
- can't use the admin repo as a source

This depends on `multitenant: true` in `cluster/flux-instance.yaml`, which turns on [Flux's lockdown](https://fluxcd.io/flux/installation/configuration/multitenancy/).

## What keeps apps apart

Two files in `infrastructure/apps/` apply to every namespace except the platform's own. They also cover a new namespace, and one for an app without an app file:

- **`refuse-unsafe.yaml`** makes Kubernetes refuse what breaks the [Rules for Apps](../reference/app-rules.md#what-is-refused). It is a [ValidatingAdmissionPolicy](https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/), so nothing extra runs. The check on pull requests reads the same file. When a rule is added, an app that breaks it keeps running until it is changed or Kubernetes has to start it again.
- **`keep-apart.yaml`** makes Cilium close the network. An app can only use the cluster's DNS, to find names in the cluster, and nobody can connect to it. The chart adds a rule of Cilium's for the internet names in the app file. Whatever a rule opens, the home network, the machines, the cluster's controls and the DNS ports of other servers stay closed. The nightly backups have a rule of their own in `backup-access.yaml`, because their stores can be in the home network. The other file refuses Kubernetes' own network rules and open ports on the machine.

Only the Flux job of an app with an app file may make Cilium's rules, because the chart decides what is in them. It keeps that right when the app's folder is removed, so delete the RoleBinding `flux-internet` before the same space gets an app written by hand. For an app written by hand, the platform admin writes one beside the app's space, like the one in `infrastructure/apps/chart/templates/internet.yaml`.

Kubernetes can always connect to an app on the same machine, because it has to see whether the app is ready.

Both files name the platform parts that they leave alone, now `kube-system`, `flux-system` and `storage`. Add a platform part only if it can't work otherwise, and everywhere the names are listed. No app may have that name, so `find-apps.yaml` and `scripts/app-files.py` must refuse it too.

## Technology Stack

| Area | Technology | Purpose |
| --- | --- | --- |
| Operating system | Talos Linux | Runs Kubernetes and nothing else |
| Network | Cilium | Connects apps and keeps them apart |
| Storage | OpenEBS LVM | Gives each app volumes of a fixed size |
| GitOps | Flux, installed by the Flux Operator | Makes the cluster match Git |
| Updates | Renovate | Opens a pull request for each new version |
| Secrets | sops with age | Keeps secrets encrypted in the admin repo |
