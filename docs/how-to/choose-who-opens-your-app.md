---
what: How an app owner chooses the access groups of an app, and whether people log in through Authentik's page or the app's own login
when: you add an app, want to change who may open it, or your app supports login with OpenID Connect
---

# Choose Who Opens Your App

You choose the access groups in your [app file](../reference/app-file.md). The platform admin decides who is in each group. Everyone logs in with the same account for all apps.

## Choose the access groups

1. Pick from the groups in [`access-groups.yaml`](https://github.com/MagnusTEngh/yggdrasil/blob/main/infrastructure/login/access-groups.yaml), such as `family` and `friends`. If none fits, ask the platform admin for a new one.
2. Write them in the app file. Someone in any one of them may open the app:

    ```yaml
    access: [family, friends]
    ```

To close the app to everyone but the platform admin, who can always open it, write `access: []`.

Everyone who may open the app gets it on their homepage at `login.<domain>`.

## Choose how people log in

**Leave out `login` if you are unsure.** People then see Authentik's login page first, and only those in your access groups reach the app. The app needs no settings for this. It has two limits:

- If the app has accounts of its own, people log in there too.
- The app's mobile app, and other programs that use it, probably can't get in.

**Use the app's own login** if the app supports login with OpenID Connect, often called OIDC, OAuth or single sign-on:

1. Add `login: built-in` to the app file.
2. Hand these values to the app in `settings`, under the names in the app's own documentation. For Mealie:

    ```yaml
    login: built-in
    settings:
      OIDC_AUTH_ENABLED: "true"
      OIDC_CONFIGURATION_URL: $(LOGIN_URL)
      OIDC_CLIENT_ID: $(LOGIN_ID)
      OIDC_CLIENT_SECRET: $(LOGIN_SECRET)
    ```

3. Turn off the app's other ways in, such as open sign-up, passwords and guest access.

    Look for an account that every new copy of the app starts with, too. The [larger example](../reference/app-file.md#larger-example) shows how Mealie refuses every password, also the well-known one of its first admin.

!!! warning "The app itself keeps people out"
    With `built-in`, everyone who can reach the shared entrance can reach the app's own pages. Authentik only refuses the login of people outside your access groups. Whatever the app shows without a login is open to all of them.

## When a change takes effect

| Change | When |
| --- | --- |
| Someone gets access | A few minutes after the merge |
| A group or its member loses access, with Authentik's page in front | Within a day, or when they log in again |
| A group or its member loses access, with the app's own login | When the app asks them to log in again, which the app decides |

To shut someone out at once, ask the platform admin. Removing a person from Yggdrasil closes the apps with Authentik's page in front, usually within some minutes.
