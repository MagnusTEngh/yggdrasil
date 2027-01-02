---
what: What is measured and logged about the machine and each app, how long it is kept, who can see it, the names to look it up by, which urgent alerts are sent, and what the daily health check reports
when: you own an app and want to know what is collected about it, look up a measurement or a log, or want to know what the platform admin is warned about
---

# Measurements and Logs

!!! warning "Only runs on the test cluster so far"
    The shared dashboard isn't built yet.

Yggdrasil collects measurements and logs of every app, so that the platform admin can see what is wrong. You don't have to do anything for it, and you can't turn it off.

## What is collected about your app

| What | Kept for |
| --- | --- |
| Whether it is up, its restarts, CPU, memory and storage | 90 days |
| Everything its containers write to their log | 14 days, or less if all logs together reach 8 GiB. Then the oldest day goes first, but never the last two days |

The same is collected about the machine and the platform's own parts, and also the health of its disks, whether the shared entrance and the login answer, whether Flux can update everything and when certificates expire. Nothing is backed up, so a rebuild starts empty.

There are no statistics on who uses your app. But many apps write names, email addresses or internet addresses to their log, and nothing is removed from it. If your app lets you choose what it logs, leave out what you don't need.

## Who can see it

| Who | Measurements | Logs |
| --- | --- | --- |
| The platform admin | Yes | Yes |
| You, as the app owner | Not yet. Ask the platform admin | Ask the platform admin, who sends you the relevant lines privately |
| Other users and app owners | No. Later, only if you turn on statistics for the shared dashboard | Never |
| Debugging agents | No | Only if you [turn that on](../explanation/debugging-agents.md) |

You get no message when your app is down. The platform admin tells you.

## Urgent alerts

These can't wait for the morning. The platform admin gets a message on Discord at once, day and night:

| What it reports | When |
| --- | --- |
| The shared entrance is down | It hasn't answered for 10 minutes. This is measured inside the cluster, so a problem with DNS or Tailscale isn't noticed |
| The login is down | It hasn't answered for 10 minutes, while the shared entrance does |
| The disk is almost full | Over 85% of the part that the system, images and logs share is used, or Kubernetes stopped apps to make room there. The [storage of apps](machine-file.md) is apart from it, and has fixed sizes |
| A disk is failing | The disk says so itself |
| A backup failed | Both tries failed, for an app or the login |
| A backup is too old | The newest one is older than 26 hours, or there is still none 26 hours after backups were turned on |
| A [restore check](backups.md#checks) failed | Both tries failed |
| An access group changed | Someone joined, or changed or removed an access group or a person by hand. Authentik sends this message itself, and [never names a person](../explanation/architecture.md#how-people-log-in) |

When it is over, another message says **Solved**, and what is still wrong after a day is sent again. A changed access group gets one message.

One more alert, `AlwaysFiring`, fires all the time and is sent nowhere yet. It will become a [sign of life](glossary.md) to a machine outside the cluster, which notices when the cluster or its alerts are broken.

The rules are in [`alert-rules.yaml`](https://github.com/MagnusTEngh/yggdrasil/blob/main/infrastructure/monitoring/alert-rules.yaml), and the one for access groups in [`group-messages.yaml`](https://github.com/MagnusTEngh/yggdrasil/blob/main/infrastructure/login/group-messages.yaml).

## The daily health check

Every morning at 06:00 UTC, the cluster looks for problems. If there are any, the platform admin gets one message on Discord. If there are none, nothing is sent.

| What it reports | When |
| --- | --- |
| Something that is down | Fewer copies are running than there should be, for 15 minutes |
| Something that keeps restarting | 3 restarts or more since yesterday |
| High memory use of an app | Over 90% of its limit, for an hour or more since yesterday |
| High memory use of the machine | Over 90% of its memory, for as long |
| A failed Flux update | Not ready for 30 minutes |
| A certificate that expires | Less than 14 days left. It should have been renewed long before |
| A Talos or Kubernetes upgrade that waits | Renovate's pull request has been open for three weeks |
| A blind spot | Measurements are still missing after ten minutes, or it can't reach GitHub |

It covers apps and platform parts alike. What is newer than the time in the table, or was switched on more recently, isn't reported until the next day. An app that was stopped on purpose, such as a game server when nobody plays, doesn't count as down.

Each time it has run, it also sends a sign of life to a machine outside the cluster, whether or not there was a message. If the message can't be delivered, the sign of life stays away too, so that machine warns the platform admin.

The check is a [small script](https://github.com/MagnusTEngh/yggdrasil/blob/main/infrastructure/monitoring/health-check.py) that looks up measurements, also of Flux and of certificates, and the open pull requests on GitHub.

## Look something up

Only the platform admin can open these pages, on the admin entrance:

| Page | Address |
| --- | --- |
| Measurements | `https://metrics.admin.<domain>/vmui/` |
| Logs | `https://logs.admin.<domain>/select/vmui/` |
| Urgent alerts that are firing, and silencing one for a while | `https://alerts.admin.<domain>` |

Measurements are looked up with [MetricsQL](https://docs.victoriametrics.com/victoriametrics/metricsql/). An app's folder name is its `namespace`:

| What | For an app | For the machine |
| --- | --- | --- |
| Up | `kube_deployment_status_replicas_available{namespace="<app>"}` | `time() - node_boot_time_seconds`, in seconds since it started |
| Restarts | `kube_pod_container_status_restarts_total{namespace="<app>"}` | `resets((time() - node_boot_time_seconds)[90d:5m])` |
| CPU, in cores | `rate(container_cpu_usage_seconds_total{namespace="<app>"}[5m])` | `sum(rate(node_cpu_seconds_total{mode!="idle"}[5m]))` |
| Memory, in bytes | `container_memory_working_set_bytes{namespace="<app>"}` | `node_memory_MemTotal_bytes - node_memory_MemAvailable_bytes` |
| CPU and memory in [the sandbox](app-rules.md#the-sandbox) | `rate(pod_cpu_usage_seconds_total{namespace="<app>"}[5m])` and `pod_memory_working_set_bytes{namespace="<app>"}` | |
| Storage, in bytes | `kubelet_volume_stats_used_bytes{namespace="<app>"}` | `node_filesystem_avail_bytes{mountpoint="/var"}` is left for the system, and `lvm_vg_free_size_bytes` can still be given to apps |

The names that start with `pod_` count everything in a pod together. They exist for every app, but for one in the sandbox they are the only right ones, because the machine can't see its containers apart.

Logs are looked up with [LogsQL](https://docs.victoriametrics.com/victorialogs/logsql/):

| What | Query |
| --- | --- |
| An app's log | `{kubernetes.pod_namespace="<app>"}` |
| Lines with a word in them | `{kubernetes.pod_namespace="<app>"} error` |
| The machine's own logs, from Talos | `file:~"^/var/log/"` |

A backup or [restore check](backups.md#checks) that failed gives a result here, until a newer one of the same app fails or it is deleted. The app's log says why:

| What | Query for measurements |
| --- | --- |
| Failed jobs | `kube_job_failed{condition="true"} == 1` |
| Seconds since an app's last good restore check | `time() - kube_cronjob_status_last_successful_time{cronjob="restore-check"}` |

[What debugging agents asked for](../explanation/debugging-agents.md#the-record-of-what-agents-asked-for) isn't here. The machine keeps that in a file of its own.
