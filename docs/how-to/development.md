---
what: Setup, test, lint and docs build commands for each component
when: you need to run, test or build something in this project
---

# Development

This guide explains how to use the different components of this template.

## Nix Development

Enter the Nix development shell:

```bash
nix develop
```

This provides all the tools and dependencies defined in `flake.nix`.

Nix tools:

- **Format**: `nix fmt`
- **Lint**: `nix run nixpkgs#statix -- check`
- **Dead code check**: `nix run nixpkgs#deadnix -- --fail .`

## Git Configuration

The template includes:

- `.gitattributes` for file handling and line endings
- `.gitmessage` for commit message template

These files are automatically included when you initialize a git repository.

## Agent Skills and Plugins

Neither is bundled with this project; add what you need. Review them first, because they run with your agent's permissions.

### Skills

A skill is a folder with a `SKILL.md`. Skills are kept in `.agents/skills/`. `.claude` is a symlink to `.agents`, so Claude Code finds them too.

Install skills from a GitHub repository with the [skills](https://skills.sh) CLI:

```bash
npx skills@latest add <owner>/<repo>
```

Or copy a skill folder to `.agents/skills/<skill-name>/` by hand.

### Plugins

Install a Claude Code plugin for everyone working on this project:

```bash
claude plugin marketplace add <owner>/<repo> --scope project
claude plugin install <plugin>@<marketplace> --scope project
```

This records the plugin in `.claude/settings.json`. Commit that file.

## Documentation

The docs are built with [Zensical](https://zensical.org/) and organized by [Diataxis](https://diataxis.fr/). Preview the site locally:

```bash
uvx zensical serve
```

Build the site to `site/`:

```bash
uvx zensical build --clean
```

`docs/llms.txt` is the docs index for LLMs, built from the `what` and `when` frontmatter of every page. Commit it after regenerating it:

```bash
prek run -a llms-txt
```

Follow [Documentation Rules](../reference/documentation-rules.md) before adding or changing docs.
