# Private app addresses over Tailscale

Ticket: #10

Checked on 2026-12-27 against Cilium 1.20.6, Talos 1.15.0 and the Tailscale docs of that day.

## Answer

- Use **one Cilium Gateway**, exposed by the Tailscale operator as **one standalone Tailscale device**.
- Point **one public wildcard record** (`*.apps.example.com`) at that device's Tailscale IP.
- Let **cert-manager** get **one wildcard certificate** with a DNS-01 challenge.
- Share that one device with people outside the tailnet. The names should work for most of them.
- Give **Minecraft its own Tailscale LoadBalancer Service** and its own DNS record.
- Test two things before building on this: Cilium's Gateway behind the Tailscale proxy, and sharing an operator-made device.

## Options

| Option | Own domain and HTTPS | Works for shared people | Extra parts | Verdict |
| --- | --- | --- | --- | --- |
| Cilium Gateway + operator Service + public DNS | Yes | Yes, with two caveats below | cert-manager | **Recommended** |
| Same, with split DNS | Yes | No (inferred) | cert-manager, DNS server, ExternalDNS | More to run |
| Tailscale operator Ingress | No, `ts.net` names only | Standalone only | None | Fallback |
| Envoy Gateway + operator | Yes | Same as first row | cert-manager, Envoy Gateway | If the Cilium test fails |
| Operator `ProxyGroup` (high availability) | Depends on layer | No | Tailscale Services | Avoid for now |

## Findings

### Gateway or Tailscale Ingress

- Tailscale's Ingress only serves HTTPS on a MagicDNS (`ts.net`) name. It cannot use our domain. [Limitations][ts-limits]
- Tailscale's own guide for custom domains uses a Gateway behind a `loadBalancerClass: tailscale` Service. It uses Envoy Gateway, not Cilium. [Guide][ts-byod]
- Cilium can set the same class through `CiliumGatewayClassConfig`, field `spec.service.loadBalancerClass`. That resource is still alpha. [Cilium docs][cil-class]
- The operator's proxy forwards tailnet traffic to the Service's cluster IP. [Operator ingress][ts-ingress]
- `ProxyGroup` publishes a Tailscale Service, not a normal device. [Operator ingress][ts-ingress] Sharing those is still an open request. [Issue 20360][i20360]

### DNS

- Tailscale supports public records that point at Tailscale IPs. Anyone can look them up, but only allowed devices can connect. [DNS docs][ts-dns]
- Some routers and providers block such answers (DNS rebinding protection). Tailnet members can be fixed centrally: send our domain to a public resolver with a restricted nameserver. [Rebinding FAQ][ts-rebind]
- Shared people use their own tailnet's DNS settings, so that fix should not reach them. They would change their own DNS. (Inferred.)

### Certificates

- DNS-01 issues wildcard certificates and works for servers that are not public. [Challenge types][le]
- cert-manager supports wildcard Gateway listeners. Set `config.gatewayAPI.enabled: true`. [cert-manager][cm]

### People outside the tailnet

- Sharing is on all plans. The IPv4 address is normally the same for the recipient. If it is already taken there, they get a different one, and our public record fails for them. [Sharing][ts-share]
- Sharing does not raise the user count. [Inviting vs sharing][ts-invite] The Personal plan has 6 users, 50 tagged resources and 3 access groups. [Pricing][ts-price] So 20 to 30 people means mostly shares.
- The recipient must be Owner, Admin or IT admin of their own tailnet. [Sharing][ts-share]
- The "tagged" warning is about recipients: a machine cannot be shared *with a tag*. It does not say a tagged machine cannot be shared. [Sharing][ts-share] A user did share one successfully. [Issue 17399][i17399] This matters because the operator tags every proxy. [Tags][ts-tags]
- Some users report that rules with a tag as destination fail for shared people. A September 2026 reply could not reproduce it. Workaround: put the device's IP in the rule. [Issue 14445][i14445]
- Sharing the Gateway exposes **every app on it** to that person at network level. Tailscale rules see ports, not hostnames. Login must protect each app, or groups need separate Gateways. (Inferred.)

### Cilium settings

```yaml
kubeProxyReplacement: true
socketLB:
  hostNamespaceOnly: true
gatewayAPI:
  enabled: true
```

