---
what: The script that restores an app from its backups or opens a temporary copy of it, what it does to the app's old data and what each error means
when: you restore an app, test a backup by opening it, change the restore script, or a restore failed
---

# Restore Script

`scripts/restore.py` restores one app from its [backups](backups.md). The platform admin runs it on their own computer, where `kubectl` is connected to the cluster. The steps around it, such as telling the app owner, are in the admin repo.

```bash
nix develop -c scripts/restore.py list <name>
nix develop -c scripts/restore.py start <name> [--backup <id>]
nix develop -c scripts/restore.py finish <name>
nix develop -c scripts/restore.py undo <name>
nix develop -c scripts/restore.py copy <name> [--backup <id>]
nix develop -c scripts/restore.py remove-copy <name>
```

`<name>` is the app instance's folder name, or `login` for [Authentik](../explanation/architecture.md#how-people-log-in), which can't have a temporary copy. An app needs a [nightly backup](app-file.md#backup) in its app file. Without `--backup`, the newest backup is used. `list` shows the IDs of the others.

## A restore

| Command | What it does |
| --- | --- |
| `start` | Stops the app, puts its files and database aside, restores both from the same night, and starts the app. It first checks that the backup opens and that there is enough room. Only this app stops. |
| `finish` | Deletes the old data. Run it once the restored app works. After that, `undo` can't bring it back. |
| `undo` | Brings the old data back, and deletes what was restored, with everything people added since. It also works after a restore that failed or was cut off. |

- **Old files** stay on their own volume, and the app gets a new one of the same size. Until `finish`, both take up space on the disk.
- **The old database** stays in the same Postgres, under the name `old`. If its storage has too little room for both, the script says so before it stops the app.
- **The nightly backup** is paused until the app has started again.

## A temporary copy

`copy` restores the app in a space of its own, `<name>-copy`, beside the real one. It uses the app file, the chart and the Postgres versions from your copy of this repo, so update that to `main` first. Use `--apps <folder>` if the app file isn't in `apps/`.

The script prints the command that opens the copy at `http://localhost:8080`, only on your computer. The command leads to a small helper, `open`, because `kubectl` can't open an app in [the sandbox](app-rules.md#the-sandbox) itself. The copy differs from the real app:

- It can't reach the internet, so that it sends nothing a second time.
- It has the app's own secrets, but its address is `http://localhost:8080`. A login through another website, Authentik included, doesn't work.
- It isn't backed up, and Flux doesn't know about it. It uses as much memory and storage as the real one until `remove-copy` deletes it.

An app with a Postgres outside the cluster can't have a copy, because that isn't in its backups.

## Errors

| What you see | What it means |
| --- | --- |
| `has no nightly backup, or isn't an app from an app file` | The name is wrong, or the app file says `none`. An app whose folder was removed must be put back first. |
| `the old data of an earlier restore is still there` | Run `finish` or `undo` first, so that no old data is lost. |
| `finish already deleted some of the old data` | `finish` was cut off. Run it again. It is too late for `undo`. |
| `runs now. Try again when it is done` | A backup or restore of this app is running. |
| `the database's storage has … MB free` | Write a larger `database.storage` in the app file, or for the login in `infrastructure/login/database.yaml`, and wait until Flux has installed that. It can't be made smaller again. |
| `the disk has … MB left for storage` | There is no room for a second set of volumes. Delete what [removed apps](../how-to/remove-an-app.md) left behind, or a temporary copy. |
| `The restore isn't done, and nothing is lost` | The reason is above it. The app is stopped. Run `undo`, and then `start` again if you want. |
| `the database of … doesn't run` | Postgres itself is broken, so its data can't be put aside this way. The admin repo's guide says what to do. |
| `is an app of its own, not a temporary copy` | An app has the name that the copy would have. The script leaves it alone. |
