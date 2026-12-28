---
what: Every option in the app file, with its default, and two complete examples
when: you write or review an app file, or want to turn on something such as storage, a database or statistics
---

# App File

!!! warning "Not built yet"
    Yggdrasil is still being planned. This page describes what has been decided, and option names may still change.

An app file describes one web app. Save it as `apps/<name>/app.yaml`. The folder name becomes the address, so `apps/mealie-home/` opens at `mealie-home.<domain>`. A second copy of the same app gets its own folder and its own complete file.

You write only what differs from the defaults, and the defaults are the safe choices. The pull request lists the ones your app gets. A misspelled or unknown option fails the checks.

Game servers don't use this file yet. The platform admin sets them up.

## Smallest example

```yaml
owner: friend-github-name
image: ghcr.io/friend-github-name/hello-world:1.0.0@sha256:…
port: 8080
memory: 128Mi
cpu: 0.5
access: [friends]
backup:
  none: It saves nothing
```

## Required

| Option | Meaning |
| --- | --- |
| `owner` | GitHub username of the app owner. |
| `image` | The image with its exact version and fingerprint (`@sha256:…`). If you leave out the fingerprint, the check fails and shows the full line to paste in. |
| `port` | The port the app listens on, 1024 or higher. |
| `memory` | Memory limit, such as `256Mi` or `1Gi`. Doesn't include the database. |
| `cpu` | CPU limit in cores, such as `0.5`. |
| `access` | The access groups that may open the app. |
| `backup` | The backup choice, see below. |

## Optional

| Option | If you leave it out | Example |
| --- | --- | --- |
| `login` | Authentik's login page is shown in front of the app. | `built-in`, when the app has its own Authentik login |
| `storage` | Nothing is saved. | `/app/data: 5Gi`, one line per folder |
| `database` | No database. | `postgres: 17`, `memory: 256Mi`, `storage: 2Gi` |
| `internet` | Closed. | `[api.example.com]`, or `all:` with a reason |
| `settings` | No environment variables. | `LANGUAGE: "en"` |
| `secrets` | None. | `[WEATHER_API_KEY]` |
| `statistics` | The app isn't on the shared dashboard. | `true` |
| `agentsMayReadLogs` | Debugging agents can't read its logs. | `true` |
| `sharedMemory` | All its memory is reserved. | `true` |
| `user` | Runs as user 10001. | `911` |
| `outsideSandbox` | Runs in the sandbox. | A reason, such as "Well-known image from the makers of Mealie" |

What these choices mean is in the [Rules for Apps](app-rules.md).

`secrets` lists only names. The app receives each one as an environment variable, and the values stay in the admin repo. See [Send a Secret for Your App](../how-to/send-an-app-secret.md).

## Backup

Choose one:

```yaml
backup:
  none: Can be downloaded again   # a reason is required
```

```yaml
backup:
  nightly:
    table: recipes                # or file: notes/index.json
```

With `nightly`, name one thing the weekly restore check looks for: a database `table` that must have at least one row, or a `file` that must exist.

Two extras go beside `nightly`:

- `staysUp`: the app isn't stopped during the backup. Write how it is copied safely.
- `secondCopy: true`: a second copy outside the cluster.

[Backups](backups.md) explains the choices.

## Values the platform fills in

Use these in `settings`, so that no address or password is written in the file.

| Value | Available when |
| --- | --- |
| `$(APP_URL)` | Always |
| `$(DB_HOST)`, `$(DB_NAME)`, `$(DB_USER)`, `$(DB_PASSWORD)` | The app has a `database` |
| `$(LOGIN_URL)`, `$(LOGIN_ID)`, `$(LOGIN_SECRET)` | `login` is `built-in` |

## Larger example

Mealie with a database, its own login and nightly backup:

```yaml
owner: MagnusTEngh
image: ghcr.io/mealie-recipes/mealie:v3.33.0@sha256:…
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

statistics: true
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
```
