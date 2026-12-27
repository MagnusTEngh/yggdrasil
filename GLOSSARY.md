# Glossary

<!--
Terms used in the code, docs and ADRs. Keep entries alphabetical.

**Example term**
: What it means in this project.
-->

**Always-on node**
: A machine that is never powered off to save energy. Only always-on nodes run the control plane or hold storage volumes.

**On-demand node**
: A worker-only machine that is powered on when work needs it and off when idle.

**Platform admin**
: The person who runs Yggdrasil itself and has access to everything, across all tenants. Not a tenant role.

**Role**
: What a person may do within one tenant: admin, family, friend or guest. The same person can hold different roles in different tenants.

**Tenant**
: A group that owns apps and their data. Every app instance belongs to exactly one tenant, and people from outside use it by being given a role in that tenant. Two tenants can each run their own instance of the same app.
