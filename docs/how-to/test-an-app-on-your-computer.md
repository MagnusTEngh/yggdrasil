---
what: How to try an app with Docker on your own computer, with the same kind of limits as in Yggdrasil
when: you want to add an app, or your app works for you but not in Yggdrasil
---

# Test an App on Your Computer

This guide finds the most common problems before you open a pull request. It uses the notes app Memos as an example, so you can follow it once as it is and then change it to your own app. You need no Kubernetes.

Install [Docker Desktop](https://docs.docker.com/get-started/get-docker/) first, or Docker Engine on Linux.

## Start the app

1. Make an empty folder and save this in it as `compose.yaml`:

    ```yaml
    services:
      app:
        image: neosmemo/memos:stable     # your image
        user: "10001:10001"              # any number except 0, which is root
        cap_drop: [ALL]
        security_opt: ["no-new-privileges:true"]
        mem_limit: 256m                  # memory limit
        memswap_limit: 256m              # same number as mem_limit
        cpus: 0.5                        # CPU limit
        ports: ["127.0.0.1:8080:5230"]   # change 5230 to your app's port
        volumes: ["data:/var/opt/memos"] # change to where your app saves data
        networks: [test]
      check:
        image: curlimages/curl:latest
        profiles: [check]
        command: ["-sS", "-o", "/dev/null", "-w", "%{http_code}\n", "http://app:5230"]
        networks: [test]
    volumes:
      data:
    networks:
      test:
        internal: false                  # true closes the internet
    ```

2. Open a terminal in that folder and run:

    ```bash
    docker compose up -d
    ```

3. Open <http://localhost:8080>. The app should appear within a minute.

If it doesn't, run `docker compose logs app` and look at the last lines.

| What you see | What to do |
| --- | --- |
| `permission denied` when saving | The app expects to be root. Look for a "rootless" or "non-root" setting in its documentation. If you build the image, create the data folder in the Dockerfile and give it to your user with `chown`. |
| `permission denied` on a port below 1024 | Set the app to use a higher port, such as 8080. |
| The page doesn't load, but the log looks fine | Check that the last number in `ports` is the port the app uses. |

## Check that data survives a restart

1. Save something in the app, such as a note.
2. Remove the app and start it again. This keeps the storage:

    ```bash
    docker compose down
    docker compose up -d
    ```

3. Open the app. What you saved should still be there.

If it is gone, the app saves somewhere other than the folder in `volumes`.

## Find the right memory limit

1. Use the app normally for a few minutes.
2. See how much memory it uses:

    ```bash
    docker compose stats --no-stream
    ```

3. Set both memory lines to about twice the number under `MEM USAGE`, run `docker compose up -d`, and use the app again.
4. Check that it is still running:

    ```bash
    docker compose ps -a
    ```

    `Up` is good. `Exited (137)` usually means that it ran out of memory, so raise the limit.

Use this number in your app file.

## Check what works without internet

An app in Yggdrasil reaches nothing on the internet unless you list it.

1. Change `internal: false` to `internal: true`, and start the app again:

    ```bash
    docker compose down
    docker compose up -d
    ```

2. Your browser can't open the app now, so ask from inside:

    ```bash
    docker compose run --rm check
    ```

    `200` means that the app answers. A number starting with 3 is a redirect, often to a login page, and is fine too.

3. Read the log with `docker compose logs app`. A line about a name that can't be found, such as `bad address 'api.example.com'`, shows something the app wants to reach.
4. If the app needs that name, [list it in your app file](../reference/app-file.md#internet). If it is only for update checks or usage statistics, turn that off in the app instead.
5. Change the line back to `internal: false`.

## Try the sandbox (optional, Linux only)

Images you build yourself run in a [sandbox](../reference/app-rules.md#the-sandbox), gVisor. If you can, try it there. The checks on your pull request read your app file but don't start your app, so otherwise its first time in the sandbox is after the merge.

1. [Install gVisor](https://gvisor.dev/docs/user_guide/install/) and [add it to Docker](https://gvisor.dev/docs/user_guide/quick_start/docker/).
2. Add the line `runtime: runsc` under `image:`, and run `docker compose up -d`.
3. Open the app and use it. It may be a little slower, but everything should work.

## Clean up

This deletes the test app and everything you saved in it:

```bash
docker compose down --volumes
```

Next, [add the app](add-an-app.md).
