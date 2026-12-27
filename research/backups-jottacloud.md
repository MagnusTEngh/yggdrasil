# Nightly encrypted backups to Jottacloud

Ticket: #12

## Answer

Use restic for everything, sent through one small in-cluster rclone gateway that alone holds the Jottacloud login.

- **Volumes:** a nightly restic CronJob per service, from one shared template.
- **Postgres:** a nightly `pg_dump` per app database, stored by the same job. This fits the 24-hour loss target and needs no S3.
- **etcd:** a nightly Talos snapshot, stored the same way.
- **Checks:** a weekly job really restores each backup into scratch space.

Settle one thing first: Jottacloud Personal is for personal content only, and an app shared by 20 to 30 people is a grey area.

## Options

| Option | Fits now? | Why |
| --- | --- | --- |
| restic CronJobs via rclone gateway | **Yes, recommended** | One tool and one pattern for volumes, dumps and etcd. We maintain a short script. |
| VolSync (restic) via the same gateway | Yes, good second choice | Declarative volume backups and restores. Adds an operator, and dumps, etcd and restore checks still need jobs. |
| rclone directly in each job | No | Every job needs its own login and writable token storage. |
| CloudNativePG Barman Cloud plugin | Not now | Gives point-in-time restore, but needs S3-style storage and cert-manager. |
| CloudNativePG volume snapshots | No | Needs snapshot-capable storage. |
| `rclone serve s3` in front of Jottacloud | No | rclone calls it experimental. |

## Findings

Versions seen: restic 0.20.0, rclone 1.76.1, VolSync 0.17.0, CloudNativePG 1.31.0, Barman Cloud plugin 0.16.0, Talos docs 1.14.

### Jottacloud login

- Each token refresh replaces the refresh token. Reusing an old one invalidates the whole login ([rclone](https://rclone.org/jottacloud/)).
- So never share one copied config between two places. Separate logins are fine, each made from its own single-use personal login token ([rclone](https://rclone.org/jottacloud/)).
- The rclone config file must be writable, because tokens are saved in it ([rclone](https://rclone.org/docs/#config-string)). A read-only Kubernetes Secret will therefore not work on its own.
- **Design (inferred):** run one gateway pod with its config on a small volume and never two copies at once. The Git secret only seeds the first start. If the login breaks, a person must generate a new token.

### The gateway

- `rclone serve restic` offers any rclone remote over restic's REST protocol. It supports several users, and `--private-repos` limits each to its own path ([rclone](https://rclone.org/commands/rclone_serve_restic/)).
- restic encrypts before sending, so neither the gateway nor Jottacloud can read the data ([restic](https://restic.readthedocs.io/en/stable/030_preparing_a_new_repo.html)).
- Give each service its own repository, user and password. That makes single-app restore simple.
- rclone deletes go to Jottacloud's trash for 30 days by default ([rclone](https://rclone.org/jottacloud/#deleting-files)). Leave `--jottacloud-hard-delete` off, for a 30-day undo if an app is compromised (inferred).

### Volumes

- local-path-provisioner creates plain `hostPath` or `local` volumes and ignores size limits ([README](https://github.com/rancher/local-path-provisioner#readme)). The README describes no snapshot or clone feature.
- VolSync can copy by clone, by snapshot, or `Direct` from the live volume ([VolSync](https://volsync.readthedocs.io/en/stable/usage/restic/index.html)). Only `Direct` fits local-path.
- Reading a live volume can catch a file half-written. Services using SQLite or similar should be stopped briefly, or use the app's own export (inferred).

### Postgres

- CloudNativePG says `pg_dump` is "not suitable for business continuity" and does not manage it ([docs](https://cloudnative-pg.io/documentation/current/backup/)). Its physical backups go to object storage or volume snapshots.
- We accept that because up to 24 hours of loss is agreed. We give up point-in-time restore.
- Physical recovery always creates a new cluster, never restores in place ([docs](https://cloudnative-pg.io/documentation/current/recovery/)). With a shared Postgres, a per-database dump is the easier way to restore one app.
- `pg_dump` skips roles, so also run `pg_dumpall --globals-only` ([PostgreSQL](https://www.postgresql.org/docs/current/app-pg-dumpall.html)), or let Git recreate them.
- restic's `--stdin-from-command` cancels the snapshot if the dump fails. Plain piping hides the failure ([restic](https://restic.readthedocs.io/en/stable/040_backup.html)).

### Restore and checks

To restore one app: stop it, restore its volume or run `pg_restore` on its database, then start it.

- `restic check --read-data-subset=1/5` verifies a fifth of the stored data per run ([restic](https://restic.readthedocs.io/en/stable/045_working_with_repos.html)).
- That proves the files are intact, not that the app works. The weekly job should also restore the newest snapshot, load dumps into a throwaway Postgres, and run a simple query.
- Fail the check if the newest snapshot is older than about 26 hours.

### Limits and terms

- Personal has no storage cap, but uploads slow down above 5 TB. Downloads do not ([Jottacloud](https://docs.jottacloud.com/en/articles/3271114-reduced-upload-speed)).
- Personal covers non-commercial, personal content only ([Jottacloud](https://docs.jottacloud.com/en/articles/1359756-what-and-how-much-data-can-i-store-on-the-personal-subscription)).
- Jottacloud may limit bandwidth and API calls, and may cancel accounts for excessive use ([terms](https://docs.jottacloud.com/en/articles/1372744-jottacloud-terms-conditions)). Limit rclone's bandwidth and stagger jobs.

### Talos etcd

- `talosctl etcd snapshot` takes the snapshot, and `talosctl bootstrap --recover-from` restores it. Sidero says this matters even more with one control plane node ([Talos](https://docs.siderolabs.com/talos/v1.14/build-and-extend-talos/cluster-operations-and-maintenance/disaster-recovery)).
- A pod can be allowed only the `os:etcd:backup` role, in chosen namespaces ([access](https://docs.siderolabs.com/kubernetes-guides/advanced-guides/talos-api-access-from-k8s), [roles](https://docs.siderolabs.com/talos/v1.15/security/rbac)).
- Sidero's `talos-backup` tool pushes to S3 and only has beta releases ([README](https://github.com/siderolabs/talos-backup#readme)). Use `talosctl` plus restic instead.
- If the disk dies, rebuild from Git and restore app data. A restored etcd would point at volumes that no longer exist (inferred). The snapshot mainly helps when etcd breaks but the disk survives.
- Keep the machine config, Flux decryption key, restic passwords and Jottacloud login **outside** the cluster.

## Unconfirmed

- Nothing here was run. Test restic through the gateway to Jottacloud, including an overnight token refresh and a gateway restart.
- rclone says its Jottacloud login notes are based on observation, as no official documentation exists.
- The terms, as read, neither allow nor forbid third-party tools such as rclone.
- The exact speeds above 5 TB are published only as an image and were not read.
- Whether trash counts towards the 5 TB is only implied: Jottacloud suggests emptying it to avoid the slowdown.

## Questions this leaves

1. Is Jottacloud Personal acceptable for shared apps, or should they use another plan or provider? Asking Jottacloud support would settle it.
2. Are a few minutes of nightly downtime fine for apps without a safe live export?
3. How long should backups be kept? Suggested: 7 daily, 4 weekly, 6 monthly.
4. Is one off-site copy enough at first? There is no second local copy until more hardware arrives.
5. Backups come before monitoring in the build order. Where should failure alerts go until then?
6. Where will the out-of-cluster recovery keys live?
