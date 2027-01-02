# Glossary

<!--
Terms used in the code, docs and ADRs. Keep entries alphabetical.

**Example term**
: What it means in this project.
-->

**Access case**
: A test on the test cluster that something is refused where it should be, paired with the same thing where it is allowed.

**Access group**
: A named set of people who may open an app instance, such as "family". One person can be in several groups.

**Admin entrance**
: The address that leads to the platform admin's own tools. Nobody else can reach it.

**Admin key**
: The platform admin's own key, which opens every encrypted file in the admin repo.

**Admin repo**
: The private repo, named Mímisbrunnr, that holds encrypted secrets, addresses, names and the platform admin's guides. Avoid "private repo" and "secret repo".

**Always-on node**
: A machine that is never powered off to save energy. Only always-on nodes run the control plane or hold storage volumes.

**App file**
: The one file that describes a web app instance: its image, limits, access groups, backup choice and the internet names it may reach. Game servers don't use it yet.

**App instance**
: One running copy of an app, with its own address, data and access groups. Two instances of the same app share nothing.

**App owner**
: The person who asked for an app instance and answers for it. Owning an app gives no access to the cluster.

**Backup choice**
: What an app instance states about its backups: nightly, or none with a written reason.

**Backup store**
: A place outside the cluster that keeps the encrypted backups. Each app instance has its own folder and password there.

**Built-in login**
: An app's own way to log people in with their Authentik account. An app without one gets Authentik's login page in front.

**Cheap checks**
: The checks that run on every pull request, drafts included, without starting a cluster.

**Cluster key**
: The key the cluster uses to read its own secrets. It cannot open the secrets that control the machines.

**Coding agent**
: An AI agent that writes code and opens pull requests. It works on the test cluster and never connects to the real one.

**Daily health check**
: A check of the whole cluster every morning. It sends a message only when something needs attention.

**Debugging agent**
: An AI agent that looks at the real cluster to find out what is wrong. It changes nothing and only suggests what to do.

**Flux job**
: One Flux `Kustomization` or `HelmRelease`: it installs one part from Git and keeps the cluster matching it. Every app instance has its own.

**Homepage**
: The page people see after they log in, with the apps that their access groups may open.

**Invitation**
: A link that lets one person make an account in one access group. It works once, and for 48 hours.

**Machine file**
: The one public file that describes a machine: its hardware, wattage and labels. Its Talos settings and its row in the node table are made from it.

**Node table**
: The generated page that lists every machine from the machine files, without addresses.

**On-demand node**
: A worker-only machine that is powered on when work needs it and off when idle.

**Passkey**
: A way to log in with a finger, a face or the code of a device instead of a password. The device or a password manager keeps it.

**Platform admin**
: The person who runs Yggdrasil itself, approves every change except routine app updates, and has access to everything.

**Platform part**
: Something every app instance depends on, such as the network, login or the operator that runs the databases. Only the platform admin merges its updates.

**Platform rule**
: Something every app instance must follow, such as stating its backup choice. Breaking one fails the checks, and the cluster refuses what it can see itself, such as an app that runs as root.

**Recovery copy**
: The sealed, printed set of what is needed to recover Yggdrasil after a total loss, kept away from the cluster.

**Restore check**
: The weekly proof that a backup works. Each app instance's newest backup is restored into a temporary space and its files and database are checked, without starting the app.

**Sandbox**
: An extra wall between an app and the machine it runs on. Every app runs in it unless its app file gives a reason, such as a well-known image.

**Second copy**
: An extra copy of an app instance's backups in another backup store. It is off unless the app file asks for it.

**Shared dashboard**
: The page with statistics that every user can open. An app instance appears there only if its app owner has turned it on.

**Shared entrance**
: The one address that leads to everyone's web apps. Reaching it does not give access to an app; access groups decide that.

**Sign of life**
: A regular ping from the cluster to a machine outside it. When it stays away, that machine warns the platform admin.

**Space**
: The Kubernetes namespace that belongs to one app instance. Its Flux job can only change things there.

**Start page**
: The web page where players start a game server. Everyone in the access groups that may play can use it, and the server stops by itself when nobody is playing.

**Summary**
: The page that says in plain words what a pull request would change in the cluster. The checks make it for the reviewer.

**Temporary copy**
: An app instance restored from its backup in a space of its own, beside the real one. The platform admin opens it to see that the backup works, and then removes it.

**Test cluster**
: A short-lived copy of Yggdrasil with fake values, used to try a change before it reaches the real one. It holds no real data or secrets.

**Urgent alert**
: A message on Discord at once, day or night, about one of the few things that can't wait for the daily health check.

**Well-known image**
: An image published by the makers of a widely used open source app. It may run outside the sandbox, whoever asked for the app.
