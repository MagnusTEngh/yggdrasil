---
what: Every option in the app file, with its default, and two complete examples
when: you write or review an app file, or want to turn on something such as storage, a database or statistics
---

# App File

!!! warning "Only runs on the test cluster so far"
    Some options aren't built yet. They are marked below, and the checks refuse them until they are.

An app file describes one web app. Save it as `apps/<name>/app.yaml`. The folder name becomes the address, so `apps/mealie-home/` will open at `mealie-home.<domain>`. It may have small letters, numbers and `-`, starts with a letter and has at most 63 characters. A few names, such as `admin`, are taken by the platform. A second copy of the same app gets its own folder and its own complete file.

[Add an App](../how-to/add-an-app.md) shows how to write the file in your browser and propose it.

You write only what differs from the defaults, and the defaults are the safe choices. A misspelled or unknown option fails the checks. The [summary](summary.md) of your pull request lists the defaults your app gets.

Game servers don't use this file yet. The platform admin [sets them up](../how-to/add-a-game-server.md).

## Smallest example

```yaml
owner: friend-github-name
image: ghcr.io/stefanprodan/podinfo:7.1.0@sha256:74e709ee61beea900601e7ac55e3c5fc3e864ba11b853c4264aa4cbb6087429e
port: 9898
memory: 128Mi
cpu: 0.5
access: [friends]
backup:
  none: It saves nothing
```

This app runs on the test cluster exactly as written here.

## Required

