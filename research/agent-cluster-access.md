# Letting an AI agent debug the cluster without seeing secrets

> Written before separate tenants were dropped from the plan. Read "tenant" as "app instance", and ignore the advice on tenant repos.

Ticket: #11

## Answer

- Give the agent its own identity: a separate, tagged, short-lived Tailscale device. Never run it as the platform admin.
- Connect through the Tailscale API server proxy in auth mode, mapped to a custom read-only Kubernetes role.
- That role must leave out Secrets, ConfigMaps, exec, port-forward and `nodes/proxy`. Allow logs only in chosen namespaces.
- Give no Talos access by default. `os:reader` can read every container's logs, so it bypasses the namespace limit.
- MCP servers are a convenience. Kubernetes permissions (RBAC) are the security boundary.
- No option guarantees clean logs. Treat log access as possible secret access.

## Options

| Option | Secret exposure | Verdict |
| --- | --- | --- |
| Admin kubeconfig plus a "read-only" MCP server | High: the credential can still read everything | Reject |
| Built-in `view` role | Medium: no Secrets, but ConfigMaps, all logs and Flux objects | Too broad |
| Custom role through Tailscale | Low: logs and pod specs remain | **Recommended** |
| Custom role plus Flux MCP, run beside the agent | Same as above | Optional |
| Flux MCP in the cluster, default chart | High: runs as cluster-admin | Reject the default |
| Talos `os:reader` | Medium: all logs and process arguments | Only when needed, supervised |
| Agent sees no logs; admin pastes excerpts | Lowest | Fallback for sensitive apps |

## Findings

### Kubernetes permissions

