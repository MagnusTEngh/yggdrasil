# Managing Talos and Flux from a public and a private repo

> Written before separate tenants were dropped from the plan. Read "tenant" as "app instance", and ignore the advice on tenant repos.

Ticket: #9

Checked 2026-12-27 against Talos 1.15.0, Flux 2.10.2 and Flux Operator 0.65.0.

## Answer

- **Flux:** install the Flux Operator with Helm and describe Flux in one `FluxInstance`. Do not use `flux bootstrap`.
- **Repos:** make the private repo Flux's entry point. It registers the public repo as a second source and supplies the real values. The public repo never mentions the private one.
- **Talos:** use plain `talosctl gen config`. Keep generic patches public. Keep site patches and the sops-encrypted secrets bundle private. Never commit generated config.
- **Avoid talhelper:** it is archived. If the script gets annoying, move to TOPF.
- **Tenants:** register each tenant repo from the private repo, because the registration contains names.

## Options

| Choice | For | Against |
| --- | --- | --- |
| **talosctl + sops** (recommended) | Official workflow; patches can come from both repos | Needs a small script |
| TOPF 0.7.0 | Reads sops files itself; shows a diff first | Pre-1.0; expects one patch folder |
| talstomize 1.0.8 | Reads sops bundles; diff and validation | Another tool to track; does not run upgrades |
| talhelper | Built-in sops support | Archived and abandoned |
| **Flux Operator** (recommended) | Declarative; includes the web UI; no Git write access | One more controller; AGPL-3.0 |
| `flux bootstrap` | No extra controller | Commits Flux manifests to Git; needs a GitHub token |
| **Private repo as entry** (recommended) | Public repo stays generic and testable | The private repo must exist first |
| Public repo as entry | Easier to follow for readers | Reveals the private repo's address |

## Findings

### Flux with two repos

