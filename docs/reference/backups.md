---
what: What an app owner can choose for backups, how long they are kept, how they are checked and how to ask for a restore
when: you add an app, want data back, or need to know how long deleted data survives
---

# Backups

!!! warning "Only runs on the test cluster so far"
    The nightly backup of files works, with everything under [During the backup](#during-the-backup), [How long backups are kept](#how-long-backups-are-kept) and [Set up an app's backup](#set-up-an-apps-backup). Databases, the weekly check and the real store aren't built yet.

## Choices

Every app instance states one of these. Without it, the checks on the pull request fail.

| Choice | Meaning |
| --- | --- |
| Nightly | Files and database are backed up every night. The [app file](app-file.md#backup) shows how to write it. |
| None | Nothing is backed up. A written reason is required, such as "can be downloaded again". |

An app with nightly backups can also have a second copy in another store, such as a machine outside the cluster. It is off by default, and the platform admin sets it up.

## During the backup

The app stops at night while its files are copied, so that its files and database match. That usually takes a few minutes, and longer the first time. An app stays up only if it has a proven safe way to be copied while running, written in its app file.

1. Between 00:00 and 01:00 UTC, always at the same minute for the same app, the backup looks for mistakes, such as a store that can't be reached. If it finds one, the app isn't stopped.
2. The app stops, its files are copied, and it starts again. An app that was already stopped stays stopped.
3. Old backups are removed, the second copy is made, and the platform admin's monitoring is told that it worked.

If something fails, the app starts again and the backup is tried once more. Each try gets at most 50 minutes, so that everything is done by 03:00 UTC, when [app updates](updates.md) start to merge. If the machine loses power, the backup is tried again and the app is started when it is back, even if that is later.

## How long backups are kept

- One per day for the last 7 days.
- One per week for the last month.
- One per month for the last 6 months.

Data you delete in an app disappears from the backups after about seven months: six months of backups, and 30 days before the store erases them.

## Who can read them

Backups are encrypted before they leave the cluster, so the company storing them cannot read them. The platform admin can.

## Set up an app's backup

The platform admin does this in the admin repo, before an app file with `nightly` is merged. Without it, the app runs, but its backups fail.

1. Give the names that backups may connect to in `platform-values`. They can't reach anything else:

    | Value | What it is |
    | --- | --- |
    | `backup_store` | The store, such as `s3.example.com` |
    | `backup_second_store` | The store for second copies. Leave it out if no app has one |
    | `backup_ping` | The machine that hears of each success. Leave it out if nothing listens |

2. Add a secret named `backup` for the app, beside its other secrets:

    | Value | What it is |
    | --- | --- |
    | `RESTIC_REPOSITORY` | The app's own folder in the store, such as `s3:https://s3.example.com/bucket/<name>`. It must end with the app instance's name |
    | `RESTIC_PASSWORD` | A password used only for this app instance. Without it, nobody can open the backups |
    | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | The cluster's login to the store |
    | `PING_URL` | An address that is opened after each success. Leave it out if nothing listens |
    | `SECOND_REPOSITORY`, `SECOND_PASSWORD` | The same for the second copy, if the app has one, such as `rest:https://backup.example.com/<name>`. A second store with S3 support must accept the same login as the first |

3. Try it without waiting for the night. The app stops as it would at night:

    ```bash
    kubectl -n <name> create job try-backup --from=cronjob/backup
    kubectl -n <name> logs --follow job/try-backup --all-containers
    ```

    `kubectl -n <name> get job try-backup` says `Complete` when it worked.

[restic](https://restic.readthedocs.io/) makes the backups, so any computer with restic and these values can open them. The app can't read this secret.

## Checks

The weekly check isn't built yet. Every week, the newest backup of each app is restored into a temporary, closed-off space. The database must load, and one thing the app names must be there, such as "at least one recipe". The app itself is not started. Twice a year, the platform admin also restores one app fully and opens it.

## Getting data back

The app owner asks the platform admin. The app's files and database go back together to one night, and everyone using the app loses what they added since. Up to 24 hours can be lost even with the newest backup. Bringing back a single deleted item is not promised.

## When an app is removed

The newest backup is kept for three months after the app's data is deleted, or deleted at once if the app owner asks. The steps are in [Remove an App](../how-to/remove-an-app.md).
