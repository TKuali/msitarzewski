#!/usr/bin/env python3
"""Build the Claude-format plugin marketplace for The Agency agents.

The Agency's source agents live as flat frontmatter .md files inside top-level
division directories (engineering/, marketing/, ...), with divisions.json as the
single source of truth for the division set. This script publishes those
specialists as installable plugin SKILLS without moving, renaming, or editing
any source file:

  * One plugin per division at plugins/<division>/. Each plugin uses the
    default `commands/` layout: <plugin-root>/commands/*.md are byte-identical
    copies of the division's agent files, which Claude Code registers as skills
    named by their filename stem. The plugin.json carries identity metadata only
    -- NO explicit component path fields (agents/commands/skills) because the
    runtime ignores those in current Claude Code.
  * A marketplace registry at .claude-plugin/marketplace.json lists all
    divisions with sources ./plugins/<division>.

The generated plugins/ tree MUST be committed: Claude Code, VS Code (Agent
Plugins), Claude Desktop, and GitHub Copilot CLI clone this repo and read it
directly -- no build step runs on install. scripts/check-plugin-marketplace.sh
(CI: check-plugin-marketplace.yml) fails the build if the committed output
drifts from what this script produces or from the source agent files. Version
is deliberately omitted from every manifest so Claude Code versions each plugin
by git commit SHA.
"""
from __future__ import annotations

import argparse
import json
import shutil
from pathlib import Path

MARKETPLACE_NAME = "agency-agents"
PLUGIN_PREFIX = "agency-"
FORBIDDEN_COMPONENT_FIELDS = (
    "agents", "commands", "skills", "workflows", "hooks", "mcpServers",
    "lspServers", "outputStyles", "experimental",
)


def division_dirs(repo_root: Path) -> list[str]:
    # divisions.json (repo root) is the single source of truth for the division
    # set. Read it rather than hardcoding a copy here: a hardcoded list silently
    # drops new divisions the moment the catalog grows. check-divisions.sh
    # guards divisions.json against the tracked dirs, so deriving from it keeps
    # this plugin in sync by construction.
    data = json.loads((repo_root / "divisions.json").read_text(encoding="utf-8"))
    return sorted(data["divisions"].keys())


def division_label(repo_root: Path, division: str) -> str:
    data = json.loads((repo_root / "divisions.json").read_text(encoding="utf-8"))
    return data["divisions"][division]["label"]


def is_agent_file(path: Path) -> bool:
    # Same effective gate as convert.sh: a .md whose first line is `---`
    # frontmatter, carrying a non-empty `name`. Files with no frontmatter (e.g.
    # per-division docs) are not specialists and are not published.
    text = path.read_text(encoding="utf-8").replace("\r\n", "\n")
    if not text.startswith("---\n"):
        return False
    parts = text.split("---\n", 2)
    if len(parts) < 3:
        return False
    return any(
        line.startswith("name:") and line[len("name:"):].strip()
        for line in parts[1].splitlines()
    )


def division_agent_files(repo_root: Path, division: str) -> list[Path]:
    base = repo_root / division
    return sorted(
        path for path in base.rglob("*.md") if is_agent_file(path)
    )


def plugin_json(repo_root: Path, division: str, count: int) -> dict[str, object]:
    noun = "skill" if count == 1 else "skills"
    return {
        "name": f"{PLUGIN_PREFIX}{division}",
        "displayName": f"Agency — {division_label(repo_root, division)}",
        "description": (
            f"The Agency {division_label(repo_root, division)} division: "
            f"{count} specialist {noun}."
        ),
        "author": {"name": "Agency Agents"},
    }


