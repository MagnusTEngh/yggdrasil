# Monitoring within 16 GB

Ticket: #13

## Answer

- Use VictoriaMetrics (single node) with vmalert and Alertmanager. Its documented defaults give clear memory limits, and one process can both scrape and store.
- Use VictoriaLogs for logs. Keep about 14 days, with a disk cap.
- Start without Grafana. Both databases have a built-in web page. Add Grafana if you miss dashboards.
- Detect a dead node from **outside**. An always-firing alert pings Healthchecks.io every few minutes. Silence triggers a message.
- Build steps 1 to 3 should fit. Step 4 (Minecraft) leaves almost no headroom, so measure before starting it.

## Options

| Setup | Documented memory | Fit |
| --- | --- | --- |
| VictoriaMetrics + VictoriaLogs | Operator defaults: 500 MiB request, 1,500 MiB limit each | Recommended, with lower limits |
| Prometheus + Loki | No small-setup figure found for either | Works, but harder to budget |
| Metrics only, no log store | As above, without logs | Saves about 0.65 GiB (estimate) |
| External ping only | None in the cluster | Too little alone, but needed in every setup |

Grafana can be added to any of these.

## Memory budget

"Documented" is what the project publishes. "Plan" is **my estimate** for this node, not a measurement.

| Step | Component | Documented | Plan (GiB) |
| --- | --- | --- | --- |
| 1 | Talos and control plane | [2 GiB minimum, 4 GiB recommended][talos] | 2.5 |
| 1 | Cilium | [438 MiB average, 573 MiB peak per agent][cilium], in a 1,000-node test | 0.6 |
| 1 | Flux and its web UI | [64 MiB request, 1 GiB limit per controller][flux]; [same for the operator][fluxop] | 0.6 |
| 1 | DNS, storage driver, backup job | Not researched | 0.6 |
| 2 | Shared Postgres | [128 MB shared buffers by default][pg]; no total | 0.75 |
| 2 | Tailscale operator and proxies | [No default set][ts] | 0.3 |
| 2 | Authentik | [2 GB host, Compose setup][ak] | 2.0 |
| 2 | Mealie | [1,000 MB limit in the example][mealie] | 0.75 |
| 3 | VictoriaMetrics | [500 MiB request, 1,500 MiB limit][vmenv] | 0.75 |
| 3 | VictoriaLogs and collector | [500 MiB request, 1,500 MiB limit][vmenv]; collector unset | 0.65 |
| 3 | vmalert and Alertmanager | [200 and 56 MiB requests][vmenv] | 0.25 |
| 3 | Operator and exporters | [250 MiB for kube-state-metrics][ksm]; others not found | 0.4 |
| 3 | Wiki.js | [1 GB host; process idles near 70 MB][wiki] | 0.5 |
| 3 | paperless-ngx and its broker | No figure found | 1.5 |
| 4 | Minecraft | [1 GB Java heap by default][mc]; total is higher | 2.5 |

Running total of the plan column:

| After step | Total (GiB) | Left of about 15.5 GiB |
| --- | --- | --- |
| 1 | 4.3 | 11.2 |
| 2 | 8.1 | 7.4 |
| 3 | 12.15 | 3.35 |
| 4 | 14.65 | 0.85 |

Grafana would add about 0.5 GiB, leaving about 0.35 GiB after step 4. The 15.5 GiB is also an estimate, as firmware and graphics take a share.

## Findings

Versions current today: VictoriaMetrics 1.159, VictoriaLogs 1.57, Grafana 13.4, Talos 1.15, Cilium 1.20.

### Metrics

- Prometheus documents [disk sizing][prom], but I found no memory formula there.
- VictoriaMetrics advises [testing your own workload and keeping 50% of memory free][vm]. The plan above does not leave that much.
- Its caches may use [60% of memory by default][vm], plus more for queries. Set a container limit.
- The VictoriaMetrics Kubernetes chart [enables a separate scraper by default][vmstack]. VMSingle can [scrape by itself][vmsingle] when `ingestOnlyMode` is `false`.
- That chart sends alerts to a ["blackhole" receiver][vmstack] by default. Change it, or nobody is told.

### Logs

- VictoriaLogs says it [usually needs less memory than Loki][vlfaq]. This is a vendor claim.
- Loki's sizing guide [covers only its distributed mode][loki], not a one-node setup.
- VictoriaLogs has a [built-in web UI][vlq] and can feed [alerts through vmalert][vlalert].

### Grafana

- Grafana needs [at least 512 MB][grafana]. It calls this a floor for evaluation, and starts small deployments at 2 to 4 GB.

### Talos