- A `Kustomization` points at one source object, so each repo gets its own ([spec](https://github.com/fluxcd/kustomize-controller/blob/main/docs/spec/v1/kustomizations.md#source-reference)). The official sops guide [registers a separate secrets repo](https://fluxcd.io/flux/guides/mozilla-sops/) this way.
- Repos meet inside the cluster. The private `Kustomization` decrypts and creates a Secret. The public one reads it with [`postBuild.substituteFrom`](https://github.com/fluxcd/kustomize-controller/blob/main/docs/spec/v1/kustomizations.md#post-build-variable-substitution). The Secret should be in the [same namespace](https://github.com/fluxcd/kustomize-controller/blob/main/api/v1/kustomization_types.go).
- Helm apps can read values from a Secret with [`valuesFrom`](https://github.com/fluxcd/helm-controller/blob/main/docs/spec/v2/helmreleases.md#values-references), in the same namespace as the `HelmRelease`.
- `dependsOn` [sets the order](https://github.com/fluxcd/kustomize-controller/blob/main/docs/spec/v1/kustomizations.md#dependencies): values first, then the platform.
- **Trap:** an undefined `${var}` [silently becomes empty](https://github.com/fluxcd/kustomize-controller/blob/main/docs/spec/v1/kustomizations.md#post-build-variable-substitution). Do not mark the values Secret optional, and run `flux envsubst --strict` in checks.
- Decryption is set per `Kustomization`, with the age key in a [Secret entry ending in `.agekey`](https://github.com/fluxcd/kustomize-controller/blob/main/docs/spec/v1/kustomizations.md#age-secret-entry). The entry-point sync needs a [small patch](https://fluxoperator.dev/docs/instance/customization/) if it holds encrypted files itself.

Both objects below live in the private repo:

```yaml
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: platform-values
  namespace: flux-system
spec:
  interval: 10m
  prune: true
  wait: true
  path: ./values
  sourceRef: {kind: GitRepository, name: flux-system}
  decryption: {provider: sops, secretRef: {name: sops-age}}
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: platform
  namespace: flux-system
spec:
  dependsOn: [{name: platform-values}]
  interval: 10m
  prune: true
  path: ./infrastructure
  sourceRef: {kind: GitRepository, name: platform-public}
  postBuild:
    substituteFrom: [{kind: Secret, name: platform-values}]
```

### Flux Operator or bootstrap

- Flux's own docs list [the operator as an install method](https://fluxcd.io/flux/installation/).
- The [web UI](https://fluxoperator.dev/web-ui/) is part of the operator and supports OpenID Connect login.
- `flux bootstrap` needs a [GitHub token](https://fluxcd.io/flux/installation/bootstrap/github/). Its deploy key stops working if that token expires.
- The `flux-operator install` command is [meant for testing](https://fluxoperator.dev/docs/guides/cli/). Use Helm for the real cluster.

### Talos configuration

- Sidero recommends [storing patches and the secrets bundle, then regenerating](https://docs.siderolabs.com/talos/v1.15/configure-your-talos-cluster/system-configuration/reproducible-machine-configuration). Generated files should be discarded. Pin the Talos and Kubernetes versions too.
- `--config-patch` is [repeatable and reads files](https://docs.siderolabs.com/talos/v1.15/reference/cli). That allows public and private patches together.
- `sops exec-file` [runs a command with a temporary decrypted file](https://github.com/getsops/sops/blob/main/cmd/sops/main.go).
- talhelper's README says it is [archived and abandoned](https://github.com/budimanjojo/talhelper), and suggests TOPF or talstomize.
- TOPF is [tested with Talos 1.14 and 1.15](https://github.com/postfinance/topf) and [decrypts sops files automatically](https://postfinance.github.io/topf/latest/secrets/).
- Flux does not apply Talos config in this design. The admin runs that step.

### Starting from nothing

1. Get the age private keys from offline storage, and clone both repos.
2. Generate the config, then [apply it](https://docs.siderolabs.com/talos/v1.15/getting-started/getting-started) to the machine in maintenance mode.
3. Run `talosctl bootstrap` once, then fetch the kubeconfig.
4. Install the Flux Operator with Helm.
5. Create two Secrets by hand: the age key, and a read-only [deploy key](https://docs.github.com/en/authentication/connecting-to-github-with-ssh/managing-deploy-keys) for the private repo.
6. Apply the `FluxInstance`. Flux does the rest.

Data is a separate restore. The age keys must survive outside the cluster and outside Git.

### Layout and tenants

- Flux calls this pattern [repo per team](https://fluxcd.io/flux/guides/repository-structure/#repo-per-team): an admin repo registers the other repos.
- The [official example](https://github.com/fluxcd/flux2-multi-tenancy) gives each tenant a namespace, a service account, a `GitRepository` and a `Kustomization`. Tenant credentials are sops-encrypted in the admin repo.
- `multitenant: true` in the `FluxInstance` turns on [Flux's lockdown](https://fluxcd.io/flux/installation/configuration/multitenancy/). It blocks cross-namespace references and remote bases, and applies changes as the tenant's service account.
- The lockdown does not limit where tenants pull from. The example adds admission policies for that.

```text
public repo                private repo
├── infrastructure/        ├── clusters/home/   # entry point
├── apps/                  ├── values/          # sops
├── policies/              ├── tenants/         # sops credentials
├── talos/patches/         └── talos/           # secrets bundle, site patches
└── tests/values/          # fake values for the test cluster
```

## Unconfirmed

- The private-entry layout is inferred from documented features. No official example shows this exact split.
- The `sops exec-file` and `talosctl` combination was not run. It may need `--no-fifo`.
- The YAML above was not applied to a cluster.
- The operator's memory use on a 16 GB node was not measured.

## Questions this leaves

1. Is the private repo acceptable as the entry point?
2. Should Talos and Flux use separate age keys? Recommended: yes, so the cluster never holds the key to its own Talos secrets.
3. Where are the offline copies of the age keys kept?
4. Should the cluster follow the public `main` branch, or a pinned release? Pinned is safer; `main` is simpler.
5. Turn the tenant lockdown on from day one? Recommended: yes, so apps are built to fit it.
