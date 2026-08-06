#!/usr/bin/env bash
#
# check-plugin-marketplace.sh — enforce that the committed Claude-format plugin
# marketplace stays in sync with the real agent roster.
#
# The plugin marketplace is a distribution mechanism: Claude Code, VS Code
# (Agent Plugins), Claude Desktop, and GitHub Copilot CLI clone this repo and
# read the committed plugins/ tree directly — no build step runs on install. So
# the committed output MUST match what scripts/build-marketplace.py generates,
# and the skill copies in plugins/<division>/commands/ MUST be byte-identical
# to the source agent files. This script fails the build if any of the
# following disagree:
#   1. A committed generated file (marketplace.json or anything under plugins/)
#      differs from a fresh generation — a new/renamed agent or division drifts
#      the output.
#   2. Any committed plugins/<division>/commands/*.md is not byte-identical to
#      its source <division>/*.md (content sync both directions).
#   3. A legacy <division>/.claude-plugin/plugin.json exists anywhere (the old
#      explicit-`agents`-field design, which current Claude Code ignores at
#      runtime — it must never come back).
#   4. marketplace.json is invalid, uses a reserved or non-kebab name, is
#      missing owner.name, or its plugin list does not match divisions.json
#      exactly (both directions, same order).
#   5. Any plugin source is not ./-prefixed, contains "..", does not exist, or
#      is missing its own .claude-plugin/plugin.json.
#   6. Any plugins/<division>/.claude-plugin/plugin.json carries a component
#      path field (agents/commands/skills/...): the default-directory layout is
#      the contract, because the runtime ignores explicit component fields.
#
# No deps beyond bash 3.2 + coreutils + python3 (already required by
# check-runbooks.sh and check-hermes-plugin.py) so it runs the same on macOS
# and CI. Mirrors scripts/check-divisions.sh. `claude plugin validate .` and a
# registration smoke test run separately in CI.
#
# Usage: ./scripts/check-plugin-marketplace.sh

set -euo pipefail
cd "$(dirname "$0")/.."

command -v python3 >/dev/null 2>&1 || {
  echo "ERROR: python3 is required for the plugin marketplace check." >&2
  exit 2
}

python3 - <<'PYEOF'
import importlib.util
import json
import os
import pathlib
import re
import sys
import tempfile

REPO_ROOT = pathlib.Path(os.getcwd())
BUILDER = REPO_ROOT / "scripts" / "build-marketplace.py"

# Reserved marketplace names from the Claude Code plugin-marketplaces docs.
# Claude re-checks these on every marketplace load, so a collision silently
# breaks installs; fail CI instead.
RESERVED_NAMES = {
    "claude-code-marketplace", "claude-code-plugins", "claude-plugins-official",
    "claude-plugins-community", "claude-community", "anthropic-marketplace",
    "anthropic-plugins", "agent-skills", "anthropic-agent-skills",
    "knowledge-work-plugins", "life-sciences", "claude-for-legal",
    "claude-for-financial-services", "financial-services-plugins",
    "first-party-plugins", "healthcare",
}

# Component path fields that must NOT appear in plugin.json: the runtime ignores
# explicit component paths in current Claude Code; only the default directories
# (commands/, skills/, agents/) register components.
FORBIDDEN_COMPONENT_FIELDS = (
    "agents", "commands", "skills", "workflows", "hooks", "mcpServers",
    "lspServers", "outputStyles", "experimental",
)

KUBE_RE = re.compile(r"^[a-z0-9]+(-[a-z0-9]+)*$")


def load_module(name: str, path: pathlib.Path):
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"could not load {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


builder = load_module("agency_agents_marketplace_builder", BUILDER)
divisions = builder.division_dirs(REPO_ROOT)
expected_plugin = {d: f"agency-{d}" for d in divisions}

errors: list[str] = []
def fail(msg: str) -> None:
    errors.append(msg)
    print(f"  ERROR {msg}")


def rel(p: pathlib.Path) -> str:
    return p.relative_to(REPO_ROOT).as_posix()


# --- 1/2/3. Drift: committed output must match a fresh generation -----------
with tempfile.TemporaryDirectory() as tmp:
    out = pathlib.Path(tmp)
    builder.build(REPO_ROOT, out)

    # Marketplace manifest (byte-identical, like the rest of the generated tree).
    generated = out / ".claude-plugin" / "marketplace.json"
    committed = REPO_ROOT / ".claude-plugin" / "marketplace.json"
    if not committed.exists():
        fail(f"committed {rel(committed)} is missing — run python3 scripts/build-marketplace.py")
    elif generated.read_bytes() != committed.read_bytes():
        fail(f"committed {rel(committed)} drifted — run python3 scripts/build-marketplace.py")

    # plugins/<division>/** — byte-for-byte (skill copies must equal source).
    for division in divisions:
        gen_dir = out / "plugins" / division
        com_dir = REPO_ROOT / "plugins" / division
        for gen_file in gen_dir.rglob("*"):
            if gen_file.is_dir():
                continue
            com_file = com_dir / gen_file.relative_to(gen_dir)
            if not com_file.exists():
                fail(f"committed {rel(com_file)} is missing — run python3 scripts/build-marketplace.py")
                continue
            if gen_file.read_bytes() != com_file.read_bytes():
                fail(f"committed {rel(com_file)} drifted from the roster "
                     f"(or its source agent file changed) — run python3 scripts/build-marketplace.py")
        # No extra committed files under plugins/<division>.
        if com_dir.is_dir():
            for com_file in com_dir.rglob("*"):
                if com_file.is_file() and not (gen_dir / com_file.relative_to(com_dir)).exists():
                    fail(f"committed {rel(com_file)} has no generated counterpart — run python3 scripts/build-marketplace.py")

