#!/usr/bin/env python3
"""Validate composite GitHub Actions, action SHA pinning, inline shellcheck, and local docs links."""

from __future__ import annotations

import pathlib
import re
import subprocess
import sys
import tempfile
import yaml

ROOT = pathlib.Path(__file__).resolve().parent.parent
IGNORED_DIRS = {".git", ".direnv", ".bezel"}
SHA_PIN_RE = re.compile(r"^[^@\s]+@[0-9a-f]{40}$")
INPUT_REF_RE = re.compile(r"\binputs\.([A-Za-z0-9_-]+)\b")
STEP_OUT_REF_RE = re.compile(r"\bsteps\.([A-Za-z0-9_-]+)\.outputs\.([A-Za-z0-9_-]+)\b")
ACTION_SCRIPT_RE = re.compile(r"\$GITHUB_ACTION_PATH/([^\s\"']+)")
MD_LINK_RE = re.compile(r"\[[^\]]+\]\(([^)]+)\)")


def find_action_files() -> list[pathlib.Path]:
    return sorted(
        p
        for p in ROOT.rglob("action.yml")
        if IGNORED_DIRS.isdisjoint(p.relative_to(ROOT).parts)
    )


def find_workflow_files() -> list[pathlib.Path]:
    wf_dir = ROOT / ".github" / "workflows"
    if not wf_dir.is_dir():
        return []
    return sorted(wf_dir.glob("*.yml"))


def walk_strings(obj: object) -> list[str]:
    out: list[str] = []
    if isinstance(obj, str):
        out.append(obj)
    elif isinstance(obj, list):
        for item in obj:
            out.extend(walk_strings(item))
    elif isinstance(obj, dict):
        for v in obj.values():
            out.extend(walk_strings(v))
    return out


def check_uses_pin(uses: str, location: str, errors: list[str]) -> None:
    if uses.startswith("./"):
        return
    if not SHA_PIN_RE.match(uses):
        errors.append(
            f"{location}: uses '{uses}' must be pinned to a 40-char commit SHA"
        )


def validate_action(path: pathlib.Path, errors: list[str]) -> None:
    rel = path.relative_to(ROOT)
    data = yaml.safe_load(path.read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        errors.append(f"{rel}: expected mapping at top level")
        return

    for field in ("name", "description", "runs"):
        if not data.get(field):
            errors.append(f"{rel}: missing required top-level field '{field}'")

    runs = data.get("runs")
    if not isinstance(runs, dict) or runs.get("using") != "composite":
        errors.append(f"{rel}: runs.using must be 'composite'")
        return

    steps = runs.get("steps")
    if not isinstance(steps, list) or not steps:
        errors.append(f"{rel}: runs.steps must be a non-empty list")
        return

    declared_inputs = set((data.get("inputs") or {}).keys())
    step_ids: set[str] = set()
    for idx, step in enumerate(steps):
        if not isinstance(step, dict):
            errors.append(f"{rel}: step #{idx + 1} must be a mapping")
            continue
        sid = step.get("id")
        if sid:
            if sid in step_ids:
                errors.append(f"{rel}: duplicate step id '{sid}'")
            step_ids.add(str(sid))

        uses = step.get("uses")
        if isinstance(uses, str):
            check_uses_pin(uses, f"{rel}:step[{idx + 1}]", errors)

        run_block = step.get("run")
        if isinstance(run_block, str):
            shell = step.get("shell")
            if not shell:
                errors.append(
                    f"{rel}: step #{idx + 1} has 'run' without explicit 'shell'"
                )
            if "${{" in run_block:
                errors.append(
                    f"{rel}: step #{idx + 1} interpolates GitHub expression directly in 'run' (pass via env instead)"
                )
            for script_rel in ACTION_SCRIPT_RE.findall(run_block):
                target = (path.parent / script_rel).resolve()
                if not target.is_file():
                    errors.append(
                        f"{rel}: step #{idx + 1} references missing script '$GITHUB_ACTION_PATH/{script_rel}'"
                    )
            if shell == "bash":
                declared_env = [
                    "GITHUB_ACTION_PATH",
                    "GITHUB_ENV",
                    "GITHUB_OUTPUT",
                    "GITHUB_PATH",
                    "RUNNER_OS",
                    "RUNNER_TEMP",
                ] + [str(k) for k in (step.get("env") or {}).keys()]
                with tempfile.NamedTemporaryFile("w", suffix=".sh", delete=False) as tf:
                    tf.write("#!/usr/bin/env bash\nset -euo pipefail\n")
                    for var in declared_env:
                        if re.match(r"^[A-Za-z_][A-Za-z0-9_]*$", var):
                            tf.write(f': "${{{var}:=}}"\n')
                    tf.write(run_block)
                    if not run_block.endswith("\n"):
                        tf.write("\n")
                    tmp_path = pathlib.Path(tf.name)
                try:
                    proc = subprocess.run(
                        ["shellcheck", "--shell=bash", str(tmp_path)],
                        capture_output=True,
                        text=True,
                        check=False,
                    )
                    if proc.returncode != 0:
                        errors.append(
                            f"{rel}: step #{idx + 1} inline bash failed shellcheck:\n{proc.stdout}{proc.stderr}"
                        )
                finally:
                    tmp_path.unlink(missing_ok=True)

    for text in walk_strings(data):
        for inp in INPUT_REF_RE.findall(text):
            if inp not in declared_inputs:
                errors.append(f"{rel}: references undeclared input 'inputs.{inp}'")
        for sid, _out_name in STEP_OUT_REF_RE.findall(text):
            if sid not in step_ids:
                errors.append(f"{rel}: references unknown step id 'steps.{sid}'")

    if not (path.parent / "README.md").is_file():
        errors.append(f"{rel}: missing sibling README.md")


def validate_workflows(errors: list[str]) -> None:
    for wf in find_workflow_files():
        rel = wf.relative_to(ROOT)
        data = yaml.safe_load(wf.read_text(encoding="utf-8"))
        if not isinstance(data, dict):
            errors.append(f"{rel}: expected mapping at top level")
            continue
        jobs = data.get("jobs") or {}
        for job_name, job in jobs.items():
            if not isinstance(job, dict):
                continue
            for idx, step in enumerate(job.get("steps") or []):
                if isinstance(step, dict) and isinstance(step.get("uses"), str):
                    check_uses_pin(
                        step["uses"], f"{rel}:{job_name}:step[{idx + 1}]", errors
                    )


def validate_markdown_links(errors: list[str]) -> None:
    md_files = sorted(
        p
        for p in ROOT.rglob("*.md")
        if IGNORED_DIRS.isdisjoint(p.relative_to(ROOT).parts)
    )
    for md in md_files:
        rel = md.relative_to(ROOT)
        text = md.read_text(encoding="utf-8")
        for match in MD_LINK_RE.findall(text):
            target = match.split("#", 1)[0].split("?", 1)[0].strip()
            if not target or "://" in target or target.startswith("mailto:"):
                continue
            resolved = (md.parent / target).resolve()
            if not resolved.exists():
                errors.append(f"{rel}: broken local link '{match}'")


def main() -> int:
    errors: list[str] = []
    actions = find_action_files()
    if not actions:
        errors.append("no composite action.yml files found")
    for action in actions:
        validate_action(action, errors)
    validate_workflows(errors)
    validate_markdown_links(errors)

    if errors:
        for err in errors:
            print(f"error: {err}", file=sys.stderr)
        return 1

    print(
        f"Validated {len(actions)} composite action(s), workflows, SHA pins, inline bash, and local Markdown links."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
