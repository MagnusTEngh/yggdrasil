# Contributor Guide

Do you want to add an app? Follow [Add an App](https://github.com/MagnusTEngh/yggdrasil/blob/main/docs/how-to/add-an-app.md) instead of the steps below. You only need a GitHub account, a browser and Docker.

1. Create a branch for your change.
2. Follow the development guide in the documentation.
3. Run `nix develop -c prek run -a`.
4. Open a pull request. Make it a draft if you are not done.

## After you open a pull request

1. **If this isn't your repo, the checks wait for the platform admin.** They look at your change and then approve the run. This happens again when you push.
2. **The cheap checks run**, also on a draft. They look at the files and take a few minutes. One of them, **Summary for the reviewer**, [says what your change does in the cluster](https://github.com/MagnusTEngh/yggdrasil/blob/main/docs/reference/summary.md).
3. **The test cluster runs** once the pull request is no longer a draft, and again on every push. It installs `main`, switches to your change and checks that everything still works. This takes about 45 minutes, and is skipped if you only changed docs or research, including Markdown files in the top folder.
4. **If a check fails**, [Checks](https://github.com/MagnusTEngh/yggdrasil/blob/main/docs/reference/checks.md) explains what it means and how to fix it. Push the fix to the same branch, and the checks run again.
5. **The platform admin reviews and merges.** Every check must have passed, and your branch must be up to date with `main`. If something else merged first, choose **Update branch** on the pull request, and the checks run once more.

Merging releases your change to the real cluster.
