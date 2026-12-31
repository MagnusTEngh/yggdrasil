---
what: How to rebuild Yggdrasil or get people's data out after a total loss
when: the cluster or its disk is gone, or the platform admin is unavailable for a long time
---

# Recover Yggdrasil

This guide is for whoever opens the recovery copy, including someone who has never run Yggdrasil. The exact commands, accounts and addresses are in the recovery guide in the admin repo.

!!! warning "Not tested yet"
    Yggdrasil is still being planned. This guide must be tested with one full rebuild before the first friend's data goes in.

## Before you start

You need:

- the recovery copy
- a computer you trust
- for a rebuild, a machine that can run the cluster

You will be able to read everyone's data. Open only what you need.

## Open the admin repo

1. Follow the first page of the recovery copy to sign in to the accounts it lists.
2. Download the admin repo, Mímisbrunnr, from GitHub. If the GitHub account is gone, use the copy in the off-site backup.
3. Open the recovery guide in the admin repo. Use the admin key to unlock the encrypted files, as it describes.

## Choose what to do

- **People only need their data back:** continue with [Get data out](#get-data-out). No cluster is needed.
- **Yggdrasil should run again:** continue with [Rebuild the cluster](#rebuild-the-cluster).

## Get data out

1. Find the app instance's backup password in the admin repo.
2. Restore its newest backup to your computer.
3. Check that the files open, then give each person only their own data.

## Rebuild the cluster

1. Set up the machine with the settings from this repo and the machine secrets from the admin repo.
2. Start the cluster and install Flux.
3. Add the cluster key and the key that lets Flux read the admin repo. Flux then installs everything else. If [the login](../explanation/architecture.md#how-people-log-in) doesn't start, the hash of its first password is too old. The admin repo describes how to make a new one.
4. Restore the data of the login and each app instance from its newest backup, with the [restore script](../reference/restore-script.md).
5. Point the DNS records at the new Tailscale addresses of the shared entrance, the admin entrance and any game servers.
6. Send everyone new share links, because the old links lead to the lost cluster.
7. Open one app from another person's device to check that it works.

## Afterwards

- Make a new recovery copy and seal it.
- If someone may have seen the old one, replace the keys and every password they could open. The admin repo describes how.
