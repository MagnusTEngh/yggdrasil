# Yggdrasil

Yggdrasil runs apps for friends and family on a small cluster at home. To propose one, follow [Add an App](https://github.com/MagnusTEngh/yggdrasil/blob/main/docs/how-to/add-an-app.md).

## Prek

This project uses [Prek](https://github.com/prek/prek) for pre-commit hooks. Run them with `nix develop -c prek run -a`. Every pull request runs them too, and [Checks](https://github.com/MagnusTEngh/yggdrasil/blob/main/docs/reference/checks.md) explains what each one means.

## Nix

Prek hooks:

- **nixfmt**: Formats Nix files
- **statix**: Lints Nix files for common issues
- **deadnix**: Checks for dead code in Nix files

## Documentation

The docs are built with [Zensical](https://zensical.org/) and organised after [Diátaxis](https://diataxis.fr/):

- `docs/tutorials/`: guided lessons
- `docs/how-to/`: steps for a task
- `docs/explanation/`: background and design
- `docs/reference/`: facts to look up
- `docs/adr/`: architecture decision records (copy `adr-template.md`)

New pages appear in the navigation automatically. This README is the home page.
