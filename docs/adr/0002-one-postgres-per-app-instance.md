---
what: Why every app instance that needs Postgres gets its own instead of sharing one
when: you give an app a database, restore one, or consider a shared database server
---

# One Postgres per app instance

App instances must be kept out of each other's data, and restoring one must not touch the others. Every app instance that needs Postgres, Authentik included, gets its own in its own space. One operator, CloudNativePG, runs them all.

An app may use another kind of database, such as SQLite. That is decided case by case.

## Considered Options

- **One shared Postgres with a database per app:** uses less memory once there are several apps. When it fails, every app using it stops, and so does login. A restore that needs superuser rights, such as Mealie's, would open every app's data.
- **Shared for the platform admin's apps, separate for friends' apps:** two patterns to maintain, and the shared one keeps the same weaknesses.

## Consequences

- Each Postgres costs an estimated 0.15 to 0.25 GiB of memory. An empty one used about 60 MiB in a first test, and none has been measured with a busy app yet.
- Each database has one copy and no standby, because a standby on the same machine would fail with it.
- An app instance's database stays when its folder is removed from Git, so a mistaken merge cannot destroy data. The platform admin [deletes it by hand](../how-to/remove-an-app.md).
- The platform admin sets the Postgres versions in one shared list. Small updates reach every database together, and big version jumps are done one app at a time.
