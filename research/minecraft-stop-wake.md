# Stopping and waking a Minecraft server

> Written before separate tenants were dropped from the plan. Read "tenant" as "app instance", and ignore the advice on tenant repos.
>
> Correction, 2026-12-28: a tool that wakes UDP games on Kubernetes does exist, [Gameplane](https://github.com/GameplanePanel/Gameplane). It is new and was not chosen for Valheim, see #29.

Ticket: #14

Checked on 2026-12-27.

## Answer

Use **mc-router** with the `itzg/minecraft-server` image. mc-router sits in front of the server, scales it to zero after one hour without connections, and scales it back up when a player joins. It is actively maintained. Run one router per namespace, and make it the only way in.

It only works for Minecraft Java Edition. For Valheim, Terraria and Eco, reuse the same idea (a StatefulSet scaled between 0 and 1), but plan on a player-count check to stop and a manual "start" action to wake. I found no maintained tool that wakes a UDP game on Kubernetes when someone connects.

## Options

| Option | Last release | Stops when idle | Wakes on join | Controls Kubernetes | Fit |
| --- | --- | --- | --- | --- | --- |
| mc-router | [v1.58.8](https://github.com/itzg/mc-router/releases), 24 Dec 2026 | Yes | Yes, Java Edition | Patches StatefulSet scale | **Best** |
| lazymc | [v0.2.11](https://github.com/timvisee/lazymc/blob/master/CHANGELOG.md), 16 Mar 2024 | Yes | Yes, Java Edition | No, runs the server process itself | Stale |
| itzg image, autostop | [2026.12.1](https://newreleases.io/project/github/itzg/docker-minecraft-server/release/2026.12.1), Dec 2026 | Yes | No | No | Not alone |
| itzg image, autopause | Same image | Pauses only | Yes | No | Process stays loaded |
| KEDA | [v2.21.1](https://github.com/kedacore/keda/releases), 15 Nov 2026 | Yes, given a metric | No, not by itself | Scales workloads | Later, for other games |
| KEDA HTTP add-on | [v0.16.0](https://www.github.com/kedacore/http-add-on/releases), 16 Sep 2026 | HTTP only | HTTP only | Through KEDA | No |
| Agones | [1.62.0](https://development.agones.dev/site/blog/), 3 Nov 2026 | Not its purpose | No | Own GameServer objects | Too much |
| Timid | Date not found | Yes | Yes, UDP | No, Docker socket only | No |

Some release pages omit the year. Those years are inferred from page dates and version order.

## Findings

### mc-router

- It scales a StatefulSet from 0 to 1 on access and back to 0 when idle. The idle delay defaults to 10 minutes, so set `AUTO_SCALE_DOWN_AFTER=1h` ([README](https://github.com/itzg/mc-router)).
- Refreshing the server list does not wake the server. Only a login or transfer does ([connector.go](https://raw.githubusercontent.com/itzg/mc-router/main/server/connector.go)).
- An allowlist can limit who may wake it ([README](https://github.com/itzg/mc-router)).
- The first join may time out. The Java client gives up after 30 seconds, so a slow start means joining twice. The router can instead disconnect the player at once with a "starting" message ([README](https://github.com/itzg/mc-router)).
- The idle timer also starts when a route is first registered, so a router restart does not leave a server running forever ([routes.go](https://raw.githubusercontent.com/itzg/mc-router/main/server/routes.go)).
- It counts connections through itself, not players in the game ([connector.go](https://raw.githubusercontent.com/itzg/mc-router/main/server/connector.go)). Inferred: anyone who bypasses the router could be cut off.

**Permissions.** It needs `list` and `watch` on Services, `list`, `watch` and `patch` on StatefulSets, and `get` on their scale. A namespaced Role is accepted, and `KUBE_NAMESPACE` limits it to one namespace ([README](https://github.com/itzg/mc-router)). `patch` on StatefulSets allows more than scaling: it can change what the pod runs.

**One router per namespace.** The router looks up StatefulSets by service name without the namespace. Two tenants using the same name would clash in a shared router ([k8s.go](https://raw.githubusercontent.com/itzg/mc-router/main/server/k8s.go)).

### Graceful stop

- On SIGTERM the image's runner sends `stop` and waits for the server to exit ([mc-server-runner](https://github.com/itzg/mc-server-runner)). It waits 60 seconds by default, then kills it ([image docs](https://docker-minecraft-server.readthedocs.io/en/latest/configuration/misc-options/)).
- Set the pod's `terminationGracePeriodSeconds` above that. Kubernetes normally allows only 30 seconds (from general knowledge).
- Scaling a StatefulSet down does not delete its volumes ([Kubernetes](https://kubernetes.io/docs/concepts/workloads/controllers/statefulset/)).

### Flux

Flux would undo the scaling if Git sets `replicas`. Since Flux 2.9, `spec.ignore` on a Kustomization can skip chosen fields ([Flux 2.9](https://fluxcd.io/blog/2026/06/flux-v2.9.0/)). Commit `replicas: 0` and ignore `/spec/replicas` for that StatefulSet ([Flux guide](https://fluxcd.io/blog/2026/08/ignore-rules-drift-detection/)).

### Tailscale

The Tailscale operator can expose a Service at layer 3, for both TCP and UDP ([Tailscale](https://tailscale.com/docs/kubernetes-operator/ingress.md)). Expose mc-router's Service, not the Minecraft one. The address then stays up while the game sleeps. Add a network rule so only the router reaches the server. The design does not depend on Tailscale.

### Why not the others

- **lazymc** starts the server from its own config with a start command ([README](https://github.com/timvisee/lazymc)). In a pod, that means the pod itself never stops. Its last release covers Minecraft 1.20.4 ([changelog](https://github.com/timvisee/lazymc/blob/master/CHANGELOG.md)).
- **Autostop** already defaults to one hour, but the docs require restart policy "no" and a manual restart ([docs](https://docker-minecraft-server.readthedocs.io/en/latest/misc/autopause-autostop/autostop/)). A StatefulSet would simply restart it.
- **Autopause** only suspends Java, and rootless containers need the `CAP_NET_RAW` capability ([docs](https://docker-minecraft-server.readthedocs.io/en/latest/misc/autopause-autostop/autopause/)). Inferred: its memory stays reserved, which matters on 16 GB.
- **KEDA** scales StatefulSets to and from zero on a metric ([docs](https://keda.sh/docs/concepts/scaling-deployments/)). A stopped server cannot report a joining player, so something else must trigger the wake.
- **Agones** expects the game to call its SDK's health check, unless disabled. A Fleet deletes and replaces unhealthy servers ([docs](https://agones.dev/site/docs/guides/health-checking/)). Inferred: that suits short matches, not one lasting world.

### The other games

| Game | Traffic | Consequence |
| --- | --- | --- |
| Valheim | [UDP 2456-2457](https://raw.githubusercontent.com/community-valheim-tools/valheim-server-docker/main/README.md) | No Minecraft tool works |
| Terraria | [TCP 7777](https://terraria.wiki.gg/wiki/Server) | A generic TCP proxy could work, mc-router cannot |
| Eco | [UDP 3000, TCP 3001 for web](https://github.com/IPS-Hosting/game-images/blob/main/eco/README.md) | Game traffic is UDP |

- Minecraft tools read the hostname and login from Minecraft's own TCP handshake. Other games do not send it. Bedrock Edition uses UDP, so it is ruled out too.
- [Timid](https://github.com/fuglesteg/timid) wakes on UDP traffic, but needs the Docker socket. Talos has none.
- Terraria saves on shutdown only through its `exit` command ([wiki](https://terraria.wiki.gg/wiki/Server)). It needs a stop hook.
- Valheim saves on shutdown and uses about 2.8 GB when idle ([README](https://raw.githubusercontent.com/community-valheim-tools/valheim-server-docker/main/README.md)), so stopping it is worthwhile.

## Unconfirmed

- Nothing here was tested. Try a cold join, a router restart, and an idle stop.
- Some source pages were cached copies from September to November 2026.
- How to offer friends a safe "start" action was not researched.

## Questions this leaves

1. Should anyone who can reach the server be able to wake it, or only listed players?
2. On a cold start, hold the player for up to 30 seconds, or disconnect with a "try again in a minute" message? I suggest the message.
3. Is a manual "start" button acceptable for Valheim, Terraria and Eco?
4. Is Java Edition enough, or do any players need Bedrock?
