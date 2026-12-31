---
what: What a debugging agent can see and never do, what turning on log reading means for an app owner, and how its requests are recorded
when: you decide whether agents may read your app's logs, look up what an agent asked for, or change what agents can reach
---

# What Debugging Agents Can See

!!! warning "Only runs on the test cluster so far"
    The access is built and tested, but no agent can connect to the real cluster yet.

A debugging agent is an AI agent that helps the platform admin find out why something is broken. It can look at the cluster, but it can't change anything.

## If you turn on log reading for your app

By default, debugging agents can't read your app's logs. Your app has this line in its [app file](../reference/app-file.md) only if you want to allow it:

```yaml
# The logs are sent to the AI provider and may contain personal data
agentsMayReadLogs: true
```

It means:

- **Logs leave the house.** What the agent reads is sent to the company that runs the AI model. What has been sent can't be taken back.
- **Logs can hold personal data.** Many apps write names, email addresses, internet addresses or what people searched for. Some even write passwords or keys. Nothing is removed before the agent sees it.
- **It counts for the whole app**, for everything its containers and its database write, but not for your other apps.
- **It isn't constant.** An agent only looks when the platform admin has started a session.

Look at your app's own logs first, when you [test it on your computer](../how-to/test-an-app-on-your-computer.md). If other people use your app, ask them too.

To turn it off, remove the line. Agents lose access as soon as the change is merged and Flux has installed it. Without it, the platform admin reads the logs and can still help you.

## What agents can always see

- The state of every app and platform part: whether it runs, its restarts, events, limits, image and settings. Everything in an app file is public anyway.
- The logs of the platform's own parts, except Authentik, which handles logins.

The values of an app's `secrets` are not part of this. Agents see only their names.

## What agents can never do

- Read Secrets or ConfigMaps.
- Run commands in an app, or connect directly to an app or database.
- Change, restart or remove anything.
- Open the pages with [measurements and logs](../reference/monitoring.md), where every app's logs are.
- Reach Talos, which runs the machine and can read every app's logs.

The [test cluster](../how-to/development.md#test-cluster) tries these on every pull request that changes more than docs, except the last one: agents get no login for Talos.

## How it works

The rights belong to a group named `debugging-agents`, in `infrastructure/debugging-agents/access.yaml`. The file lists what agents may read, and Kubernetes refuses the rest. The logs of an app open when its app file adds a permission in the app's own space.

Keep it safe when you add something to the platform:

- A new platform part gets its own permission for its logs, in the file that makes its namespace, such as `infrastructure/storage/namespace.yaml`, or in the file above if it has none of its own. Authentik never does.
- The parts that collect logs may only write errors about themselves, because their warnings can quote a line of an app's log. `infrastructure/monitoring/logs.yaml` sets that.
- Agents can read Flux jobs and the settings of every container. Take secrets from a Secret there, and never write them out. A value that Flux fills in, such as `${domain}`, is written out too, so never use that for a secret.

## The record of what agents asked for

The machine records every request an agent makes, also the refused ones: when, by whom, for what, and whether it was allowed. It doesn't record what the answer contained. Requests are kept for at least 90 days, and longer when there are few: a file is only removed once it is full, 90 days have passed and another one fills up or Kubernetes restarts. There is no backup of it.

Only the platform admin can read the record:

```bash
talosctl --nodes <address> read /var/log/audit/kube/kube-apiserver.log
```

It prints one line of JSON per request. Older files are in the same folder, with a date in their name.

Kubernetes decides what to record from the account that makes the connection. Agents connect through [Tailscale's proxy](https://tailscale.com/docs/kubernetes-operator/api-server-access/auth-and-rbac), which speaks for them, so `nodes/shared/control-plane.yaml` names the proxy's account. Two things follow:

- The proxy must run as a [ProxyGroup](https://tailscale.com/docs/kubernetes-operator/api-server-access), which has that account. If it runs inside Tailscale's operator, or something else speaks for agents, nothing is recorded until its account is named there.
- Anyone else who uses the proxy is recorded too. The field `impersonatedUser` shows who it was.
