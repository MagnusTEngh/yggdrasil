---
what: Where the project's glossary and ADRs live, and how skills should use them
when: a skill mentions CONTEXT.md, the domain glossary or ADRs
---

# Domain Docs

How the engineering skills should consume this repo's domain documentation when exploring the codebase. This is a single-context repo.

## The glossary is `GLOSSARY.md`

Skills refer to the glossary as `CONTEXT.md`. In this repo it is **`GLOSSARY.md`** at the root, which is also published on the docs site. Wherever a skill says to read, create or update `CONTEXT.md`, use `GLOSSARY.md` instead. Don't create a `CONTEXT.md`.

Follow the format shown in `GLOSSARY.md` rather than the skill's own `CONTEXT.md` format: definition lists, in alphabetical order.

## Before exploring, read these

- **`GLOSSARY.md`** at the repo root.
- **`docs/adr/`**: read ADRs that touch the area you're about to work in.

If either has no entries yet, **proceed silently**. Don't flag their absence; don't suggest filling them upfront. The `/domain-modeling` skill (reached via `/grill-with-docs` and `/improve-codebase-architecture`) adds to them when terms or decisions actually get resolved.

## Writing an ADR

Copy `docs/adr/adr-template.md` rather than using the skill's own ADR format. Its `what` and `when` frontmatter is required by the `llms-txt` hook.

## File structure

```text
/
├── GLOSSARY.md
└── docs/adr/
    ├── adr-template.md
    └── NNNN-short-descriptive-title.md
```

## Use the glossary's vocabulary

When your output names a domain concept (in an issue title, a refactor proposal, a hypothesis, a test name), use the term as defined in `GLOSSARY.md`. Don't drift to synonyms the glossary explicitly avoids.

If the concept you need isn't in the glossary yet, that's a signal: either you're inventing language the project doesn't use (reconsider) or there's a real gap (note it for `/domain-modeling`).

## Flag ADR conflicts

If your output contradicts an existing ADR, surface it explicitly rather than silently overriding:

> _Contradicts ADR-0007 (event-sourced orders), but worth reopening because…_