def marketplace_json(repo_root: Path, counts: dict[str, int]) -> dict[str, object]:
    divisions = division_dirs(repo_root)
    plugins = []
    for division in divisions:
        count = counts[division]
        noun = "skill" if count == 1 else "skills"
        plugins.append({
            "name": f"{PLUGIN_PREFIX}{division}",
            "source": f"./plugins/{division}",
            "description": (
                f"{division_label(repo_root, division)} division "
                f"({count} specialist {noun})"
            ),
        })
    return {
        "name": MARKETPLACE_NAME,
        "description": (
            f"The Agency — {len(divisions)} installable agent divisions for "
            "Claude Code, VS Code, Claude Desktop, and GitHub Copilot CLI"
        ),
        "owner": {"name": "Agency Agents"},
        "plugins": plugins,
    }


def write_json(path: Path, obj: dict[str, object]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    # write_bytes keeps the output LF on every platform (on Windows, text-mode
    # writes would translate \n to \r\n and break the byte-identity drift check)
    # and works on Python 3.9+, which lacks write_text's newline parameter.
    path.write_bytes(
        (json.dumps(obj, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
    )


def remove_legacy_division_manifests(repo_root: Path, out_dir: Path) -> None:
    # The pre-skills design put a .claude-plugin/plugin.json inside each
    # division folder using the explicit `agents` field, which current Claude
    # Code ignores at runtime. Remove those marketplace-owned artifacts so a
    # regeneration fully converges on the plugins/ layout. Divisions are read
    # from the repo root; the deletion happens under out_dir (which is the repo
    # root for in-place builds, or a scratch dir for the checker).
    for division in division_dirs(repo_root):
        legacy = out_dir / division / ".claude-plugin"
        if legacy.is_dir():
            shutil.rmtree(legacy)


def build(repo_root: Path, out_dir: Path) -> dict[str, int]:
    counts: dict[str, int] = {}
    remove_legacy_division_manifests(repo_root, out_dir)
    plugins_root = out_dir / "plugins"
    divisions = division_dirs(repo_root)

    # Drop orphaned plugin dirs for divisions that no longer exist, so removing
    # a division from divisions.json cannot leave a stale committed plugin.
    if plugins_root.is_dir():
        for entry in plugins_root.iterdir():
            if entry.is_dir() and entry.name not in divisions:
                shutil.rmtree(entry)

    for division in divisions:
        agents = division_agent_files(repo_root, division)
        if not agents:
            raise SystemExit(
                f"division '{division}' has no frontmatter agent files — "
                "refusing to emit an empty plugin"
            )
        # Skill names come from the filename stem, so basenames must be unique
        # within a division (e.g. game-development/unity/unity-architect.md ->
        # commands/unity-architect.md).
        stems = [path.name for path in agents]
        dupes = sorted({stem for stem in stems if stems.count(stem) > 1})
        if dupes:
            raise SystemExit(
                f"division '{division}' has duplicate agent basenames that "
                f"would collide as skill names: {', '.join(dupes)}"
            )
        counts[division] = len(agents)

        plugin_dir = plugins_root / division
        if plugin_dir.exists():
            shutil.rmtree(plugin_dir)
        commands_dir = plugin_dir / "commands"
        commands_dir.mkdir(parents=True)
        for agent in agents:
            shutil.copyfile(agent, commands_dir / agent.name)
        write_json(
            plugin_dir / ".claude-plugin" / "plugin.json",
            plugin_json(repo_root, division, len(agents)),
        )

    write_json(
        out_dir / ".claude-plugin" / "marketplace.json",
        marketplace_json(repo_root, counts),
    )
    return counts


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--repo-root",
        type=Path,
        default=Path(__file__).resolve().parents[1],
        help="Repository root (default: parent of this script)",
    )
    parser.add_argument(
        "--out",
        type=Path,
        default=None,
        help="Output directory; default is the repo root (write in place)",
    )
    args = parser.parse_args()
    repo_root = args.repo_root.resolve()
    out_dir = (args.out or repo_root).resolve()
    counts = build(repo_root, out_dir)
    total = sum(counts.values())
    print(
        f"wrote .claude-plugin/marketplace.json + {len(counts)} division "
        f"skill plugins ({total} specialists) to {out_dir}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
