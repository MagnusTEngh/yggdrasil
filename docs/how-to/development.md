---
what: The tools, the checks, the test cluster, and the lint and docs build commands
when: you need to run, test or build something in this project, or a test cluster run failed
---

# Development

This guide explains how to use the different components of this template.

## Nix Development

Enter the Nix development shell:

```bash
nix develop
```

This provides all the tools defined in `flake.nix`. People, agents, the checks and the test cluster use the same versions:

| Purpose | Tools |
| --- | --- |
| Checks | `prek`, `statix`, `deadnix`, `markdownlint`, `gitleaks`, `flate`, `flux-schema`, `kyverno`, `crane`, `curl`, `jq`, `wget`, `victoria-metrics`, `renovate` |
| Docs | `zensical`, `nixdoc` |
| Python | `uv`, `python` with PyYAML and cryptography |
| Cluster | `talosctl`, `kubectl`, `flux`, `helm` |
| Secrets | `sops`, `age` |
| Backups, and serving stores for them | `restic`, `restic-rest-server`, `versitygw` |
| Serving the fake admin repo | `openssh` |
| A database outside the test cluster, and one for the backup tests | `postgresql` |
| GitHub | `gh` |

`flake.lock` fixes the versions. The exceptions are `talosctl`, `flate` and `flux-schema`, which have their versions and checksums in `flake.nix`. The version of `talosctl` is also the version of Talos on the test cluster. The version of Kubernetes is in `nodes/shared/versions.yaml`. [Renovate](#renovate) updates all of these except `flake.lock`.

Nix tools:

- **Format**: `nix fmt`
- **Lint**: `nix develop -c statix check`
- **Dead code check**: `nix develop -c deadnix --fail .`

## Checks

Run the hooks before you push:

```bash
nix develop -c prek run -a
```

[Checks](../reference/checks.md) explains each one and how to fix a failure.

To see the files that Flux would install, with fake values filled in, open `tests/render/output/rendered.yaml` after running:

```bash
nix develop -c tests/render/run.sh
```

To see what your branch would change in the cluster, as the [summary](../reference/summary.md) for the reviewer, run:

```bash
nix develop -c scripts/summary.py
```

It compares your files with the commit on `origin/main` that your branch started from. It prints a page that starts with `# What this changes in the cluster`.

When you add or change a check, plant a mistake for it in `tests/mistakes/run.sh`. That script proves that every check fails when it should:

```bash
nix develop -c tests/mistakes/run.sh
```

## Test Cluster

`tests/cluster/run.sh` starts a one-node Talos cluster with Cilium and Flux, and removes everything afterwards. It uses only fake values, such as `example.com`.

It installs `main` first and then switches to the commit being tested, because the real cluster also updates from `main`. The machine is the exception: Talos with its settings, Cilium with the Gateway API's kinds, and the Flux Operator start as they are in the commit being tested.

Flux starts the same way as on the real cluster, [from an admin repo](../explanation/architecture.md#how-flux-starts):

1. The script copies the fake admin repo in `tests/cluster/admin-repo/`, as it is on `main`, fills in the names in capitals, such as `COMMIT_BEING_TESTED`, and encrypts its values with a key made for this run. Its certificate for the entrances is fake too, and signs itself.
2. It serves the copy over SSH from the machine it runs on. Only Flux gets the login, and it can only read. It also serves this repo from there, because Flux can't fetch GitHub's merge of a pull request into `main`.
3. Flux starts from that repo, which points it to `main` here, the sample in `tests/cluster/sample/`, the two stand-ins for a game in `tests/cluster/game-servers/` and the app files in `tests/cluster/apps/`.
4. The script replaces the copy with the version from the commit being tested, which points Flux to that commit. Flux updates everything.
5. The script checks that the sample got its value and its secret, and that each app from an app file got its own address, settings, secrets and limits.
6. It saves a record in the database of one app, and checks that the app still finds it while the operator is stopped. Another app uses a Postgres that runs outside the cluster, on the machine that runs the script.
7. It lets one app use up its storage, the shared disk, its memory and its CPU, while another must keep answering and saving. The greedy app must be refused more storage, stopped for too much memory or too many temporary files, and get no more CPU than its limit. It does this with an app in the sandbox and again with one outside it. It backs both up to stores on the machine it runs on, also when the app was already stopped, when the backup fails and when Flux installs the app meanwhile. It runs the restore check of both, which must wait for each other, and again on a backup that lacks a file. For the app with a database, it also runs the check on a backup with an empty table, and restores an older backup with the [restore script](../reference/restore-script.md) while another app must keep answering. It undoes a restore, also one that failed, confirms one, and opens a temporary copy. Then it removes the folders of an app with files and one with a database, deletes the jobs that install storage and databases, and puts everything back to check that nothing is lost. It also gives a folder more room. Some of these apps run in the sandbox and some outside it.
8. It opens the sample by name on the shared entrance, and Flux's page on the admin entrance. It gives the admin of Authentik a made-up passkey, without which the password must not be enough. It invites people, tries invitations that must not work, removes someone, and checks that a stand-in for Discord hears of each changed access group. It checks what people see on the homepage. It starts one of two stand-ins for a game from its start page, and checks that it runs while someone plays, that the other can't start meanwhile, and that it stops afterwards. It checks that Authentik doesn't open with an old rule about an app. It restores a backup in which one of them still exists with the restore script, after the weekly check of it. It logs in to Mealie through Authentik, imports the made-up recipe in `tests/cluster/recipe.html` from GitHub, and restores it in two ways: from a nightly backup and with Mealie's own restore. The weekly check must fail on a backup without recipes. The admin that every Mealie starts with must be refused, except in a temporary copy. On the admin entrance it also looks up measurements and logs of the machine and an app. It causes the problems in `tests/cluster/problems.yaml`, and checks that the daily health check reports them in one message. It also causes the [urgent alerts](../reference/monitoring.md#urgent-alerts), with rules that wait seconds instead of minutes, and checks that each sends a message and nothing else does. A failing disk is the exception, because the machine's disk is made up. Then it asks the cluster about every example of what is refused, and runs the access cases, also as a debugging agent and as the made-up people, who open the apps through Authentik. It removes two people, who must not keep an app open. It changes the access groups of one app, puts Authentik in front of another, gives a third a login of its own and removes a fourth. It checks that monitoring and the login stay within their planned memory, and writes the most memory that the whole cluster used in the summary. Last, it checks that the machine recorded what the agent asked for. That record, the apps' files and the database must still be there after an upgrade of Talos, which here installs the same version again.

The node starts without settings, like a new machine at home, and then gets the ones made from its [machine file](../reference/machine-file.md) in `tests/cluster/nodes/`. The fake private values are in `tests/cluster/admin-repo/nodes/`, and the secrets are new for every run.

### Add an access case

An access case proves that something is refused where it should be. All of them are in `tests/cluster/access-cases.sh`, and the top of that file explains how to add one. Each has an allowed command and a refused one, which should differ in one thing only. If the allowed one fails, so does the run, because then a refusal proves nothing.

### Add an example of what is refused

When you change a rule in `infrastructure/apps/refuse-unsafe.yaml`, add an example to `tests/rules/examples.yaml`. The top of that file explains how. The `rule-examples` hook judges it without a cluster, and the test cluster proves that Kubernetes agrees:

```bash
nix develop -c tests/rules/run.py
```

It prints how many examples were judged as expected.

### Start a run

A run starts by itself when a pull request into `main` is ready for review, and again on every push to it. It is skipped if only `docs/`, `research/` or Markdown files in the top folder changed.

To try a draft, push your branch and wait until the cheap checks pass. Then open [Test Cluster](https://github.com/MagnusTEngh/yggdrasil/actions/workflows/test-cluster.yml), choose **Run workflow** and pick the branch. Or start it from a terminal:

```bash
gh api -X POST repos/MagnusTEngh/yggdrasil/actions/workflows/test-cluster.yml/dispatches -f ref=<branch>
```

A run takes about 45 minutes. Its page shows how long each step took and the most memory in use.

GitHub's runners are the only supported place for now. The script should also work on a Linux computer with `/dev/kvm`, `sudo`, QEMU and about 12 GB of free memory. The commit must be on GitHub, because Mealie imports its recipe from there:

```bash
nix develop -c tests/cluster/run.sh
```

### Try an upgrade

`tests/cluster/upgrade.sh` starts the previous minor version of Talos and Kubernetes instead, and upgrades both with the [upgrade script](../reference/upgrade-script.md) to the versions this repo uses. It checks that an app and its data survive, also when the new Talos version can't start and someone picks the old one in the start menu.

Run it when you change the script, the version of `talosctl` in `flake.nix`, or the one in `nodes/shared/versions.yaml`. Choose **upgrade** under **What to test**, or start it from a terminal:

```bash
gh api -X POST repos/MagnusTEngh/yggdrasil/actions/workflows/test-cluster.yml/dispatches \
  -f ref=<branch> -f 'inputs[test]=upgrade'
```

It takes about 15 minutes. The run's summary then lists **Upgrade Talos** and **Upgrade Kubernetes**, and no line with `FAILED`.

When Talos or Kubernetes moves to a new minor version, change its old version at the top of `tests/cluster/upgrade.sh` too.

### Read a failed run

1. Find the run and its number. It is called "Checks" if it started by itself, and "Test Cluster" if someone started it:

    ```bash
    gh api 'repos/MagnusTEngh/yggdrasil/actions/runs?branch=<branch>' \
      --jq '.workflow_runs[] | [.id, .name, .status, .conclusion, .head_sha] | @tsv'
    ```

2. Read the log. The line starting with `FAILED during` names the step, and the pods, Flux's status and the latest events follow it. If it failed during `Install main`, the sample from `main` did not come up. Unless you changed the test cluster itself, the cause is not in your change:

    ```bash
    job=$(gh api repos/MagnusTEngh/yggdrasil/actions/runs/<run>/jobs --jq '.jobs[] | select(.name | endswith("Test Cluster")).id')
    gh api "repos/MagnusTEngh/yggdrasil/actions/jobs/$job/logs"
    ```

3. If that isn't enough, download the saved files, which are kept for seven days:

    ```bash
    artifact=$(gh api repos/MagnusTEngh/yggdrasil/actions/runs/<run>/artifacts --jq '.artifacts[0].id')
    gh api "repos/MagnusTEngh/yggdrasil/actions/artifacts/$artifact/zip" > test-cluster.zip
    ```

| File | What it holds |
| --- | --- |
| `summary.txt` | The time of each step, the failed step and the most memory in use |
| `state.txt` | Pods, Flux's status and the latest events, as in the log |
| `flux.log` | Logs from Flux |
| `admin-repo-server.log` | Whether Flux could log in to the fake admin repo |
| `store.log`, `second-store.log`, `pings.log` | What the stand-ins for the backup stores and the monitoring were asked |
| `outside-database.log` | What the Postgres outside the cluster wrote |
| `port-forward.log` | Whether `kubectl` could open the temporary copy |
| `public-repo-server.log` | What Flux fetched from the copy of this repo |
| `discord.log` | What the login sent to the stand-in for Discord about access groups |
| `outside.log` | What the health check and the urgent alerts sent to and asked of the stand-in for Discord, GitHub and the machine outside the cluster |
| `kubernetes/` | Every pod's log and description, one folder per namespace |
| `talos-support.zip` | Logs and state from Talos |
| `yggdrasil-test-*.log` | What the machine printed while starting |

A run on your own computer puts the same files in `tests/cluster/output/`.

## Machine Files

`scripts/nodes.py` makes the Talos settings and the node table from the [machine files](../reference/machine-file.md). Its tests need no cluster and take a few seconds:

```bash
nix develop -c tests/nodes/test_nodes.py
```

## Upgrade Script

The tests of `scripts/upgrade.py` use a fake `talosctl` and take a few seconds. The last line is `OK`:

```bash
nix develop -c tests/upgrade/test_upgrade.py
```

## Daily Health Check

The tests of `infrastructure/monitoring/health-check.py` put made-up measurements in a real VictoriaMetrics, and take about 15 seconds. The last line is `OK`:

```bash
nix develop -c tests/health/test_health_check.py
```

## Urgent Alerts

`tests/alerts/alerts.yaml` holds made-up measurements, and which [urgent alerts](../reference/monitoring.md#urgent-alerts) they must cause. The last lines include `SUCCESS`:

```bash
nix develop -c vmalert-tool unittest --files=tests/alerts/alerts.yaml
```

## Backups

The tests of the scripts that copy, check and restore an app's files and database, `backup.sh` and `database.sh` in `infrastructure/apps/chart/files/`, need no cluster and take about a minute. The last line is `OK`:

```bash
nix develop -c tests/backup/test_backup.py
```

## Renovate

`.github/renovate.json` decides [which updates there are and which merge by themselves](../reference/updates.md). The tests run Renovate on this repo and on made-up releases, and take a few seconds. The last line is `OK`:

```bash
nix develop -c tests/renovate/test_renovate.py
```

| Version | How it is found |
| --- | --- |
| Image in an app file | The `image` line |
| Images and Helm charts in `infrastructure/` | The normal lines of Kubernetes and Flux |
| GitHub Actions | The `uses` lines |
| Any other version | A comment on the line above, as below |

```bash
# renovate: datasource=helm depName=cilium registryUrl=https://helm.cilium.io
CILIUM_VERSION=1.20.6
```

The Postgres versions in `infrastructure/postgres-versions/versions.yaml` each stay on their major version. To offer a new one, add a line by hand.

This comment works in `flake.nix`, `nodes/shared/versions.yaml` and the scripts and YAML files in `tests/cluster/`. In `flake.nix`, each checksum of a GitHub release also has the release behind it, such as `# siderolabs/talos v1.15.0`, so that both change together.

`flake.lock` is updated by hand, because Nix can't wait seven days.

## Git Configuration

The template includes:

- `.gitattributes` for file handling and line endings
- `.gitmessage` for commit message template

These files are automatically included when you initialize a git repository.

## Agent Skills and Plugins

Review a skill or plugin before you add it, because it runs with your agent's permissions.

### Skills

A skill is a folder with a `SKILL.md`. Skills are kept in `.agents/skills/`. `.claude` is a symlink to `.agents`, so Claude Code finds them too.

This repo has two of [Flux's official skills](https://fluxcd.io/flux/agent-skills/), `gitops-knowledge` and `gitops-repo-audit`. Update them with the command below, which also checks that the Flux team signed them. Don't edit them by hand:

```bash
nix run nixpkgs#fluxcd-operator -- skills update
```

Install other skills from a GitHub repository with the [skills](https://skills.sh) CLI:

```bash
npx skills@latest add <owner>/<repo>
```

Or copy a skill folder to `.agents/skills/<skill-name>/` by hand.

### Plugins

Install a Claude Code plugin for everyone working on this project:

```bash
claude plugin marketplace add <owner>/<repo> --scope project
claude plugin install <plugin>@<marketplace> --scope project
```

This records the plugin in `.claude/settings.json`. Commit that file.

## Documentation

The docs are built with [Zensical](https://zensical.org/) and organized by [Diataxis](https://diataxis.fr/). Preview the site locally:

```bash
nix develop -c zensical serve
```

Build the site to `site/`. This fails on a broken link:

```bash
nix develop -c scripts/build-docs.sh
```

`docs/llms.txt` is the docs index for LLMs, built from the `what` and `when` frontmatter of every page. Commit it after regenerating it:

```bash
nix develop -c prek run -a llms-txt
```

Follow [Documentation Rules](../reference/documentation-rules.md) before adding or changing docs.
