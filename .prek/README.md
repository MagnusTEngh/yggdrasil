# Prek Hooks

This directory contains hook scripts used by the pre-commit configuration.

## Usage

Every hook uses tools from `flake.nix`, so run them inside `nix develop`. What each one means is in [Checks](../docs/reference/checks.md).

Run all hooks:

```bash
prek run -a
```

Run hooks for one component:

```bash
prek run -a --group nix
```

Run a single hook:

```bash
prek run -a nixfmt
```

## Configuration

The configuration lives in `.pre-commit-config.yaml` at the project root. Hooks are only included if their corresponding component is active.

## GitHub Actions

`.github/workflows/checks.yml` runs every hook on every pull request.