- RBAC only adds rights; [there are no deny rules](https://kubernetes.io/docs/reference/access-authn-authz/rbac/). Start from nothing and list what is allowed.
- `view` [excludes Secrets](https://kubernetes.io/docs/reference/access-authn-authz/rbac/), but its source [includes ConfigMaps and pod logs](https://github.com/kubernetes/kubernetes/blob/master/plugin/pkg/auth/authorizer/rbac/bootstrappolicy/policy.go).
- `view` grows as software is added. Flux [adds read access to all its objects](https://github.com/fluxcd/flux2/blob/main/manifests/rbac/view.yaml).
- `list` and `watch` on Secrets [reveal contents, just like `get`](https://kubernetes.io/docs/concepts/security/rbac-good-practices/).
- `get` on `nodes/proxy` [is not read-only](https://kubernetes.io/docs/concepts/security/rbac-good-practices/). It allows running commands in pods and skips audit logging.
- Creating pods [gives access to that namespace's Secrets](https://kubernetes.io/docs/concepts/security/rbac-good-practices/). Token creation and impersonation also escalate.

### Where secrets still leak

| Path | Control |
| --- | --- |
| Logs | Grant per namespace; redact stored logs |
| Environment variables | Pod specs show literal values. Always use `secretKeyRef` |
| ConfigMaps | Do not grant |
| Flux objects | Inline Helm `values` and [`postBuild.substitute`](https://github.com/fluxcd/kustomize-controller/blob/main/docs/spec/v1/kustomizations.md) are readable. Keep secrets in `valuesFrom` and `substituteFrom` |
| Exec, attach, debug | Do not grant. RBAC [cannot limit which commands run](https://kubernetes.io/blog/2026/03/18/securing-production-debugging-in-kubernetes/) |
| Port-forward | Do not grant. It reaches app and database ports (inferred) |
| Files on the agent's machine | No admin kubeconfig, talosconfig or SOPS key there |

### Signing in over Tailscale

- In auth mode the proxy [acts as the caller's Tailscale identity](https://tailscale.com/docs/kubernetes-operator/api-server-access/auth-and-rbac). Tagged devices become a group: the tag, or a group named in a grant. No Kubernetes token is stored.
- The proxy [removes any login or impersonation headers](https://github.com/tailscale/tailscale/blob/main/k8s-operator/api-proxy/proxy.go) the client sends.
- Reaching the proxy [gives no Kubernetes rights by itself](https://tailscale.com/docs/kubernetes-operator/api-server-access/setup-api-over-tailscale).
- On the admin's own untagged laptop, the agent is seen as the admin. This follows from the identity rules above.
- [Ephemeral devices](https://tailscale.com/docs/features/ephemeral-nodes) are removed 30 to 60 minutes after last activity, or at once on `tailscale logout`.
- Tagged devices have [key expiry off by default](https://tailscale.com/docs/features/access-control/auth-keys). A normal tagged device is therefore long-lived access.
- Hosted agents may use [workload identity federation](https://tailscale.com/docs/features/workload-identity-federation), if their platform issues OIDC tokens. This avoids a stored key.
- The proxy itself [may impersonate any user or group](https://github.com/tailscale/tailscale/blob/main/cmd/k8s-operator/deploy/chart/templates/apiserverproxy-rbac.yaml). Protect it like an admin account. Never map the agent to `system:masters`.
- Do not plan on Tailscale's request recorder. It is [no longer offered; existing support ends August 2027](https://tailscale.com/docs/kubernetes-operator/recorder). Use Kubernetes audit logs.
- Without Tailscale login, `kubectl create token` [issues time-limited tokens](https://kubernetes.io/docs/reference/kubectl/generated/kubectl_create/kubectl_create_token/). This suits a later Tailscale replacement.

Example grant. The matching network rule should allow only the proxy's port 443.

```json
{
  "src": ["tag:debug-agent"],
  "dst": ["tag:k8s-operator"],
  "app": {
    "tailscale.com/cap/kubernetes": [
      { "impersonate": { "groups": ["debug-agents"] } }
    ]
  }
}
```

### Talos `os:reader`

Checked against Talos v1.15.0.

- It [cannot read file contents](https://docs.siderolabs.com/talos/v1.15/security/rbac). It also [cannot fetch a kubeconfig or snapshot etcd](https://github.com/siderolabs/talos/blob/v1.15.0/internal/app/machined/pkg/system/services/machined.go).
- It [can read logs, kernel messages, file names and processes](https://github.com/siderolabs/talos/blob/v1.15.0/internal/app/machined/pkg/system/services/machined.go). Process data [includes arguments](https://github.com/siderolabs/talos/blob/v1.15.0/api/machine/machine.proto).
- Logs [include Kubernetes containers](https://github.com/siderolabs/talos/blob/v1.15.0/internal/app/machined/internal/server/v1alpha1/v1alpha1_server.go), with no per-namespace check in that code.
- Since v1.15, sensitive settings are [shown with values as `REDACTED`](https://docs.siderolabs.com/talos/v1.15/security/rbac). Pure secret types stay admin-only.
- `os:operator` is worse: it adds [etcd snapshots and packet capture](https://github.com/siderolabs/talos/blob/v1.15.0/internal/app/machined/pkg/system/services/machined.go).
- Client certificates [last one year by default](https://github.com/siderolabs/talos/blob/v1.15.0/pkg/machinery/constants/constants.go). Use `talosctl config new --roles=os:reader --crt-ttl=1h`.

### MCP servers

- Flux MCP (v0.65.0) masks Secrets by default, but [read-only mode is off by default](https://fluxoperator.dev/docs/mcp/config/).
- Its masking [covers only `data` in Secret objects](https://github.com/controlplaneio-fluxcd/flux-operator/blob/main/cmd/mcp/k8s/export.go). The [log code](https://github.com/controlplaneio-fluxcd/flux-operator/blob/main/cmd/mcp/k8s/logs.go) has no redaction.
- Its Helm chart [grants cluster-admin by default](https://github.com/controlplaneio-fluxcd/charts/tree/main/charts/flux-operator-mcp). Set `rbac.create: false` and `readonly: true`, then bind the custom role. Running it beside the agent is simpler.
- Kubernetes MCP Server can block Secrets, but calls its own controls [best-effort guardrails](https://github.com/containers/kubernetes-mcp-server/blob/main/docs/configuration.md). Its read-only mode can still read Secrets if RBAC allows it.

### Log redaction

- Grafana Alloy's [`loki.secretfilter`](https://grafana.com/docs/alloy/latest/reference/components/loki/loki.secretfilter/) redacts known patterns. Its docs say not to rely on it alone.
- By default it leaves the first 20% of a secret visible. Set `redact_percent = 100`.
- It only cleans logs passing through it. `kubectl logs` skips it. Once monitoring exists, the agent could query redacted logs and lose `pods/log`.

## Unconfirmed

- Nothing here was tested on a cluster.
- Which Tailscale plan limits apply to ephemeral devices.
- Whether the agent's platform can issue OIDC tokens.
- Whether each chosen app logs secrets. Check each one before granting its logs.
- Links to `main` or `master` were read on 2026-12-27 and may change.

## Questions this leaves

1. Where will the agent run: a separate container or VM, or a hosted service? It should not share the admin's login.
2. Which namespaces' logs may it read? Suggested start: Flux and platform components, with no tenant namespaces and no Authentik.
3. Should tenants be told, or asked, before an agent reads their logs?
4. Should Talos access be never, or a one-hour certificate per incident?
5. When monitoring arrives, should direct log access be replaced by redacted logs?
