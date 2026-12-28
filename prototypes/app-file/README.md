# Prototype: the app file

Throwaway. Rough versions for [Prototype adding a new app](https://github.com/MagnusTEngh/yggdrasil/issues/24), not used by anything. Zeros stand in for real image digests.

- `a-short/`: only what differs from the safe defaults.
- `b-everything/`: every option written out.
- `c-compose/`: the Docker file from the test guide, plus a Yggdrasil part.
- `chart/`: a rough chart that turns the files in `a-short/` into Kubernetes files. Login, backup and secrets are only printed as notes. Nothing has been run on a cluster.

Try it with `./try.sh`, which needs `helm`. It renders both apps and shows which mistakes are refused.
