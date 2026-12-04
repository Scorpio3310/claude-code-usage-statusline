#!/usr/bin/env python3
"""Print the CHANGELOG.md section for a tag as GitHub release notes.

    python3 .github/scripts/release-notes.py v1.0.5 [CHANGELOG.md]

The section is everything between "## v1.0.5 — <date>" and the next "## " heading.
Hard-wrapped lines are joined, because GitHub renders a single newline in release
notes as a line break. Exits 1 when the tag has no section, so a release can't ship
without notes.
"""
import re
import sys


def section(text, tag):
    m = re.search(r"^## %s(?:[ \t][^\n]*)?\n(.*?)(?=^## |\Z)" % re.escape(tag), text, re.M | re.S)
    return m.group(1).strip() if m else None


def unwrap(body):
    out, prev_blank = [], True
    for line in body.splitlines():
        if not line.strip():
            out.append("")
            prev_blank = True
            continue
        if prev_blank or line.startswith("- "):
            out.append(line)
        else:
            out[-1] = out[-1].rstrip() + " " + line.strip()
        prev_blank = False
    return "\n".join(out).strip() + "\n"


def main():
    if len(sys.argv) < 2:
        sys.exit("usage: release-notes.py <tag> [CHANGELOG.md]")
    tag = sys.argv[1]
    path = sys.argv[2] if len(sys.argv) > 2 else "CHANGELOG.md"
    with open(path, encoding="utf-8") as fh:
        body = section(fh.read(), tag)
    if not body:
        print("no '## %s' section in %s" % (tag, path), file=sys.stderr)
        sys.exit(1)
    sys.stdout.write(unwrap(body))


if __name__ == "__main__":
    main()
