---
what: How the platform admin gives a game server a start page, what its Kubernetes files need so that it starts and stops, and how to try it
when: you add or remove a game server, or one doesn't start, doesn't stop or stops while someone plays
---

# Add a Game Server

A game server has no app file, so its Kubernetes files are written by hand. The platform admin adds it. [How a game server starts and stops](../explanation/architecture.md#how-a-game-server-starts-and-stops) explains the parts.

!!! warning "Only tried on the test cluster so far"
    There it is a small stand-in for a game, in `tests/cluster/game-servers/`. Copy from it.

Choose one name for the game, such as `valheim`. Its space, its start page's address and its group in Sablier all use it. No app may have the same name.

## Make its space

Start from `tests/cluster/game-servers/space/space.yaml`. Besides what every app written by hand needs, the space has:

- the label `yggdrasil/game-server: "true"`, without which Sablier doesn't hear when someone plays
- a RoleBinding that gives `start-game-server` to the service account `sablier` in `game-servers`
- a network rule that lets players in on the game's port

## Write the game's files

Start from `tests/cluster/game-servers/game/game.yaml`.

1. Call the Deployment `app`, because the game can't be started or stopped under another name.
2. Leave out `replicas`. With a number there, Flux would undo each start or stop.
3. Add these to the Deployment:

    | Where | Name | Value |
    | --- | --- | --- |
    | Label | `sablierapp.dev/enable` | `"true"` |
    | Label | `sablierapp.dev/group` | The game's name |
    | Annotation | `sablierapp.dev/anti-affinity` | The names of all other games, with commas between them. Add the new game to theirs too, or both can run at once |

4. Give the game a readiness check that fails until players can join. The start page waits for it, and it must not look like a player.
5. Add a second container that looks for players and asks Sablier to wait, at least every few minutes while someone plays. **It must stop asking when it is told to stop**, or it starts the game again in the middle of a backup.
6. Give the pods the label `yggdrasil/asks-sablier: "true"`, so that they can connect to Sablier.
7. Give each volume the annotation `kustomize.toolkit.fluxcd.io/prune: disabled`. **Without it, what the game saved is deleted together with its files.**
8. Add `runtimeClassName: gvisor`, unless the game's image may run outside [the sandbox](../reference/app-rules.md#the-sandbox). Nothing adds it or checks that. With it, also mount an `emptyDir` at `/tmp`, or files there use up the game's memory.
9. Choose how the game is backed up, as every app must. `backup.yaml` there shows how a nightly job stops the game, and starts it again only if it ran. The stand-in copies nothing, so take the copying from `infrastructure/apps/chart/templates/backup.yaml`. Only this job may use the service account `backup`, because it reaches more of the network than a game may.

## Open its start page

Add the game and the access groups that may start it to `infrastructure/game-servers/start-pages.yaml`:

```yaml
valheim: [family, friends]
```

Everyone in those groups gets the start page on their homepage. The platform admin can always open it.

## Try it

Merge it when nobody plays, because a new game starts once by itself and then stops any other game that runs. It stops after an hour.

1. Open `<name>.<domain>`. It says that the game is starting, and then that it is running.
2. Join the game, and stay for more than an hour. It must not stop.
3. Leave. An hour later, this prints `0`:

    ```bash
    kubectl -n <name> get deployment app -o jsonpath='{.spec.replicas}'
    ```

## Remove a game server

1. Take its line out of `start-pages.yaml`, and its name out of the other games' `sablierapp.dev/anti-affinity`.
2. Check that its volumes have the annotation from step 7 above.
3. Delete its Kubernetes files. The space stays, with its volumes. [Remove an App](remove-an-app.md#delete-the-files-and-database) deletes that.
