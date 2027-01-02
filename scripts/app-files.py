#!/usr/bin/env python3
"""Checks every app file and says in plain words what is wrong.

Usage: nix develop -c scripts/app-files.py

The rules for what is in a file are in infrastructure/apps/chart, so that the
cluster refuses the same things. This adds what only a check can see: the
folder's name, lines that YAML would silently drop, and the fingerprint that is
missing from an image. It also checks that the examples in the docs are the apps that run on the test cluster,
and the lists of games that have a start page.
"""

import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

import yaml

REPO = Path(__file__).resolve().parent.parent
PLATFORM_PARTS = REPO / "infrastructure"
CHART = PLATFORM_PARTS / "apps" / "chart"
POSTGRES_VERSIONS = PLATFORM_PARTS / "postgres-versions" / "versions.yaml"
ACCESS_GROUPS = PLATFORM_PARTS / "login" / "access-groups.yaml"
# The test cluster's apps follow the same rules
TEST_APPS = REPO / "tests" / "cluster" / "apps"
APP_FOLDERS = [REPO / "apps", TEST_APPS]
# The games that have a start page, each beside the apps whose names they can't have
START_PAGES = {
    PLATFORM_PARTS / "game-servers" / "start-pages.yaml": REPO / "apps",
    REPO / "tests" / "cluster" / "game-servers" / "start-pages.yaml": TEST_APPS,
}
DOCS_PAGE = REPO / "docs" / "reference" / "app-file.md"
DOCS_EXAMPLES = {"smallest": TEST_APPS / "hello-world" / "app.yaml", "larger": TEST_APPS / "mealie" / "app.yaml"}


def name_problems(name: str, called: str = "folder name") -> list[str]:
    if not re.fullmatch(r"[a-z]([a-z0-9-]{0,61}[a-z0-9])?", name):
        return [
            f"The {called} becomes the app's address, so it may only have small letters, "
            "numbers and -. It must start with a letter, end with a letter or number, "
            "and have at most 63 characters."
        ]
    # infrastructure/apps/find-apps.yaml refuses the names in the pattern too
    if re.match(r"default$|admin$|cert-manager$|entrances$|monitoring$|kube-|flux-|cilium-", name) or (PLATFORM_PARTS / name).is_dir():
        return [f"The {called} is used by the platform. Choose another one."]
    return []


class StrictLoader(yaml.SafeLoader):
    """Refuses names that YAML would drop or change without a word."""

    def construct_mapping(self, node, deep=False):
        keys = [key.value for key, _ in node.value]
        for key, _ in node.value:
            # Unquoted, YAML reads names such as NO and ON as false and true
            if key.tag not in ("tag:yaml.org,2002:str", "tag:yaml.org,2002:merge"):
                raise yaml.MarkedYAMLError(problem=f"put quotes around {key.value}", problem_mark=key.start_mark)
            if keys.count(key.value) > 1:
                raise yaml.MarkedYAMLError(problem=f"{key.value} is there twice", problem_mark=key.start_mark)
        return super().construct_mapping(node, deep)


def yaml_problems(path: Path) -> list[str]:
    try:
        file = yaml.load(path.read_text(), StrictLoader)
    except yaml.MarkedYAMLError as error:
        return [f"The file can't be read. Line {error.problem_mark.line + 1}: {error.problem}."]
    except (yaml.YAMLError, ValueError) as error:
        return [f"The file can't be read: {error}."]
    if not isinstance(file, dict):
        return ["The file must have lines such as port: 8080."]
    return []


def rule_problems(path: Path) -> list[str]:
    """Asks the chart, which gives one line for each problem."""
    with tempfile.TemporaryDirectory() as folder:
        chart = Path(folder) / "chart"
        shutil.copytree(CHART, chart)
        # As infrastructure/apps/find-apps.yaml does
        shutil.copyfile(path, chart / "app.yaml")
        shutil.copyfile(POSTGRES_VERSIONS, chart / "postgres-versions.yaml")
        shutil.copyfile(ACCESS_GROUPS, chart / "access-groups.yaml")
        result = subprocess.run(
            ["helm", "template", "app", chart, "--set", "domain=example.com"],
            capture_output=True,
            text=True,
        )
    if result.returncode == 0:
        return []
    problems = re.findall(r"^- (.*)", result.stderr, re.MULTILINE)
    # Without those lines, the chart itself is broken
    return problems or [result.stderr.strip()]


def line_with_fingerprint(path: Path) -> str:
    image = yaml.safe_load(path.read_text())["image"]
    result = subprocess.run(["crane", "digest", image], capture_output=True, text=True)
    if result.returncode != 0:
        return f"Couldn't look it up. Is {image} spelled correctly, and is the image public?"
    return f"Replace the line with this one:\n\n    image: {image}@{result.stdout.strip()}\n"


def check(folder: Path) -> list[str]:
    problems = name_problems(folder.name)
    path = folder / "app.yaml"
    if not path.is_file():
        return [*problems, "The folder has no file named app.yaml."]
    for problem in yaml_problems(path) or rule_problems(path):
        if problem.startswith("image has no fingerprint"):
            problem += f" {line_with_fingerprint(path)}"
        problems.append(problem)
    return problems


def start_page_problems(path: Path, apps: Path) -> list[str]:
    """Mistakes that would leave a game without a start page, or with one that is closed to everyone."""
    if problems := yaml_problems(path):
        return problems
    groups = {
        entry["identifiers"]["name"]
        for entry in yaml.safe_load(ACCESS_GROUPS.read_text())["entries"]
        if entry["model"] == "authentik_core.group"
    }
    problems = []
    for game, access in yaml.safe_load(path.read_text()).items():
        problems += [f"{game}: {problem}" for problem in name_problems(game, "name")]
        if (apps / game).is_dir():
            problems.append(f"{game}: An app has this name already. Choose another one.")
        if not isinstance(access, list):
            problems.append(f"{game}: Write its access groups as a list, such as [friends].")
        elif unknown := [str(group) for group in access if group not in groups]:
            problems.append(f"{game}: There is no access group named {', '.join(unknown)}.")
    return problems


def main() -> int:
    failed = False
    for folder in sorted(app for apps in APP_FOLDERS for app in apps.glob("*/")):
        if problems := check(folder):
            failed = True
            print(f"{folder.relative_to(REPO)}/app.yaml")
            for problem in problems:
                print(f"  - {problem}")
    for path, apps in START_PAGES.items():
        if problems := start_page_problems(path, apps):
            failed = True
            print(path.relative_to(REPO))
            for problem in problems:
                print(f"  - {problem}")
    for size, example in DOCS_EXAMPLES.items():
        if f"```yaml\n{example.read_text()}```" not in DOCS_PAGE.read_text():
            failed = True
            print(f"{DOCS_PAGE.relative_to(REPO)}")
            print(f"  - The {size} example must be the same as {example.relative_to(REPO)}.")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