- The Gateway needs the first and last settings, plus the L7 proxy (on by default) and the Gateway API CRDs. [Cilium docs][cil-gw]
- Tailscale requires the socket setting for exposed Services when kube-proxy is replaced. [Compatibility][ts-compat] Cilium also names it for gVisor, which the map plans to use. [Cilium docs][cil-kpr]
- Add Talos's own Cilium values too. [Talos guide][talos-cil]
- Avoid Gateway host network mode. It turns off the LoadBalancer Service. [Cilium docs][cil-gw]
- The kernel must support `TPROXY`, or connections time out. [Cilium docs][cil-gw] Talos's kernel config includes it. [Talos kernel config][talos-kernel]

**Cilium issue 42659:** closed, but no fix is linked. It covers 1.18.3 up to, not including, 1.19.0. The reporter ran the old kernel 5.10. [Issue][i42659] Talos 1.15.0 ships kernel 7.3.10. [Release][talos-rel] We are outside the reported range, but this is not proof of a fix. After install, check from the host that a cluster IP answers.

### Apps calling each other by name

- The operator writes the Tailscale IP into the Service status. [Source][ts-svc] Cilium turns those IPs into local load-balancer addresses, without checking the class at that step. [Source][cil-conv]
- So apps should reach Authentik by its normal name, with no DNS tricks. (Inferred from source, not tested.)

### Minecraft

- A Service with `loadBalancerClass: tailscale` carries TCP and UDP. [Operator ingress][ts-ingress]
- Its own device can be shared without sharing the apps.
- Cilium also supports `TCPRoute` and `UDPRoute` on the Gateway. [Cilium docs][cil-gw] That saves a device but ties game access to app access.

## Unconfirmed

- No official source shows Cilium's Gateway behind the Tailscale operator. A commenter on [Cilium issue 43493][i43493] mentions using a Tailscale LoadBalancer with it. That issue also reports cross-node Gateway timeouts, so retest when a second node joins.
- Sharing an operator-made proxy device, end to end.
- Whether the Tailscale IP survives a rebuild. Losing the proxy's Secret probably means a new IP, a DNS change and new shares.
- Whether 42659 was fixed on purpose. The 1.18.9, 1.19.3 and 1.20.6 changelogs do not name it.

## Questions this leaves

1. Is it acceptable that anyone can look up the Gateway's Tailscale IP? The alternative is running a DNS server, which shared people probably cannot use.
2. One Gateway for everyone, protected by login, or a separate one for the platform admin's tools? Separate is safer.
3. Who gets one of the 6 user seats, and who gets a share?
4. For the rare person whose shared IP differs: a manual hosts entry, or a user seat?

[ts-limits]: https://tailscale.com/docs/kubernetes-operator/reference/limitations
[ts-byod]: https://tailscale.com/docs/solutions/kubernetes-operator-byod-gateway-api
[ts-ingress]: https://tailscale.com/docs/kubernetes-operator/ingress
[ts-dns]: https://tailscale.com/docs/reference/dns-in-tailscale
[ts-rebind]: https://tailscale.com/docs/reference/faq/dns-rebinding
[ts-share]: https://tailscale.com/docs/features/sharing
[ts-invite]: https://tailscale.com/docs/reference/inviting-vs-sharing
[ts-price]: https://tailscale.com/pricing
[ts-tags]: https://tailscale.com/docs/kubernetes-operator/reference/tags
[ts-compat]: https://tailscale.com/docs/kubernetes-operator/reference/compatibility
[ts-svc]: https://github.com/tailscale/tailscale/blob/main/cmd/k8s-operator/svc.go
[i20360]: https://github.com/tailscale/tailscale/issues/20360
[i17399]: https://github.com/tailscale/tailscale/issues/17399
[i14445]: https://github.com/tailscale/tailscale/issues/14445
[cil-class]: https://docs.cilium.io/en/stable/network/servicemesh/gateway-api/parameterized-gatewayclass/
[cil-gw]: https://docs.cilium.io/en/stable/network/servicemesh/gateway-api/gateway-api/
[cil-kpr]: https://docs.cilium.io/en/stable/network/kubernetes/kubeproxy-free/
[cil-conv]: https://github.com/cilium/cilium/blob/v1.20.6/pkg/loadbalancer/reflectors/conversions.go
[i42659]: https://github.com/cilium/cilium/issues/42659
[i43493]: https://github.com/cilium/cilium/issues/43493
[talos-cil]: https://docs.siderolabs.com/kubernetes-guides/cni/deploying-cilium
[talos-kernel]: https://github.com/siderolabs/pkgs/blob/main/kernel/build/config-amd64
[talos-rel]: https://newreleases.io/project/github/siderolabs/talos/release/v1.15.0
[le]: https://letsencrypt.org/docs/challenge-types/
[cm]: https://cert-manager.io/docs/usage/gateway
