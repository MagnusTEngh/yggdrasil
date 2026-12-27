# Glossary

<!--
Terms used in the code, docs and ADRs. Keep entries alphabetical.

**Example term**
: What it means in this project.
-->

**Access group**
: A named set of people who may open an app instance, such as "family". One person can be in several groups.

**Admin entrance**
: The address that leads to the platform admin's own tools. Nobody else can reach it.

**Always-on node**
: A machine that is never powered off to save energy. Only always-on nodes run the control plane or hold storage volumes.

**App instance**
: One running copy of an app, with its own address, data and access groups. Two instances of the same app share nothing.

**App owner**
: The person who asked for an app instance and answers for it. Owning an app gives no access to the cluster.

**On-demand node**
: A worker-only machine that is powered on when work needs it and off when idle.

**Platform admin**
: The person who runs Yggdrasil itself, approves every change and has access to everything.

**Shared entrance**
: The one address that leads to everyone's web apps. Reaching it does not give access to an app; access groups decide that.
