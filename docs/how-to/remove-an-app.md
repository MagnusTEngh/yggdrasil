---
what: How to remove an app instance, its files, database and backups, and why the data is deleted by hand
when: an app instance is no longer wanted, or files, a database or a backup were left behind by a removed app
---

# Remove an App

Removing an app instance's folder stops the app but keeps its files and database for 30 days. A mistaken merge can therefore be undone without losing data. Deleting the files and database, and later the backups, are separate steps that only the platform admin can do.

!!! warning "Only tried on the test cluster so far"
    There is no real backup store yet. The commands for backups will be added when there is.

## Stop the app

1. If the app owner didn't ask for this, give them 14 days' notice. An app that harms others or is a security risk can be stopped at once.
2. Ask the app owner whether they want a copy of their data, and give it to them first.
3. Open a pull request that deletes the app instance's folder in `apps/`.
4. When the platform admin has merged it, check that the app no longer opens. Its files and database are still there. The database keeps running and still uses its memory.
5. The platform admin sets a reminder for 30 days later.

To undo this, put the folder back. The app then uses the same files and database again.

## Delete the files and database

This cannot be undone, except by restoring a backup while one still exists. Only the platform admin can do it, after 30 days or earlier if the app owner asks.

1. Check with the app owner that the data is no longer needed.
2. Check the name of the app instance. Two instances of the same app have separate files and databases.
3. Check that the app has stopped. This should say `No resources found`:

    ```bash
    kubectl -n <name> get pods -l app=<name>
    ```

    Don't go on while it still runs. A deletion can't be taken back, and would erase the files the next time the app restarts.

4. List the app instance's storage. There is one line for each folder it saved, so `/app/data` is called `app-data`. The one called `database-1` belongs to the database:

    ```bash
    kubectl -n <name> get pvc
    ```

5. Delete the files. Repeat this for each line except `database-1`. It says `deleted` when it is done:

    ```bash
    kubectl -n <name> delete pvc <folder>
    ```

6. Delete the database, if it has one. This also deletes its storage and its password:

    ```bash
    kubectl -n <name> delete clusters.postgresql.cnpg.io database
    ```

    It says `deleted` at once, and the rest follows within a minute. The admin repo's guide `delete-a-database.md` also covers a database whose app stays.

7. Check that the storage has been freed. This should print nothing:

    ```bash
    kubectl get pv | grep " <name>/"
    ```

8. Remove the app instance's secrets from the admin repo, but keep its backup password. Without it, the backup cannot be opened.

## Delete the backups

The nightly job is gone, so nothing removes this app's old backups by itself. Only the platform admin can do these steps. If the app owner asked for everything to be deleted right away, skip to step 4.

1. Check that the newest backup opens, using the app instance's backup password.
2. Delete all its other backups.
3. Set a reminder for three months later, and stop here until then.
4. Check the name of the app instance again. This cannot be undone.
5. Sign in to the backup store with the platform admin's own login. The cluster's login can only hide files, not erase them.
6. Delete the app instance's whole folder, including hidden and old versions.
7. If the app had a second copy outside the cluster, delete it there too.
8. Check that nothing with the app instance's name is left in the store.
9. Remove its backup password from the admin repo, and tell the app owner that the data is gone.
