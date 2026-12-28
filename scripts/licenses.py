#!/usr/bin/env python3
"""Keep bundled notices in step with the resolved, local package checkouts."""
import argparse
import json
from pathlib import Path
import re
import sys


LICENSE_NAME = re.compile(r"^(licen[cs]e|notices?|copying|copyright|acknowledgm?ents?|acknowledgements?)([._-].*)?$", re.I)


def files(folder):
    return {p.relative_to(folder).as_posix(): p for p in folder.rglob("*")
            if p.is_file() and ".git" not in p.parts and p.name != ".DS_Store"}


def stored(package, text):
    excerpt = any(k in text for k in ("from", "through", "matching"))
    return package["identity"] + "/" + text["source"] + (".txt" if excerpt else "")


def content(checkout, text):
    data = (checkout / text["source"]).read_bytes()
    if "matching" in text:
        lines = list(dict.fromkeys(line for line in data.splitlines(keepends=True)
                                   if text["matching"].encode() in line))
        if not lines:
            raise ValueError("matching excerpt lines not found")
        return b"".join(lines)
    if "from" in text or "through" in text:
        lines = data.splitlines(keepends=True)
        start = next((i for i, line in enumerate(lines) if line.startswith(text["from"].encode())), None)
        end = next((i for i, line in enumerate(lines) if start is not None and i >= start
                    and text["through"].encode() in line), None)
        if start is None or end is None:
            raise ValueError("from/through excerpt lines not found")
        return b"".join(lines[start:end + 1])
    return data


def run(args):
    root, packages = args.root, args.packages
    command = "scripts/licenses.py update --packages " + "'" + str(packages).replace("'", "'\"'\"'") + "'"
    repair = f"Run {command}, then read git diff App/Licenses and look for newly vendored code (including licenses in source comments)."
    problems = []

    def error(message):
        problems.append(message)

    folder = root / "App/Licenses"
    try:
        manifest = json.loads((folder / "licenses.json").read_text(encoding="utf-8"))
        state = json.loads((packages / "workspace-state.json").read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        error(f"Cannot read licenses.json or workspace-state.json in {packages}: {exc}. Resolve packages and run {command}.")
        return problems
    resolved = {d["packageRef"]["identity"]: d for d in state["object"]["dependencies"]}
    entries = manifest["packages"] + manifest["notInApp"]
    listed = {p["identity"]: p for p in entries}
    for identity, dep in resolved.items():
        if identity not in listed:
            version = dep["state"]["checkoutState"].get("version", "unversioned")
            error(f'{identity} {version} is not listed. Add it to "packages" with every license file it ships, or to "notInApp" with the reason; add it to NOTICE, then run {command}.')
    notice = (root / "NOTICE").read_text(encoding="utf-8")
    expected = {"licenses.json"} | {stored(p, t) for p in manifest["packages"] for t in p["texts"]}
    for package in entries:
        identity = package["identity"]
        dep = resolved.get(identity)
        if dep is None:
            error(f"{package.get('name', identity)} is listed in App/Licenses/licenses.json, but this build no longer resolves it. Remove its entry, and its NOTICE item if it has one. {repair}")
            continue
        pin = dep["state"]["checkoutState"]
        if package in manifest["notInApp"]:
            if args.products and (args.products / (package["module"] + ".o")).exists():
                error(f"{identity}: {package['module']}.o is linked. Move it to packages and add its texts and NOTICE item. {repair}")
            continue
        differs = any(package.get(k) != pin.get(k) for k in ("version", "revision"))
        if differs and args.action == "check":
            error(f"{package['name']} is {pin.get('version')} ({pin.get('revision', '')[:7]}) in this build, but App/Licenses has the texts of {package.get('version')} ({package.get('revision', '')[:7]}). {repair}")
        if args.action == "update":
            for key in ("version", "revision"):
                if package.get(key) != pin.get(key):
                    print(f"{identity}: {key} {package.get(key)} -> {pin.get(key)}")
                package[key] = pin.get(key)
        checkout = packages / "checkouts" / dep["subpath"]
        label = f"{package['name']} ({identity} {pin.get('version')})"
        for item in [package] + package["texts"]:
            terms = item.get("notice", item["name"])
            if not terms or terms not in notice:
                error(f"{label}: {item['name']} is absent from NOTICE (search: {terms!r}). Add its name or explicit notice search string to NOTICE.")
        covered = {t["source"] for t in package["texts"]}
        for omitted in package.get("leftOut", []):
            covered.add(omitted["source"])
            if not (checkout / omitted["source"]).is_file():
                error(f"{label}: leftOut {omitted['source']} no longer exists. Review leftOut; {repair}")
        for source in files(checkout):
            if LICENSE_NAME.match(Path(source).name) and source not in covered:
                error(f"{label}: unlisted license file {source}. Add it to texts or leftOut with a reason; {repair}")
        for text in package["texts"]:
            path = stored(package, text)
            expected.add(path)
            try:
                data = content(checkout, text)
                destination = folder / path
                if args.action == "update":
                    if not destination.exists() or destination.read_bytes() != data:
                        destination.parent.mkdir(parents=True, exist_ok=True)
                        destination.write_bytes(data)
                        print(f"Copied {path}")
                if not differs and (not destination.is_file() or destination.read_bytes() != data):
                    error(f"{label}: stored text {path} is missing or differs from {text['source']}. {repair}")
            except (OSError, ValueError, KeyError) as exc:
                error(f"{label}: source/excerpt {text['source']}: {exc}. {repair}")
    for path, file in files(folder).items():
        if path not in expected:
            if args.action == "update":
                file.unlink()
                print(f"Deleted {path}")
            else:
                error(f"Unlisted stored file App/Licenses/{path}. Review and remove it; {repair}")
    if args.action == "update":
        data = (json.dumps(manifest, indent=2, ensure_ascii=False) + "\n").encode()
        if (folder / "licenses.json").read_bytes() != data:
            (folder / "licenses.json").write_bytes(data)
            print("Updated licenses.json")
    if args.app:
        expected_app = {"Licenses/" + p: f for p, f in files(folder).items()}
        expected_app.update({p: root / p for p in ("LICENSE", "NOTICE")})
        actual = {p: f for p, f in files(args.app).items()
                  if p in ("LICENSE", "NOTICE") or p.startswith("Licenses/")}
        for path in sorted(expected_app.keys() | actual.keys()):
            if path not in actual or path not in expected_app or actual[path].read_bytes() != expected_app[path].read_bytes():
                error(f"App resource {path} is missing, extra or differs from the repository. Check project.yml resources, then perform a clean build.")
    return problems


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("check", "update"))
    parser.add_argument("--packages", type=Path, required=True)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parent.parent)
    parser.add_argument("--products", type=Path)
    parser.add_argument("--app", type=Path)
    args = parser.parse_args()
    try:
        problems = run(args)
        if args.action == "update":
            args.action = "check"
            problems = run(args)
    except (OSError, ValueError, KeyError, TypeError) as exc:
        problems = [f"Cannot check license inventory: {exc}. Review App/Licenses/licenses.json and resolved packages in {args.packages}."]
    for problem in problems:
        print("error: " + problem.replace("\n", " "), file=sys.stderr)
    return bool(problems)


if __name__ == "__main__":
    sys.exit(main())