| Option | Meaning |
| --- | --- |
| `owner` | GitHub username of the app owner. |
| `image` | The image with its exact version and fingerprint (`@sha256:…`). If you leave out the fingerprint, the check fails and shows the full line to paste in. |
| `port` | The port the app listens on, 1024 or higher. |
| `memory` | Memory limit, such as `256Mi` or `1Gi`, at least `16Mi`. [The sandbox](app-rules.md#the-sandbox) needs about 45 MB of it. Doesn't include the database. |
| `cpu` | CPU limit in cores, such as `0.5`. |
| `access` | The [access groups](../how-to/choose-who-opens-your-app.md) that may open the app, or `[]` for only the platform admin. |
| `backup` | The [backup choice](#backup). |

The app has its address on the [shared entrance](../explanation/architecture.md#how-an-app-gets-its-address), but nothing leads there from outside the cluster yet.

## Optional

| Option | If you leave it out | Example |
| --- | --- | --- |
| `agentsMayReadLogs` | Debugging agents can't read its logs. | `true`. The logs are then sent to the AI provider and may contain personal data. Read [what it means](../explanation/debugging-agents.md) first. |
| `database` | No database. | `postgres: 17`, `memory: 256Mi` and `storage: 2Gi`, or `outside`. See [Database](#database) |
| `settings` | No environment variables. | `LANGUAGE: "en"`. Put quotes around every value. |
| `login` | [Authentik's login page](../how-to/choose-who-opens-your-app.md#choose-how-people-log-in) is in front of the app. | `built-in`, when the app has its own Authentik login |
| `secrets` | None. | `[WEATHER_API_KEY]` |
| `internet` | Closed. | `[api.example.com]`, or `all:` with a reason. See [Internet](#internet) |
| `outsideSandbox` | Runs in the sandbox. | `Well-known image from the makers of Mealie`, a reason of at least 10 characters. See [when it is allowed](app-rules.md#the-sandbox) |
| `sharedMemory` | All its memory is reserved. | `true`, which reserves 16 MB |
| `storage` | Nothing is saved. | `/app/data: 5Gi`, one line per [folder](#storage) |
| `user` | Runs as user 10001. | `911` |

### Not built yet

Leave this out for now.

| Option | If you leave it out | Example |
| --- | --- | --- |
| `statistics` | The app isn't on the shared dashboard. | `true` |

What these choices mean is in the [Rules for Apps](app-rules.md).

`secrets` lists only names. The app receives each one as an environment variable, and the values stay in the admin repo. See [Send a Secret for Your App](../how-to/send-an-app-secret.md).

## Storage

Everything an app saves outside these folders can be gone when it restarts. That is meant for temporary files, and an app with more than 1 GB of them, its logs included, is stopped and started again without them.

```yaml
storage:
  /app/data: 5Gi
```

- Write the full path of each folder inside the app, and its size with `Mi` or `Gi`, at least `300Mi`.
- The whole size is reserved. When a folder is full, the app gets an error and can't save more there. Other apps don't notice.
- The app can use a little less than the size you write, because the file system needs about 65 MB and up to 2% itself.
- To give a folder more room, write a larger size. Never write a smaller one: the cluster refuses it, and the app gets no more updates until the old size is back.
- If you rename a folder here or take it out, the app no longer sees its files, but they are kept. Write the old path again to get them back. The [platform admin deletes them by hand](../how-to/remove-an-app.md#delete-the-files-and-database).

## Database

An app can get a Postgres of its own. No other app can reach it.

```yaml
database:
  postgres: 17
  memory: 256Mi
  storage: 2Gi
settings:
  DATABASE_URL: postgres://$(DB_USER):$(DB_PASSWORD)@$(DB_HOST)/$(DB_NAME)?sslmode=require
```

| Option | Meaning |
| --- | --- |
| `postgres` | The major version, one of those in `infrastructure/postgres-versions/versions.yaml`. Choose the newest that your app supports. |
| `memory` | Its memory limit, at least `256Mi`. All of it is reserved. It comes on top of the app's own `memory`. |
| `storage` | The size of its storage, at least `1Gi`. All of it is reserved. Leave some room, because Postgres stops when it is full. |

All three are required. The database can also use up to one CPU core and 1 GB of temporary files.

- **Connecting:** the platform makes the database, its user and its password. Hand them to your app in `settings`, as above, under the names that your app expects. The port is 5432, the usual one.
- **First start:** the database takes about a minute the first time. Your app may stop and start a few times until it is ready.
- **Rights:** the user owns the database, but isn't a superuser. If your app needs an extension that only a superuser can add, ask the platform admin.
- **Small updates:** the platform admin installs these for all databases together. Yours is then away for a moment, so your app must be able to connect again.
- **A newer major version:** write the higher number. The database is offline while it is converted, so [agree on a time](app-rules.md#database) with the platform admin. You can't go back to a lower number.
- **More room:** write a larger size. The cluster refuses a smaller one, and the app gets no more updates until the old size is back.
- **Removing it:** if you take `database` out, the app can't reach it any more, but it is kept and still runs. The [platform admin deletes it by hand](../how-to/remove-an-app.md#delete-the-files-and-database).

### A Postgres outside the cluster

For data that must be kept safe, an app can use a Postgres that runs somewhere on the internet:

```yaml
database: outside
```

The platform admin adds its address and login to the admin repo and opens the network to it. You use the same four values in `settings`, and get no database in the cluster. If the outside one is down, only your app stops.

It can't be on the home network, which is closed to every app.

## Internet

An app reaches nothing on the internet unless you open it here. List the names it needs:

```yaml
internet: [api.example.com, images.example.com]
```

Write each name in full, without `https://` or anything after the name. `example.com` doesn't include `api.example.com`. A name that isn't listed can't be found, so the app's log says something like `Name does not resolve` or `no such host`.

If the names can't be known beforehand, open everything and say why:

```yaml
internet:
  all: People import recipes from any website
```

Other apps, the cluster and the home network stay closed either way, also if a listed name leads there. Names are looked up through the cluster's DNS, and the usual DNS ports, 53 and 853, are closed to all other servers.

A list isn't watertight: large hosting services keep many websites at the same address, and opening one opens the others there.

## Backup

Choose one:

```yaml
backup:
  none: Can be downloaded again   # a reason is required
```

```yaml
backup:
  nightly:
    file: notes/index.json
```

With `nightly`, all the app's [storage](#storage) and its [database](#database) are backed up together, so the app needs one of them. Name what the weekly restore check looks for:

| Option | Meaning |
| --- | --- |
| `file` | A file that must exist. Write its path inside the storage folder, so `/app/data/notes/index.json` in the folder `/app/data` is `notes/index.json`. |
| `table` | A table that must have at least one row, spelled exactly as in the database, such as `recipes`. Write `stats.visits` for one that isn't in the schema `public`. |

An app with a database needs `table`, and can have `file` too if it also has storage. Other apps need `file`. A Postgres outside the cluster is never backed up here, only the files of its app.

The platform admin [adds the app's backup password](../how-to/set-up-an-app-backup.md) to the admin repo. Until then, its backups fail.

Two extras go beside `nightly`:

- `staysUp`: the app isn't stopped during the backup. Write how its files are copied safely while it runs, such as `Its files never change`.
- `secondCopy: true`: a second copy in another store. The platform admin sets that store up first.

```yaml
backup:
  nightly:
    table: recipes
  secondCopy: true
```

[Backups](backups.md) explains the choices.

## Values the platform fills in

Use these in `settings`, so that no address or password is written in the file.

| Value | Available when |
| --- | --- |
| `$(APP_URL)` | Always |
| `$(NAME)`, for each name in `secrets` | The app has `secrets` |
| `$(DB_HOST)`, `$(DB_NAME)`, `$(DB_USER)`, `$(DB_PASSWORD)` | The app has a `database` |
| `$(LOGIN_URL)`, `$(LOGIN_ID)`, `$(LOGIN_SECRET)` | `login` is `built-in`. `$(LOGIN_URL)` is the address that ends in `/.well-known/openid-configuration` |

## Larger example

Mealie with a database, its own login and nightly backup. It runs on the test cluster as written here, where it also trusts a made-up certificate:

```yaml
owner: friend-github-name
image: ghcr.io/mealie-recipes/mealie:v3.33.0@sha256:43e341f29ce3929e90ba3492e6f72046793bb18833d81138b0b0149903882392
outsideSandbox: Well-known image from the makers of Mealie
port: 9000
memory: 1000Mi
cpu: 1

access: [family]
login: built-in
internet:
  all: People import recipes from any website

storage:
  /app/data: 5Gi
database:
  postgres: 17
  memory: 256Mi
  storage: 2Gi
backup:
  nightly:
    table: recipes

settings:
  BASE_URL: $(APP_URL)
  DB_ENGINE: postgres
  POSTGRES_SERVER: $(DB_HOST)
  POSTGRES_DB: $(DB_NAME)
  POSTGRES_USER: $(DB_USER)
  POSTGRES_PASSWORD: $(DB_PASSWORD)
  OIDC_AUTH_ENABLED: "true"
  OIDC_CONFIGURATION_URL: $(LOGIN_URL)
  OIDC_CLIENT_ID: $(LOGIN_ID)
  OIDC_CLIENT_SECRET: $(LOGIN_SECRET)
  # People in this access group are admins in Mealie too
  OIDC_ADMIN_GROUP: admin
  # Nobody can change their username in Authentik, or take one that is in use. Mealie would
  # go by email addresses, which Authentik doesn't verify.
  OIDC_USER_CLAIM: preferred_username
  OIDC_REQUIRES_EMAIL_VERIFICATION: "false"
  # Only hides the password fields. The line below it refuses every password, also that
  # of the admin that Mealie starts with, which is the same everywhere.
  ALLOW_PASSWORD_LOGIN: "false"
  SECURITY_MAX_LOGIN_ATTEMPTS: "0"
```

- **First recipe:** the weekly restore check fails until someone has added one.
- **First login:** the platform admin logs in first, before anyone else can take their username in Mealie.
- **Usernames:** people must not change their username in Mealie, because they can't log in again afterwards.
