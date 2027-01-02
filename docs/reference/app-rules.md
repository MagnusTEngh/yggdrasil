---
what: The rules every app instance follows, such as the sandbox, resource limits, internet access and removal, and what a friend agrees to
when: you want to add an app, review one, or need to know what an app may do and who decides
---

# Rules for Apps

!!! warning "Only runs on the test cluster so far"
    This page describes what has been decided. [What is refused](#what-is-refused) already works. So do [internet access](#internet-access), [access groups](#who-can-open-an-app), storage, databases and the nightly [backup](backups.md) with its weekly check. So do [the sandbox](#the-sandbox) and the [limits](#memory-cpu-and-storage). [App File](app-file.md) says which options already work.

[Add an App](../how-to/add-an-app.md) goes through all the steps, from trying it on your own computer to the finished pull request.

## What you write

You add one [app file](app-file.md) and choose from its options. You don't write your own Kubernetes files. If your app needs an option that doesn't exist, ask the platform admin.

## Images

| Image | Must run in the sandbox | Patch and minor updates |
| --- | --- | --- |
| Well-known: published by the makers of a widely used open source app | No | Merge by themselves after 7 days |
| Anything else, such as one you built | Yes | Merge by themselves after 7 days |

- An update merges by itself only if its release date is known. [Updates](updates.md) explains when, and what happens when one breaks your app.
- The image decides, not the person who asked for the app.
- For an image you build yourself, the source code and the image are public, and GitHub builds the image from that source.
- The app file names one exact version of the image, so that it can't be swapped afterwards.

## The sandbox

The sandbox is [gVisor](https://gvisor.dev/docs/), an extra wall between an app and the machine. An app runs in it unless its app file has `outsideSandbox` with a reason. The platform admin accepts only two reasons:

1. **The image is well-known**, as in the table above. Write whose image it is.
2. **The app can't work in the sandbox.** This is a last resort. First change its settings, change the app or pick another one. Write what fails.

What is different in the sandbox:

- The sandbox itself uses some of the app's memory, about 45 MB when the app does nothing. If an app is stopped for using too much, give it a little more.
- Reading and writing many small files is slower.
- `/tmp` starts empty. Files that the image has there are missing.
- Access, internet names, limits and backups work the same as outside it.

Databases run by the platform stay outside the sandbox, because it [slows them down](https://gvisor.dev/docs/user_guide/production/). That needs no reason in the app file.

## Database

Use what the app supports best. SQLite is a good choice for a small app, because a separate Postgres uses more memory. In the sandbox, turn off SQLite's WAL mode if the app lets you, because [damaged files have been reported](https://github.com/gke-labs/kube-agents/issues/610).

An app that needs Postgres gets [one of its own](app-file.md#database):

- Only the app itself, its backup and the operator that runs the databases can reach it. An operator is a program that sets up and repairs databases by itself.
- The platform admin decides which versions there are, and installs small updates for all databases together.
- An app may stay on an older major version for as long as Postgres supports it. Before a jump to a newer one, the app owner and the platform admin agree on a time, because the app stops meanwhile.
- If the operator is down, databases keep running, but nothing is repaired or changed until it is back.

## Memory, CPU and storage

Each app states its own limits, database included. There is no fixed maximum: the platform admin approves the numbers, and the [summary](summary.md) of the pull request shows how much is left on the machine.

| Resource | At the limit | Reserved for the app |
| --- | --- | --- |
| Memory | The app is stopped and restarted. | Yes, unless the app file says shared |
| CPU | The app becomes slower. | No, it is shared up to the limit |
| Storage | The app can't save more. Other apps are not affected. | Always |
| Temporary files, 1 GB per app | The app is restarted without them. | No |

An app with shared memory reserves less than its limit. It fits more easily, but it is among the first to be stopped if the machine runs out.

## Who can open an app

- Only people in the access groups in the app file, and the platform admin. [Choose Who Opens Your App](../how-to/choose-who-opens-your-app.md) shows how to write them.
- Only the platform admin puts people in a group. An app owner can't.
- An app without its own Authentik login gets Authentik's login page in front.

## Internet access

An app reaches nothing on the internet unless the app file lists it by name, such as `api.example.com`. "The whole internet" is possible with a written reason. [App File](app-file.md#internet) shows how to write both.

An app doesn't use Tailscale's own names or logins, only its address on our domain, so that Tailscale can be replaced later.

These are always closed, and no option opens them:

- other apps, also through the shared entrance. An app with `login: built-in` can reach Authentik there, and so the login pages of other apps, but not the apps
- the cluster's controls and the machine
- the home network and Tailscale
- DNS servers other than the cluster's own, on the usual ports 53 and 853

## What is refused

The checks on the pull request, and the cluster itself, refuse an app that breaks one of these rules. With an app file, you only choose the limits, the user and the image, and the rest is taken care of. They matter most for an app whose Kubernetes files are written by hand, such as a game server.

| Refused | What is allowed |
| --- | --- |
| Running as root | Any other user, with `runAsNonRoot: true` |
| Special privileges, such as `privileged`, added capabilities or a turned off `seccompProfile` | None |
| The machine's files, and folders on the home network | The app's own volumes, settings and secrets |
| The machine's network, ports or processes, also through a health check with a `host` | The app's own network |
| A `NetworkPolicy`, `externalIPs`, a Service that opens a port on the machine, or one with a `tailscale.com/` annotation | A Service inside the cluster. The platform decides who can connect |
| No memory limit or no CPU limit | Both, on every container |
| An image without an exact version | An image that ends with its fingerprint, `@sha256:…` |

An app written by hand can only install a [short list of kinds](../explanation/architecture.md#what-an-apps-flux-job-can-reach), such as a Deployment, a Service and a volume. Only the cluster refuses other kinds.

An app file is also refused, by both, without an app owner, a backup choice or a list of access groups. For an app written by hand, the platform admin looks at those.

The cluster leaves only the platform parts alone that need more than an app may have. They are listed by name in `infrastructure/apps/refuse-unsafe.yaml`.

## Help when something fails

1. Run the app on your own computer with the same limits.
2. If it works there, ask the platform admin, who sends you the relevant log lines privately.
3. A debugging agent may look at the logs only if you turned that on in the app file. Read [what that means](../explanation/debugging-agents.md) first.

## Stopping and removing an app

- The platform admin may stop an app at once if it harms others or is a security risk, and otherwise after 14 days' notice.
- The app's files and database are kept for 30 days after removal, then deleted by hand. The newest backup is kept for three more months, or deleted at once if you ask. The steps are in [Remove an App](../how-to/remove-an-app.md).

## What you agree to

You accept this with a tick in your first pull request:

- The app's setup is public, and the platform admin can technically read all its data. [Measurements and Logs](monitoring.md) says what is collected.
- Up to 24 hours of data can be lost, and there is no promise of uptime.
- You answer for your app and what is stored in it. Nothing illegal, and no crypto mining.
- The platform admin may stop the app, as described above.
