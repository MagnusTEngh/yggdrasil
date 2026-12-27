---
what: How an app owner gives the platform admin a secret that their app needs
when: your app needs a password or key from an outside service
---

# Send a Secret for Your App

Most passwords an app needs are randomly generated for you. Use this guide only for a secret that you have to supply, such as a key for an outside service.

1. Create a key used only by this app, with as few permissions as the service allows.
2. Send it to the platform admin in an end-to-end encrypted chat, such as Signal, with disappearing messages turned on. Say which app instance it is for.
3. Wait for the platform admin to confirm that it has been added.

Never put a secret in an issue, a pull request or a commit, not even encrypted. This repo is public, and its history is kept.

The platform admin can read the secret. If it leaks or you no longer trust it, delete it at the service and send a new one.
