---
what: How Flux starts from the admin repo, how an app file becomes a running app, how an app gets its address, how people log in and what decides who opens an app, how a game server starts and stops, what each folder in both repos is for, and what an app's Flux job can reach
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
| `infrastructure/` | One folder per platform part, such as network, storage and login. So far `apps/`, which runs the app files, `cert-manager/`, which gets certificates, `debugging-agents/`, which says what [debugging agents](debugging-agents.md) may read, `databases/`, which runs [a Postgres for each app](../adr/0002-one-postgres-per-app-instance.md) that asks for one, `entrances/`, `game-servers/`, which [starts and stops game servers](#how-a-game-server-starts-and-stops), `login/`, where [people log in](#how-people-log-in), `monitoring/`, which collects [measurements and logs](../reference/monitoring.md), sends [urgent alerts](../reference/monitoring.md#urgent-alerts) and looks for problems every morning, `postgres-versions/`, which lists the Postgres versions to choose from, and `storage/`, which gives apps [volumes of a fixed size](../adr/0004-fixed-size-volumes-with-lvm.md) |
| `nodes/` | One [machine file](../reference/machine-file.md) per machine, plus shared Talos settings |
| `tests/` | The test cluster, with fake values |
| `docs/` | Documentation for everyone |

### The admin repo

| Folder | What belongs there |
| --- | --- |
| `cluster/` | Where Flux starts: how Flux is set up, where this repo is, and the order things are installed in |
| `infrastructure/` | Encrypted values that this repo leaves open, such as the domain |
| `certificates/` | Who issues the certificate for the entrances, and the encrypted DNS key for it |
| `apps/` | Encrypted secrets, one folder per app instance |
| `login/` | Encrypted secrets of Authentik and its backup, and the address its messages go to |
| `monitoring/` | The encrypted addresses that the [daily health check](../reference/monitoring.md#the-daily-health-check) and [urgent alerts](../reference/monitoring.md#urgent-alerts) send to |
| `nodes/` | Encrypted Talos secrets, and addresses. The cluster never reads this folder |

### Where does a file belong?

- A secret, address or person's name goes in the admin repo, encrypted if it is a secret.
- Everything else goes here. Where it needs a private value, write a name such as `${domain}`, and add the value to the admin repo **before** merging here.

## How Flux starts

The platform admin installs the Flux Operator, and makes two secrets by hand: the cluster key and a login that can only read the admin repo. Then they apply `cluster/flux-instance.yaml` from the admin repo. Flux does the rest, in this order, except that nothing waits for the entrances:

1. **`platform-values`** decrypts the values in the admin repo's `infrastructure/`.
2. **`cert-manager`**, **`certificates`** and **`entrances`** open the [two entrances](#how-an-app-gets-its-address).
3. **`debugging-agents`** installs what debugging agents may read.
4. **`apps`** installs `infrastructure/apps/`, which finds the app files and makes a space for each app with a Flux job of its own.
5. **`app-secrets`** decrypts each app's secrets into that app's space.
6. Each app's own Flux job installs the app. An app that starts before its secrets or storage arrive waits for them.

Meanwhile, **`storage`** and **`databases`** install the folders with those names in `infrastructure/`, and **`postgres-versions`** follows `databases`. Then **`login`** installs Authentik, and **`login-secrets`** decrypts its secrets. The others don't wait for them, so a problem there doesn't stop their updates. **`monitoring`** installs `infrastructure/monitoring/` once steps 1 and 3 are done, and nothing waits for it either. **`monitoring-secrets`** then decrypts the addresses it sends to. **`game-servers`** installs `infrastructure/game-servers/` after `apps`, because the rules that `apps` installs must leave it alone first. Each game server has a job of its own after that.

A missing value stops the Flux job that needs it, with a message that names the value. It is never left empty.

## From app file to running app

A new folder in `apps/` is found by itself. Nothing else has to be edited.

1. `find-apps.yaml` finds each folder and makes a namespace with the folder's name. In it, it puts a copy of the chart in `infrastructure/apps/chart/` together with the app file. This is one of Flux's [ArtifactGenerators](https://fluxcd.io/flux/components/source/artifactgenerators/).
2. `run-apps.yaml` gives each namespace a service account for Flux, one for backups and one for restore checks, and a Flux job, here a `HelmRelease`, which installs that chart.
3. The chart checks the app file and turns it into Kubernetes files. For an app with [nightly backups](../reference/backups.md) it also makes a job, `templates/backup.yaml`, which runs in the app's space with an account that can only stop and start the app, `templates/restore-check.yaml`, whose account has no rights, and `templates/restore.yaml`, which only the [restore script](../reference/restore-script.md) starts. A mistake in the file stops only that app. The check on pull requests uses the same chart, so both give the same messages.
4. `infrastructure/login/open-apps.yaml` gives the app its address, and tells Authentik [who may open it](#what-decides-who-opens-an-app).

A folder without an app file, or with a name the platform uses, stops updates for every app. The check refuses both before they are merged.

When a folder is removed, Flux stops the app but keeps its namespace, so its data isn't deleted by mistake. The app's storage and database are marked to stay as well, and are used again if the folder comes back.

An app that isn't described by an app file, such as a [game server](../how-to/add-a-game-server.md), has its Kubernetes files written by hand. `tests/cluster/sample/` shows such an app and its space. Add `runtimeClassName: gvisor`, unless the app may run outside [the sandbox](../reference/app-rules.md#the-sandbox), because nothing adds it or checks that. In the sandbox, also mount an `emptyDir` at `/tmp` as the chart does, or files there use up the app's memory. Give every container a limit for `ephemeral-storage` as the chart does, because nothing checks that either.

## How an app gets its address

`infrastructure/entrances/` opens two entrances. Each is a [Gateway](https://docs.cilium.io/en/stable/network/servicemesh/gateway-api/gateway-api/) that Cilium answers on.

| Entrance | Names | What opens there |
| --- | --- | --- |
| Shared entrance | `<app>.<domain>` | Every app, under the name of its folder, the [start page](#how-a-game-server-starts-and-stops) of each game server, and [the login](#how-people-log-in) at `login.<domain>` |
| Admin entrance | `<tool>.admin.<domain>` | The platform admin's tools, so far `flux.admin.<domain>`, Flux's own web page, and `metrics.admin.<domain>`, `logs.admin.<domain>` and `alerts.admin.<domain>` for [measurements, logs and alerts](../reference/monitoring.md) |

- **A new app needs no DNS or certificate work.** One DNS record will cover each entrance, and one wildcard certificate covers all names on both. cert-manager gets it from the issuer in the admin repo.
- **An app can't take another app's name.** The platform makes the `HTTPRoute` that ties a name to an app, in `infrastructure/login/open-apps/`, and the app's own Flux job has no right to. For an app without an app file, it stands beside the app's space, as in `tests/cluster/sample/space/`. **Such an app has no login in front**, unless the platform admin adds one.
- **Only apps, start pages and the login open on the shared entrance.** It accepts only namespaces with the label `yggdrasil/entrance: shared`, which the platform gives to each app's space and the login has too. The admin entrance accepts only the namespaces listed in `entrances.yaml`, so add a new admin tool's namespace there.
- **The shared entrance has the same address in the cluster every time**, `10.96.0.100`. An app with its own login finds `login.<domain>` there, because it has to ask Authentik at the same name as people do.
- **Admin tools may have no login of their own.** None of them has one now, so whoever can reach the admin entrance can read them, everyone's logs included.

Nothing leads to the entrances from outside the cluster yet. Tailscale will.

Cilium looks for the kinds that describe the entrances, from the Gateway API, only when it starts. So they must be installed together with Cilium, as `tests/cluster/cluster.sh` does.

## How an app gets its database

The chart asks for a database with a `Cluster`, a kind that comes with the operator [CloudNativePG](https://cloudnative-pg.io/). Here it always means one Postgres, not several. The operator starts it in the app's space and makes its password.

- **Versions:** `infrastructure/postgres-versions/versions.yaml` lists one image for each major version. The operator uses it for every database, also one whose app was removed, and the chart uses it to refuse a version that isn't there. It has its own job, because its kind comes with the operator.
- **Operator:** it also starts a part of its own image inside every database. An update of the operator therefore restarts them all.
- **On a new cluster:** an app with a database fails until the operator is installed. Flux tries again every minute.
- **If the operator stops:** databases keep running. An app with a database gets no updates of its app file until the operator is back, because it has to approve every change to a `Cluster`.
- **If its jobs disappear:** the operator, its kinds, the version list and all databases stay.

## How people log in

People log in to [Authentik](https://docs.goauthentik.io/) at `login.<domain>`, and then see their homepage. `infrastructure/login/` installs it.

- **Access groups:** `infrastructure/login/access-groups.yaml` lists them, now `admin`, `family` and `friends`. Only `admin` has special powers. To add one that people can be invited to, add it to that file, copy `join-friends.yaml` with the new name, and add the copy to `kustomization.yaml`. Authentik reads the files a minute or two after Flux. Authentik also makes a group of its own, `authentik Admins`, for its first user.
- **Joining:** someone [joins](../how-to/join-yggdrasil.md) with an invitation, which the platform admin makes on Authentik's own page. The page that it opens decides the access group, so each group has one, such as `join-family.yaml`. There is none for `admin`. The page refuses an invitation that isn't for this group, can be used more than once or was made more than 48 hours ago. The invitation is used up when the person is saved, not when the link is opened.
- **Passkeys:** `passkeys.yaml` lets everyone log in with only a passkey. An admin can't log in without one, even with the right password. Someone in `admin` who has none can only get in with a link that is made in the cluster, which also covers the very first login.
- **Messages:** when someone joins, or an access group or a person is changed or removed by hand, the platform admin gets a message on Discord. It never names a person. Authentik doesn't say what was changed about a person, so another name for someone sends one too. Changes from Git send none, and neither do Authentik's own commands in the cluster. `group-messages.yaml` decides this, and `discord.yaml` opens the way there.
- **Removing:** a person who is deactivated or deleted can't log in, and is logged out of Authentik at once. An app that has Authentik's login page in front usually closes for them at once too. Authentik passes on one change at a time, so this can take some minutes after it started or after an app file changed. If Authentik restarts in those minutes, the app can stay open for up to a day. An app with its own login can stay open until its own session ends. Mealie's ends after 48 hours without use, but is renewed while they use it, so the platform admin also deletes them in Mealie. To cut someone off at once, the platform admin also ends their Tailscale access.
- **Members:** the platform admin can also put people in a group on Authentik's own page. Git never says who is in one, because Authentik would then replace the others.
- **Homepage:** it shows only the apps that a person's groups may open. An app without a group is closed to everyone. It can take a minute before a change of someone's groups shows, and a few minutes for a change of an app's groups. That is only the list: who can open an app doesn't wait for it.
- **Settings:** a few of Authentik's settings are only in its database, such as the one that closes an app without a group. The step `settings` in `authentik.yaml` sets them every time Authentik starts, and reads the files above, so a change on its own page doesn't last.
- **Pictures:** uploading them is off, because Authentik has no storage outside its database. An app's icon can be a link.
- **Database:** it has [a Postgres of its own](../adr/0002-one-postgres-per-app-instance.md) in the same space. If that stops, nobody can log in.
- **Backup:** every night at 01:15 UTC, while it stays up, because Postgres copies a database [as it is at one moment](https://www.postgresql.org/docs/current/app-pgdump.html). It uses the same store, scripts and weekly check as [the backups of apps](../reference/backups.md), and the platform admin puts one back with the same [restore script](../reference/restore-script.md), as `login`.
- **Rules:** `refuse-unsafe.yaml` and `keep-apart.yaml` below cover it as if it were an app. It reaches only its database, the apps that have it in front, and Discord.
- **First login:** the user `akadmin` may change everything in Authentik. Its password comes from the admin repo, because otherwise the first visitor could choose one. It isn't enough to log in, so the platform admin first makes a passkey.

### What decides who opens an app

`infrastructure/login/open-apps.yaml` puts all app files together in one chart, `open-apps/`. For each app it makes the name on the shared entrance and what Authentik must know, as one [blueprint](https://docs.goauthentik.io/customize/blueprints/) for all apps:

| `login` in the app file | Where the app's name leads | Who checks the access groups |
| --- | --- | --- |
| Left out | To Authentik. It shows its login page, and passes on to the app what comes from people who may open it. This is Authentik's [proxy provider](https://docs.goauthentik.io/add-secure-apps/providers/proxy/), in its built-in outpost. | Authentik, for every page |
| `built-in` | To the app, which sends people to Authentik and gets back who they are, with [OpenID Connect](https://docs.goauthentik.io/add-secure-apps/providers/oauth2/). | Authentik, when someone logs in |

- **Closed unless opened:** an app gets no name before this chart knows it, and until Authentik has read the blueprint, nobody can log in to it. If Authentik stops, the apps behind it can't be opened.
- **One rule per app:** it lets in the platform admin and the people in the app's access groups. Every change replaces the whole rule, so a group that is taken out loses its access. A rule that someone adds on Authentik's own page can only close the app further. Don't change the rules from this chart there, because the next change of an app file puts them back.
- **An app that gets its own login** opens only once it runs with it. Until then, its name leads nowhere, because the old app would let everyone in.
- **How fast:** Authentik reads a change a minute or two after Flux. Someone who leaves an access group keeps an app that they had open for up to a day, because Authentik checks the groups again only then or when they log in again.
- **The password of a built-in login** is made in the cluster the first time, in the secret `login` in the app's space. The job that makes it can't read the app's other secrets.
- **A removed app** is removed from Authentik too. The chart finds it because its space stays when its app file is gone.
- **Network:** the app's label `yggdrasil/login` decides whether Authentik can connect to the app, or the app to Authentik.

## How a game server starts and stops

Players start a game on its start page, `<name>.<domain>`. It stops by itself when nobody has played for an hour. Only one game runs at a time. [Sablier](https://sablierapp.dev/) does this, in `infrastructure/game-servers/`. It starts a game by asking Kubernetes for one copy of it, and stops it by asking for none.

- **Who may start it:** `start-pages.yaml` lists the access groups of each game. `infrastructure/login/open-apps.yaml` treats a start page like an app with Authentik in front, and Authentik checks the groups.
- **The start page** is one small web server for all games. It takes the game's name from the address that Authentik checked, and passes on nothing else, so nobody can ask for another game or a longer time.
- **Each time the page opens**, the game starts or gets another hour. It loads again by itself only while the game starts, so a page that is left open doesn't keep the game running.
- **While someone plays**, a small script beside the game asks Sablier to wait. Sablier can't see players itself.
- **One at a time:** each game names all the others. While one runs, the page of another says that it can't start and why.
- **If Sablier restarts**, a game that runs keeps running and gets another hour. Sablier answers only once it has found out which games run. Until then, the start page asks people to try again in a minute. It doesn't see a game that was still starting.
- **Flux and the backup** leave a stopped game stopped. Git doesn't say how many copies run, and the backup starts only what it stopped itself.
- **During a backup** of a running game, its start page can start it again too early. Don't open it then. Another game can start meanwhile too, because this one is stopped.
- **If two games run after all**, because of the backup or a restart of Sablier, Sablier stops both and then starts one again.
- **What it can change:** it sees the names and settings of all apps, because it has no narrower way to find games. It can only start and stop, and only in a space that gives it the role `start-game-server`.
- **Who can reach it:** only the start page, and pods with the label `yggdrasil/asks-sablier: "true"` in the space of a game. Any of those can ask for any game.

[Add a Game Server](../how-to/add-a-game-server.md) says what a game's files need.

## What an app's Flux job can reach

Each app has its own namespace, with its own Flux job and its own copy of what it installs. The job:

- reads values and secrets only from its own namespace. It can't ask for the platform's by name.
- changes things only in its own namespace, because it uses a service account that has no rights elsewhere. The role `app-job` in `infrastructure/apps/app-job.yaml` lists the few kinds of files it can install, so add a kind there if an app needs it. The roles `app-internet` and `app-database` beside it are only for apps with an app file. With the last one, the job can make and change a database, but not delete it. It can't make Flux jobs or sources, because those could reach further. The only right it can hand out is to let debugging agents read its own logs, and `log-access.yaml` refuses the rest
- can't use the admin repo as a source

This depends on `multitenant: true` in `cluster/flux-instance.yaml`, which turns on [Flux's lockdown](https://fluxcd.io/flux/installation/configuration/multitenancy/).

## What keeps apps apart

Three files in `infrastructure/apps/` keep them apart. The first two apply to every namespace except the platform's own. They also cover a new namespace, and one for an app without an app file:

- **`refuse-unsafe.yaml`** makes Kubernetes refuse what breaks the [Rules for Apps](../reference/app-rules.md#what-is-refused). It is a [ValidatingAdmissionPolicy](https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/), so nothing extra runs. The check on pull requests reads the same file. When a rule is added, an app that breaks it keeps running until it is changed or Kubernetes has to start it again.
- **`keep-apart.yaml`** makes Cilium close the network. An app can only use the cluster's DNS, to find names in the cluster, and only the entrances, and Authentik if it is in front of the app, can connect to it. It can't use the entrances itself, because they lead to other apps. The exception is the way to Authentik for an app with its own login. The chart adds a rule of Cilium's for the internet names in the app file. Whatever a rule opens, the home network, the machines, the cluster's controls and the DNS ports of other servers stay closed. The nightly backups, weekly restore checks and restores have rules of their own in `backup-access.yaml`, because their stores can be in the home network. `refuse-unsafe.yaml` refuses Kubernetes' own network rules and open ports on the machine.
- **`keep-databases-apart.yaml`** does the same for databases, which `keep-apart.yaml` leaves out because each of them has to reach the cluster's controls. That and the operator is all it opens. The chart lets in what has the label `yggdrasil/uses-database: "true"` in the same space: the app, its backup and a restore. It also refuses an app that uses the service account of a database.

The chart also puts each app in [the sandbox](../reference/app-rules.md#the-sandbox), gVisor, unless its app file says why not. `sandbox.yaml` in the same folder names it, and the [settings of the machines](../reference/machine-file.md#the-sandbox) install it. It only adds a wall between the app and the machine: the files above apply on both sides of it. Databases, backups and restores run outside it, because the platform chooses their images.

Only the Flux job of an app with an app file may make Cilium's rules, because the chart decides what is in them. It keeps that right when the app's folder is removed, so delete the RoleBindings `flux-internet` and `flux-database` before the same space gets an app written by hand. Delete an old database there too, because the new app could read its password. For an app written by hand, the platform admin writes one beside the app's space, like the one in `infrastructure/apps/chart/templates/internet.yaml`.

Kubernetes can always connect to an app on the same machine, because it has to see whether the app is ready.

The first two files name the platform parts that they leave alone, now `kube-system`, `flux-system`, `databases`, `storage`, `cert-manager`, `entrances` and `monitoring`. `keep-apart.yaml` also leaves out every pod with the service account `sablier`, which has to reach the cluster's controls. An app can't make a service account, so only `game-servers` has one with that name. Add a platform part only if it can't work otherwise, and everywhere the names are listed. No app may have that name, so `find-apps.yaml` and `scripts/app-files.py` must refuse it too.

## Technology Stack

| Area | Technology | Purpose |
| --- | --- | --- |
| Operating system | Talos Linux | Runs Kubernetes and nothing else |
| Network | Cilium | Connects apps and keeps them apart |
| Entrances | Cilium's Gateway API, cert-manager | Leads each name to its app, with one certificate |
| Sandbox | gVisor | Keeps apps away from the machine's own Linux |
| Storage | OpenEBS LVM | Gives each app volumes of a fixed size |
| Login and homepage | Authentik | Knows who people are and which apps they may open |
| Databases | CloudNativePG | Runs a Postgres for each app that needs one |
| Game servers | Sablier | Starts a game from a web page, and stops it when nobody plays |
| Measurements and logs | VictoriaMetrics, VictoriaLogs | Shows the platform admin what the machine and each app do |
| Urgent alerts | vmalert, Alertmanager | Tells the platform admin on Discord what can't wait |
| GitOps | Flux, installed by the Flux Operator | Makes the cluster match Git |
| Updates | Renovate | Opens a pull request for each new version |
| Secrets | sops with age | Keeps secrets encrypted in the admin repo |
