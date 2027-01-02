---
what: How a friend proposes an app, from trying it with Docker to a finished pull request, with only a browser and Docker
when: you want to add an app to Yggdrasil, or change one you own
---

# Add an App

You propose an app with one short file in a pull request. The platform admin reads it, and the app is installed after they merge it. You need a [GitHub account](https://docs.github.com/en/get-started/start-your-journey/creating-an-account-on-github), Docker and a browser. You don't need access to anything else.

The example is the notes app Memos, the same as in the Docker guide. Change it to your own app as you go.

!!! warning "Only runs on the test cluster so far"
    You can already propose an app, but it opens for people only when the real cluster runs.

## 1. Try it on your computer

Follow [Test an App on Your Computer](test-an-app-on-your-computer.md), and write down:

- the image and the port
- the memory and CPU limits that worked
- the folders where it saves data
- the internet names it needs

Then read the [Rules for Apps](../reference/app-rules.md). They end with [what you agree to](../reference/app-rules.md#what-you-agree-to).

## 2. Choose one exact version of the image

A name such as `stable` or `latest` can change, so the app file needs a version number and a fingerprint.

1. Find the newest version number in the app's documentation, or under **Tags** where the image is published.
2. Download that version:

    ```bash
    docker pull neosmemo/memos:26.11.3
    ```

3. Copy the fingerprint after `Digest:`. It starts with `sha256:`.

If you build the image yourself, its source code and the image must be public, and GitHub must build it. GitHub's guide to [publishing Docker images](https://docs.github.com/en/actions/publishing-packages/publishing-docker-images) has a finished example under "Publishing images to GitHub Packages". Afterwards, check that `docker pull` works after `docker logout ghcr.io`, because a new image on GitHub is often private.

## 3. Write the app file

1. Open [Yggdrasil on GitHub](https://github.com/MagnusTEngh/yggdrasil) and choose **Fork**, then **Create fork**. This makes your own copy.
2. In your copy, choose **Add file > Create new file**.
3. As the name, write `apps/notes/app.yaml`. Use your app's name instead of `notes`, because it becomes the address. GitHub makes the folders when you type `/`.
4. Write the file. This is all that Memos needs:

    ```yaml
    owner: your-github-name
    image: neosmemo/memos:26.11.3@sha256:544d36b5f2a0747addb16e320bd601fddf626e29d71ddcbd371c3443c2636274
    port: 5230
    memory: 256Mi
    cpu: 0.5
    access: [friends]
    storage:
      /var/opt/memos: 1Gi
    backup:
      nightly:
        file: memos_prod.db
    ```

    [App File](../reference/app-file.md) explains every option. [Choose Who Opens Your App](choose-who-opens-your-app.md) explains `access`.

5. Choose **Commit changes**, then **Create a new branch**, and confirm.

## 4. Tell the platform admin what you need from them

Skip this if none of these fit. Otherwise write to them now:

- **Your app has `secrets`.** [Send them privately](send-an-app-secret.md), never in the pull request.
- **Your app has `nightly` backups, or `database: outside`.** They add a login or password for it.
- **You need a new access group.** They make it. Wait for it, because a check refuses a group that doesn't exist.

## 5. Open the pull request

1. Open **Pull requests** in [Yggdrasil](https://github.com/MagnusTEngh/yggdrasil/pulls), not in your copy, and choose **New pull request**, then **compare across forks**.
2. Choose `MagnusTEngh/yggdrasil` and `main` on the left, and your copy and your new branch on the right. The page should show one new file.
3. Choose **Create pull request**, and give it a title such as `Add Memos for friends`.
4. Fill in the text that is already there, and tick both boxes.
5. Leave **Allow edits by maintainers** on, and choose **Create pull request**.

## 6. Follow it until it is merged

[After you open a pull request](contributing.md#after-you-open-a-pull-request) says what happens next. Nothing runs until the platform admin has approved it, so the checks can wait for hours or days.

If a check fails:

1. Open it and read the log from the bottom. For a mistake in the app file, look for `apps/notes/app.yaml` in the job **Hooks**. Each line below it says what to write instead.
2. Open the file on your branch in your copy, choose the pencil, and correct it.
3. Commit to the same branch. The pull request updates itself, and the checks wait for approval again.

[Checks](../reference/checks.md) explains the others. You don't have to run anything from that page yourself.

The pull request is finished when **All checks** has passed, your branch is up to date with `main`, and the platform admin has no more questions. They merge it, and tell you when the app opens at `notes.<domain>`.

## Change or remove it later

Choose **Sync fork** in your copy first. Then change the file in a new branch and open a pull request as above, without the part about a new app. [Updates](../reference/updates.md) come by themselves. To stop, see [Remove an App](remove-an-app.md).
