---
what: What is measured and logged about the machine and each app, how long it is kept, who can see it, and the names to look it up by
when: you own an app and want to know what is collected about it, or look up a measurement or a log
---

# Measurements and Logs

!!! warning "Only runs on the test cluster so far"
    Alerts and the shared dashboard aren't built yet.

Yggdrasil collects measurements and logs of every app, so that the platform admin can see what is wrong. You don't have to do anything for it, and you can't turn it off.

## What is collected about your app

| What | Kept for |
| --- | --- |
| Whether it is up, its restarts, CPU, memory and storage | 90 days |
| Everything its containers write to their log | 14 days, or less if all logs together reach 8 GiB. Then the oldest day goes first, but never the last two days |

The same is collected about the machine and the platform's own parts. Nothing is backed up, so a rebuild starts empty.

There are no statistics on who uses your app. But many apps write names, email addresses or internet addresses to their log, and nothing is removed from it. If your app lets you choose what it logs, leave out what you don't need.

## Who can see it

| Who | Measurements | Logs |
| --- | --- | --- |
| The platform admin | Yes | Yes |
| You, as the app owner | Not yet. Ask the platform admin | Ask the platform admin, who sends you the relevant lines privately |
| Other users and app owners | No. Later, only if you turn on statistics for the shared dashboard | Never |
| Debugging agents | No | Only if you [turn that on](../explanation/debugging-agents.md) |

You get no message when your app is down. The platform admin tells you.

## Look something up

Only the platform admin can open these pages, on the admin entrance:

| Page | Address |
| --- | --- |
| Measurements | `https://metrics.admin.<domain>/vmui/` |
| Logs | `https://logs.admin.<domain>/select/vmui/` |

Measurements are looked up with [MetricsQL](https://docs.victoriametrics.com/victoriametrics/metricsql/). An app's folder name is its `namespace`:

| What | For an app | For the machine |
| --- | --- | --- |
| Up | `kube_deployment_status_replicas_available{namespace="<app>"}` | `time() - node_boot_time_seconds`, in seconds since it started |
| Restarts | `kube_pod_container_status_restarts_total{namespace="<app>"}` | `resets((time() - node_boot_time_seconds)[90d:5m])` |
| CPU, in cores | `rate(container_cpu_usage_seconds_total{namespace="<app>"}[5m])` | `sum(rate(node_cpu_seconds_total{mode!="idle"}[5m]))` |
| Memory, in bytes | `container_memory_working_set_bytes{namespace="<app>"}` | `node_memory_MemTotal_bytes - node_memory_MemAvailable_bytes` |
| Storage, in bytes | `kubelet_volume_stats_used_bytes{namespace="<app>"}` | `node_filesystem_avail_bytes{mountpoint="/var"}` is left for the system, and `lvm_vg_free_size_bytes` can still be given to apps |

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
