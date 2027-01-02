---
what: What each check on a pull request means and how to fix a failure
when: a check failed on a pull request or on your computer, or you add or change a check
---

# Checks

The cheap checks run on every pull request, drafts included. They need no cluster and no secrets. The test cluster runs once a pull request is ready for review. A pull request can only merge when **All checks** has passed on a branch that is up to date with `main`.

Run the hooks yourself before you push:

```bash
nix develop -c prek run -a
```

It prints `Passed` or `Failed` for each hook. The versions come from `flake.nix`, so the result is the same as on GitHub.

## On GitHub

Open the failed job and read its log from the bottom.

| Job | What it means | How to fix a failure |
| --- | --- | --- |
| **Hooks** | Every hook in the table below passed. | Find the hook marked `Failed` and look it up below. |
| **Checks catch mistakes** | Every check still fails on a mistake planted for it. | See [A check doesn't catch its mistake](#a-check-doesnt-catch-its-mistake). |
| **Docs build** | The docs site can be built and has no broken links. | Fix the page and line it names. Try it with `nix develop -c scripts/build-docs.sh`. |
| **Summary for the reviewer** | The [summary](summary.md) of what this pull request changes in the cluster could be made. It passes whatever the summary says, also when storage would be deleted. | If it says `could not render this change`, fix the `render` hook first. If it says `could not render what it is compared with`, `main` itself has a problem, so tell the platform admin. |
| **Test cluster needed** | It found out whether the test cluster has to run. Drafts, pull requests into another branch than `main`, and changes to only `docs/`, `research/` or Markdown files in the top folder don't need it. | Run it again. |
| **Test cluster** | A cluster with `main` installed was switched to this pull request, everything came up, everything that must be refused was refused, and the apps' files, a database and the record of debugging agents survived an upgrade of Talos. | [Read the failed run](../how-to/development.md#read-a-failed-run). If it failed during `Install main` and you didn't change the test cluster itself, tell the platform admin. |
| **All checks** | Every other job passed. It fails if one failed, was cancelled or was skipped, except a test cluster that wasn't needed. | Fix the other job. If one was cancelled, run it again. |
| **All cheap checks** | The same without the test cluster, on a draft or a pull request into another branch than `main`. It doesn't allow merging into `main`. | Fix the other job. If you changed the base to `main`, push again to get the full run. |

## Hooks

Run one hook with `nix develop -c prek run -a <hook>`.

| Hook | What it means | How to fix a failure |
| --- | --- | --- |
| `markdownlint` | Markdown files follow the same style. | Fix the line it names. The [list of rules](https://github.com/DavidAnson/markdownlint/blob/main/doc/Rules.md) explains codes such as `MD018`. |
| `llms-txt` | `docs/llms.txt` matches the pages in `docs/`. | The hook has already updated the file, so commit it. If a page has no `what` or `when`, add them. |
| `node-table` | Every [machine file](machine-file.md) is valid and has no addresses, and the [node table](nodes.md) matches them. | If it names a file, fix that. Otherwise the hook has already updated the table, so commit it. |
| `node-tests` | The command that makes Talos settings still works. | Read the name of the failed test. Try it with `nix develop -c tests/nodes/test_nodes.py`. |
| `upgrade-tests` | The [upgrade script](upgrade-script.md) still refuses what it should. | Read the name of the failed test. Try it with `nix develop -c tests/upgrade/test_upgrade.py`. |
| `summary-tests` | The [summary](summary.md) still says the right things and hides what could be secret. | Read the name of the failed test. After adding an option to the app file, also add it to `scripts/summary.py`. Try it with `nix develop -c tests/summary/test_summary.py`. |
| `gitleaks` | No password, key or token was found in any commit. | See [A secret was found](#a-secret-was-found). |
| `app-files` | Every [app file](app-file.md) follows the rules, and its folder has a valid name. Every game server in `start-pages.yaml` has a valid name too, and access groups that exist. The two examples on the app file page are the same as the files that the test cluster runs. | Each line says what is wrong and what to write. If a fingerprint is missing, it shows the full `image` line to paste in. Try it with `nix develop -c scripts/app-files.py`. |
| `health-tests` | The [daily health check](monitoring.md#the-daily-health-check) reports each problem, and nothing when all is well. | Read the name of the failed test. Try it with `nix develop -c tests/health/test_health_check.py`. |
| `alert-tests` | Each [urgent alert](monitoring.md#urgent-alerts) fires when it should, and none when all is well. | It shows which alerts it expected and which it got. Try it with `nix develop -c vmalert-tool unittest --files=tests/alerts/alerts.yaml`. |
| `backup-tests` | The [nightly backup](backups.md) still encrypts, removes old backups on time, makes the second copy and only pings after a success, the restore check fails on a bad backup, and a restore never overwrites anything. | Read the name of the failed test. Try it with `nix develop -c tests/backup/test_backup.py`. |
| `renovate` | [Renovate](updates.md) finds every version in this repo, and only the right updates merge by themselves. | Read the name of the failed test. If a version isn't found, look at its [comment](../how-to/development.md#renovate). Try it with `nix develop -c tests/renovate/test_renovate.py`. |
| `rule-examples` | The rules for what the cluster refuses give the expected answer on every example. | See [An example was judged wrongly](#an-example-was-judged-wrongly). |
| `render` | Everything Flux would install can be filled in with fake values, every file is valid, and the platform's rules refuse none of it. | See [Rendering failed](#rendering-failed). |
| `nixfmt` | Nix files are formatted. | The hook has already formatted them, so commit the change. |
| `statix` | Nix files avoid known bad patterns. | Follow its suggestion, or run `nix develop -c statix fix`. |
| `deadnix` | Nix files have no unused code. | Remove what it names. |

## Rendering failed

The hook starts where the test cluster's Flux does, in the fake admin repo in `tests/cluster/admin-repo/`, and follows it to the sample and to every app file. It also makes a Flux job for each folder in `infrastructure/` that has none in the fake admin repo. It fills in the values from the fake admin repo, downloads Helm charts, and compares every file with the official description of its kind. A new folder is found by itself.

| What you see | What to do |
| --- | --- |
| `variable not set (strict mode): "name"` | A file uses `${name}`, but no such value exists. Fix a spelling mistake, or add a fake value to `tests/cluster/admin-repo/infrastructure/platform-values.yaml`. The platform admin must add the real one to the admin repo before merging. |
| `additional properties 'name' not allowed` | The setting is misspelled or in the wrong place. The line above it names the file's kind and name. |
| `missing property 'name'` | Add the required setting. |
| A message about a missing schema | The kind or its `apiVersion` is misspelled, or the part that brings this kind isn't in the repo. |
| `the app file has problems` | Fix the `app-files` hook first. |
| `would be refused` | The cluster would refuse this file. The message says what to change, and [Rules for Apps](app-rules.md#what-is-refused) lists the rules. A new platform part that needs more than an app may have can be left out of the rules, see [Architecture](../explanation/architecture.md#what-keeps-apps-apart). |
| `every image must end with its fingerprint` | Add `@sha256:…` to the image in the file that the message names. `crane digest <image>` shows it. |
| `could not render everything` | Read the lines above it. Usually a file isn't valid YAML, or a Helm chart or its version doesn't exist. |

To write a `$` that Flux must leave alone, write `$${name}`.

The filled-in files are in `tests/render/output/rendered.yaml`.

## An example was judged wrongly

`tests/rules/examples.yaml` holds examples of what is refused, each beside the closest thing that is allowed. The hook judges them with the [Kyverno CLI](https://kyverno.io/docs/subprojects/kyverno-cli/), and the test cluster with Kubernetes itself. Both use the rules in `infrastructure/apps/refuse-unsafe.yaml`.

| What you see | What to do |
| --- | --- |
| `should be refused, but was allowed` | Your change made a rule weaker. |
| `should be allowed, but was refused` | Your change made a rule too strict. |
| `was refused for another reason` | Another rule refuses the example first. If you only changed a message, update `because` in the example. |
| `kyverno could not judge` or `got no answer` | The rule can't be read, or the example isn't a valid file. |
| `must leave the same platform parts alone` | Write the same names in `refuse-unsafe.yaml` and `keep-apart.yaml`. |
| It passes here and fails only on the test cluster | The two judge a rule differently. Write the rule in a simpler way. |

## A secret was found

The scan reads every commit, so removing the secret in a new commit is not enough.

If it is a real secret that was pushed:

1. **Replace it where it is used, now.** This repo is public, so treat it as stolen.
2. Tell the platform admin.
3. Remove it from the branch's commits, or start a new branch without it.

If it was never pushed, step 3 is enough.

If it is only an example, write it so that it doesn't look real, such as `<token>`. If you can't change the file, add a narrow exception to `.gitleaks.toml` and say why in the pull request.

## A check doesn't catch its mistake

`tests/mistakes/run.sh` plants one mistake at a time in a copy of the repo.

| What you see | What to do |
| --- | --- |
| `NOT CAUGHT` | The check passed although it should fail. Your change probably turned it off or made it skip files. |
| `WRONG ERROR` | The check failed for another reason, shown below it. If a tool only changed its wording, update the expected text in the script. |
| `already fail without a planted mistake` | Fix the **Hooks** or **Docs build** job first. |
