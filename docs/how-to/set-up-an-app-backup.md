---
what: How the platform admin sets up the backup store, an app's own password and its second copy, and tries a backup and a restore check
when: an app gets nightly backups, its backup or restore check fails, or the address of a backup store changes
---

# Set Up an App's Backup

The platform admin does this in the admin repo. [Backups](../reference/backups.md) explains what happens each night.

!!! warning "Only tried on the test cluster so far"
    The real store isn't set up yet.

## Once: name the stores

Add these to `platform-values`. Backups can't connect to anything else, apart from the cluster itself.

| Value | What it is |
| --- | --- |
| `backup_store` | The name of the store, such as `s3.example.com`. Without it, no app gets updates, not even one without backups |
| `backup_second_store` | The name of the store for second copies. Leave it out if no app has one |
| `backup_ping` | The name of the machine that hears of each success. Leave it out if nothing listens |

## For each app

1. Add a secret named `backup` beside the app's other secrets, before its app file with `nightly` is merged:

    | Value | What it is |
    | --- | --- |
    | `RESTIC_REPOSITORY` | The app's own folder in the store, such as `s3:https://s3.example.com/bucket/<name>`. It must end with the app instance's name |
    | `RESTIC_PASSWORD` | A new random password, used only for this app instance. Without it, nobody can open the backups |
    | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | The cluster's login to the store |
    | `PING_URL` | An address that is opened after each success. Leave it out if nothing listens |
    | `SECOND_REPOSITORY`, `SECOND_PASSWORD` | The same for the second copy, if the app has one, such as `rest:https://backup.example.com/<name>`. A second store with S3 support must accept the same login as the first |

    The app itself can't read this secret.

2. When the app file is merged, try a backup without waiting for the night. The app stops for a moment, as it would at night:

    ```bash
    kubectl -n <name> create job try-backup --from=cronjob/backup
    kubectl -n <name> get job try-backup --watch
    ```

    The status becomes `Complete` when it worked. If it becomes `Failed`, the log says why:

    ```bash
    kubectl -n <name> logs --selector job-name=try-backup --all-containers --tail=-1
    ```

3. Remove the job again. It says `deleted`:

    ```bash
    kubectl -n <name> delete job try-backup
    ```

## Try the restore check

This restores the app's newest backup into a temporary space, as happens every Sunday. The app keeps running:

```bash
kubectl -n <name> create job try-restore --from=cronjob/restore-check
kubectl -n <name> get job try-restore --watch
```

The status becomes `Complete` when it worked. If another app is being checked, it waits for that first. The log says what was found, or what is wrong:

```bash
kubectl -n <name> logs --selector job-name=try-restore --all-containers --tail=-1
```

Remove the job again. It says `deleted`:

```bash
kubectl -n <name> delete job try-restore
```

## Open a backup elsewhere

[restic](https://restic.readthedocs.io/) makes the backups, so any computer with restic and these values can open them. The app's folders are in `/files`. Its database is in `/database/app.dump`, which [`pg_restore`](https://www.postgresql.org/docs/current/app-pgrestore.html) of the same Postgres version or a newer one can read.

To put a backup back in the cluster, use the [restore script](../reference/restore-script.md).
