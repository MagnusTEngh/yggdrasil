---
what: How to remove an app instance, and why its database stays until it is deleted by hand
when: an app instance is no longer wanted, or a database was left behind by a removed app
---

# Remove an App

Removing an app instance's folder stops the app but keeps its database. A mistaken merge can therefore be undone without losing data. Deleting the database is a separate step that only the platform admin can do.

!!! warning "Not built yet"
    Yggdrasil is still being planned. The exact commands will be added when the first app runs.

## Stop the app

1. Ask the app owner whether they want a copy of their data, and give it to them first.
2. Open a pull request that deletes the app instance's folder in `apps/`.
3. When the platform admin has merged it, check that the app no longer opens. Its database is still there.

To undo this, put the folder back. The app then uses the same database again.

## Delete the database

This cannot be undone, except by restoring a backup while one still exists. Only the platform admin can do it.

1. Check with the app owner that the data is no longer needed.
2. Check the name of the app instance. Two instances of the same app have separate databases.
3. Delete the database and its storage by hand.
4. Check that the storage has been freed.
5. Remove the app instance's secrets from the admin repo.
