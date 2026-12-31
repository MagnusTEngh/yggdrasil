---
what: What an app owner can choose for backups, how long they are kept, how they are checked and how to ask for a restore
when: you add an app, want data back, or need to know how long deleted data survives
---

# Backups

!!! warning "Only runs on the test cluster so far"
    The nightly backup, its weekly check and restores work there. The real store isn't set up yet.

## Choices

Every app instance states one of these. Without it, the checks on the pull request fail.

| Choice | Meaning |
| --- | --- |
| Nightly | Files and database are backed up every night. The [app file](app-file.md#backup) shows how to write it. |
| None | Nothing is backed up. A written reason is required, such as "can be downloaded again". |

An app with nightly backups can also have a second copy in another store, such as a machine outside the cluster. It is off by default, and the platform admin sets it up.

## During the backup

The app stops at night while its files and database are copied, so that its files and database match. That usually takes a few minutes, and longer the first time. An app stays up only if it has a proven safe way to be copied while running, written in its app file.

1. Between 00:00 and 01:00 UTC, always at the same minute for the same app, the backup looks for mistakes, such as a wrong password, a store that can't be reached or a database that doesn't answer. If it finds one, the app isn't stopped.
2. The app stops, its files and database are copied, and it starts again. The database itself keeps running. An app that was already stopped stays stopped.
3. Old backups are removed, the second copy is made, and the platform admin's monitoring is told that it worked.

If something fails, the app starts again and the backup is tried once more. Each try gets at most 50 minutes, so that everything is done by 03:00 UTC, when [app updates](updates.md) start to merge. If the machine loses power, the app is started when it is back, and the backup is tried again, even if that is after 03:00. If that try is cut off too, the app stays stopped until the next night or until the platform admin starts it.

## How long backups are kept

- One per day for the last 7 days.
- One per week for the last month.
- One per month for the last 6 months.

Data you delete in an app disappears from the backups after about seven months: six months of backups, and 30 days before the store erases them.

## Who can read them

Backups are encrypted before they leave the cluster, so the company storing them cannot read them. The platform admin can.

## Setup

The platform admin adds the store and each app's password to the admin repo: [Set Up an App's Backup](../how-to/set-up-an-app-backup.md). Without a password, the app runs, but its backups fail.

## Checks

Every Sunday from 03:00 UTC, the newest backup of each app is restored into a temporary space, one app at a time. The app keeps running and doesn't notice. The check can reach only the backup store, and what it restored is deleted when it ends.

It fails if:

- the backup can't be opened, or any part of it is missing or damaged
- the file that the [app file](app-file.md#backup) names isn't there
- the database doesn't load into an empty Postgres, or the table that the app file names is missing or has no rows
- the machine's own part of the disk has too little room. That is [a fifth of the disk](machine-file.md), apart from the apps' storage, and a fifth of it must stay free. So on a disk of 512 GB, an app with more than about 80 GB can't be checked. A database counts about three times, for its copy and the Postgres that loads it
- it takes longer than two hours

A failed check is tried once more. The platform admin will get a message about it once alerts are built, and can already [look it up](monitoring.md#look-something-up). To run a check now, see [Set Up an App's Backup](../how-to/set-up-an-app-backup.md#try-the-restore-check).

The second copy isn't checked. Twice a year, the platform admin also restores one app fully, as a [temporary copy](restore-script.md#a-temporary-copy) beside the real one, and opens it.

## Getting data back

The app owner asks the platform admin, who uses the [restore script](restore-script.md). The app's files and database go back together to one night, and everyone using the app loses what they added since. The app is stopped meanwhile, and other apps don't notice. Its old data is kept until the platform admin confirms, after checking with the app owner, that the restored app works. Up to 24 hours can be lost even with the newest backup. Bringing back a single deleted item is not promised.

## When an app is removed

The newest backup is kept for three months after the app's data is deleted, or deleted at once if the app owner asks. The steps are in [Remove an App](../how-to/remove-an-app.md).