- Talos reserves [512 MiB for the system][talosconst] on control plane nodes. The plan row for Talos includes this.
- etcd metrics are [off until you expose them][etcd], and Talos says to protect that port with a firewall.
- Talos applies the [baseline security profile][pss] outside `kube-system`. The node exporter likely needs an exception (inferred).

### Noticing that the only node is down

- Nothing inside the cluster can report its own death. Prometheus also advises [external monitoring as a fallback][practice].
- The standard Prometheus rules include [Watchdog, an alert that always fires][watchdog]. The VictoriaMetrics chart [pulls in that same file][vmstack].
- Healthchecks.io [raises an alert when a ping does not arrive][hc]. The free plan covers [20 jobs][hcprice].
- It accepts [POST requests][hcping], so an Alertmanager webhook should work directly (inferred). It may limit [more than 5 pings a minute][hcping].
- Periods and grace times can be [as short as one minute][hcapi]. Suggested: ping every 5 minutes, with 10 minutes of grace.
- This also catches power loss, internet loss and a broken alert chain. It cannot tell them apart.
- The ping address is a secret. Keep it out of this repo.

## Unconfirmed

- Every "Plan" figure. Replace them with measurements after each step.
- Whether the Cilium test figures hold on a single node.
- Whether Authentik's 2 GB includes its own Postgres. The Compose setup runs one, so 2.0 may be high here.
- How much memory paperless-ngx uses while reading scans. [Fewer workers and skipping page cleaning][paperless] reduce it.

## Questions this leaves

1. Grafana from the start, or only when the built-in pages are not enough? I suggest later.
2. Is a free external service acceptable for the "node is down" signal? It would see our source address and the alert text.
3. Where should alerts go: email, or a chat app? Use a channel that does not run on this node.
4. If step 4 does not fit, what gives: Minecraft only on request, no log store, or more memory? More memory conflicts with "no new hardware yet".

[ak]: https://docs.goauthentik.io/install-config/install/docker-compose/
[cilium]: https://docs.cilium.io/en/stable/operations/performance/scalability/report/
[etcd]: https://docs.siderolabs.com/kubernetes-guides/monitoring-and-observability/etcd-metrics
[flux]: https://github.com/fluxcd/flux2/releases/latest/download/install.yaml
[fluxop]: https://github.com/controlplaneio-fluxcd/charts/blob/main/charts/flux-operator/values.yaml
[grafana]: https://grafana.com/docs/grafana/latest/setup-grafana/installation/
[hc]: https://healthchecks.io/docs/
[hcapi]: https://healthchecks.io/docs/api/
[hcping]: https://healthchecks.io/docs/http_api/
[hcprice]: https://healthchecks.io/pricing/
[ksm]: https://github.com/kubernetes/kube-state-metrics/blob/main/README.md
[loki]: https://grafana.com/docs/loki/latest/setup/size/
[mc]: https://docker-minecraft-server.readthedocs.io/en/latest/configuration/jvm-options/
[mealie]: https://docs.mealie.io/documentation/getting-started/installation/postgres/
[paperless]: https://docs.paperless-ngx.com/setup/
[pg]: https://www.postgresql.org/docs/current/runtime-config-resource.html
[practice]: https://prometheus.io/docs/practices/alerting/
[prom]: https://prometheus.io/docs/prometheus/latest/storage/
[pss]: https://docs.siderolabs.com/kubernetes-guides/security/pod-security
[talos]: https://docs.siderolabs.com/talos/v1.15/getting-started/system-requirements
[talosconst]: https://github.com/siderolabs/talos/blob/main/pkg/machinery/constants/constants.go
[ts]: https://github.com/tailscale/tailscale/blob/main/cmd/k8s-operator/deploy/chart/values.yaml
[vlalert]: https://docs.victoriametrics.com/victorialogs/vmalert/
[vlfaq]: https://docs.victoriametrics.com/victorialogs/faq/
[vlq]: https://docs.victoriametrics.com/victorialogs/querying/
[vm]: https://docs.victoriametrics.com/victoriametrics/single-server-victoriametrics/
[vmenv]: https://github.com/VictoriaMetrics/operator/blob/master/docs/env.md
[vmsingle]: https://docs.victoriametrics.com/operator/resources/vmsingle/
[vmstack]: https://github.com/VictoriaMetrics/helm-charts/blob/master/charts/victoria-metrics-k8s-stack/values.yaml
[watchdog]: https://github.com/prometheus-operator/kube-prometheus/blob/main/manifests/kubePrometheus-prometheusRule.yaml
[wiki]: https://docs.requarks.io/install/requirements
