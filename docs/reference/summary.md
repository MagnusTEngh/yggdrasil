---
what: What the summary of a pull request shows, where to find it, and what it leaves out
when: you review a pull request, or want to know what your change does to the cluster
---

# Summary of a Pull Request

Every pull request gets a summary of what it would change in the real cluster, also drafts and pull requests from a fork. To find it, open **Checks** on the pull request and choose the workflow run called **Checks**. The summary is at the bottom of the run's page, under **Summary for the reviewer**.

!!! warning "The pull request can change its own summary"
    The summary is made with the scripts in the pull request. If it changes anything in `scripts/`, `tests/render/`, `.github/` or `flake.nix`, read those changes first, because the summary could be wrong.

## What it shows

| Part | Content |
| --- | --- |
| **Storage that would be deleted** | At the top, with ⚠️, only if merging would delete storage. Don't merge unless that is the intention. |
| **Apps** | Each new, changed or removed app. A new app is listed with every option, and `(default)` after what its app file leaves out. |
| **Platform** | Each file that is added, changed or removed in a platform part, with the settings that differ. |
| **Storage** | Files that are kept but no longer used, a size the cluster will refuse, and anything that loses its protection against deletion. |
| **Memory, CPU and storage** | What is taken before and after, and what is left on the always-on nodes. |

Numbers under **Left** below 0 have a ⚠️. Too little memory or storage means that an app can't start.

## How storage is judged

Storage counts as deleted if Flux would remove a volume, a space (namespace) or a kind of file that storage depends on, and nothing marks it to stay. It also counts if another chart or job takes the storage over, because the old one can still delete it. These marks count, each only for what installs the file:

| Installed by | Mark |
| --- | --- |
| A Helm chart, such as the one for app files | `helm.sh/resource-policy: keep` |
| A Flux `Kustomization` | `kustomize.toolkit.fluxcd.io/prune: disabled` |
| A `ResourceSet` | `fluxcd.controlplane.io/prune: disabled` |

The database of an app counts as storage too. It also keeps its memory after the app is removed, because it keeps running until the platform admin deletes it.

When a platform part brings another kind that holds data, add the kind to `claims` in `scripts/summary.py`, or to `storage_section` if it has no size.

## What it leaves out

- **Values that could be secret.** The summary shows only a few settings with their values, such as image, memory and version. For the others, such as `settings` in an app file, it gives only the name. Written reasons are left out too, so read them in the app file.
- **The test cluster.** Its apps, sample and fake admin repo don't exist on the real cluster.
- **The admin repo.** The summary can't see it. If the admin repo stops installing a platform part, that isn't shown.
- **Machine files and Talos settings.** Flux doesn't install them.
- **Memory that nobody reserves.** Talos, Kubernetes, Cilium, Flux and some platform parts use memory that isn't counted. Without any apps, a test cluster took [about 6 GB](https://github.com/MagnusTEngh/yggdrasil/issues/15) in a test. Storage and databases that are kept from apps removed earlier aren't counted either.

Until the first [machine file](machine-file.md) is added, it shows only what is taken, not what is left.