# --- Source sync: commands/ basenames == division frontmatter basenames -------
# Also: no orphaned plugin dirs (a division removed from divisions.json must not
# leave its generated plugin behind).
plugins_root = REPO_ROOT / "plugins"
committed_plugin_dirs = {d.name for d in plugins_root.iterdir() if d.is_dir()} if plugins_root.is_dir() else set()
if committed_plugin_dirs != set(divisions):
    orphaned = sorted(committed_plugin_dirs - set(divisions))
    missing = sorted(set(divisions) - committed_plugin_dirs)
    fail(f"plugins/ has directories that don't match divisions.json "
         f"(orphaned: {orphaned}, missing: {missing}) — run python3 scripts/build-marketplace.py")

for division in divisions:
    source_names = {p.name for p in builder.division_agent_files(REPO_ROOT, division)}
    copy_dir = REPO_ROOT / "plugins" / division / "commands"
    copy_names = {p.name for p in copy_dir.glob("*.md")} if copy_dir.is_dir() else set()
    if source_names != copy_names:
        missing = sorted(source_names - copy_names)
        extra = sorted(copy_names - source_names)
        fail(f"plugin '{division}' commands/ out of sync with the division folder "
             f"(missing: {missing}, extra: {extra}) — run python3 scripts/build-marketplace.py")

# --- Legacy layout must be gone ----------------------------------------------
for division in divisions:
    legacy = REPO_ROOT / division / ".claude-plugin" / "plugin.json"
    if legacy.exists():
        fail(f"legacy {rel(legacy)} still exists — the explicit-`agents`-field layout "
             f"does not register components; delete it and use plugins/")

# --- Marketplace manifest structure ------------------------------------------
MP = REPO_ROOT / ".claude-plugin" / "marketplace.json"
try:
    mp = json.loads(MP.read_text(encoding="utf-8"))
except json.JSONDecodeError as exc:
    fail(f"{rel(MP)} is not valid JSON: {exc}")
    mp = None

if mp is not None:
    name = mp.get("name")
    if not (isinstance(name, str) and KUBE_RE.match(name)):
        fail(f"marketplace name must be kebab-case: {name!r}")
    elif name in RESERVED_NAMES:
        fail(f"marketplace name '{name}' is reserved by Claude Code")
    owner = mp.get("owner")
    if not (isinstance(owner, dict) and isinstance(owner.get("name"), str) and owner["name"]):
        fail("marketplace owner.name is required")
    plugins = mp.get("plugins")
    if not isinstance(plugins, list):
        fail("marketplace plugins must be an array")
    else:
        names = [p.get("name") for p in plugins if isinstance(p, dict)]
        want = [expected_plugin[d] for d in divisions]
        if names != want:
            fail(f"marketplace plugin list does not match divisions.json exactly "
                 f"(expected {want}, got {names})")
        for p in plugins:
            if not isinstance(p, dict):
                fail(f"marketplace plugin entry is not an object: {p!r}")
                continue
            src = p.get("source", "")
            if not (isinstance(src, str) and src.startswith("./") and ".." not in src):
                fail(f"plugin '{p.get('name')}' source must be ./-prefixed with no '..': {src}")
                continue
            src_dir = REPO_ROOT / src.lstrip("./")
            if not src_dir.is_dir():
                fail(f"plugin '{p.get('name')}' source '{src}' does not exist")
            elif not (src_dir / ".claude-plugin" / "plugin.json").is_file():
                fail(f"plugin '{p.get('name')}' source '{src}' has no .claude-plugin/plugin.json")

# --- Per-division plugin.json structure: metadata only -----------------------
for d in divisions:
    pj_path = REPO_ROOT / "plugins" / d / ".claude-plugin" / "plugin.json"
    if not pj_path.exists():
        continue  # already failed drift above
    try:
        pj = json.loads(pj_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        fail(f"{rel(pj_path)} is not valid JSON: {exc}")
        continue
    if pj.get("name") != expected_plugin[d]:
        fail(f"plugin '{d}' name should be '{expected_plugin[d]}', got '{pj.get('name')}'")
    for field in FORBIDDEN_COMPONENT_FIELDS:
        if field in pj:
            fail(f"plugin '{d}' has a '{field}' component field — the runtime ignores "
                 f"explicit component paths; use the default commands/ directory only")

# --- result ------------------------------------------------------------------
if errors:
    print(f"\nFAILED: {len(errors)} plugin marketplace consistency error(s). "
          f"Run python3 scripts/build-marketplace.py to regenerate.")
    sys.exit(1)
print(f"PASSED: {len(divisions)} division skill plugins consistent across divisions.json, "
      f"plugins/, and scripts/build-marketplace.py.")
PYEOF
