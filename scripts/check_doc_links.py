"""只核对当前入口及本次改动中指向仓内的 Markdown 链接。无需 SDK 或联网。"""
from __future__ import annotations

import argparse
from pathlib import Path
import re
import sys
from urllib.parse import unquote, urlsplit

ROOT = Path(__file__).resolve().parents[1]
ENTRIES = ("README.md", "CONTRIBUTING.md", "SECURITY.md", "docs/README.md",
           "docs/INDEX.md", "docs/playbooks/parallel.md")
LINK = re.compile(r"(?<!!)\[[^\]\n]*\]\(\s*(<[^>\n]+>|[^\s)]+)(?:\s+[^)]*)?\)")


def problems(root: Path, paths: list[str]) -> list[str]:
    root = root.resolve()
    errors = []
    for rel in paths:
        doc = (root / rel).resolve()
        if not doc.is_relative_to(root) or not doc.is_file():
            errors.append(f"{rel} 文档不存在或超出本仓")
            continue
        fenced = False
        for line in doc.read_text("utf-8-sig").splitlines():
            if line.lstrip().startswith(("```", "~~~")):
                fenced = not fenced
                continue
            if fenced:
                continue
            for link in LINK.findall(re.sub(r"`[^`]*`", "", line)):
                parsed = urlsplit(link.strip("<>"))
                if parsed.scheme in ("https", "http", "mailto") or not parsed.path:
                    continue
                path = unquote(parsed.path).replace("\\", "/")
                target = (doc.parent / path).resolve()
                if (parsed.scheme or parsed.netloc or path.startswith("/")
                        or not target.is_relative_to(root) or not target.exists()):
                    errors.append(f"{rel} 有无法在仓库内打开的链接 {path[:160]}")
    return errors


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("paths", nargs="*", help="要检查的仓库相对路径")
    args = parser.parse_args(argv)
    paths = args.paths or [p for p in ENTRIES if (ROOT / p).is_file()]
    errors = problems(ROOT, paths)
    if errors:
        print("\n".join(errors[:12]), file=sys.stderr)
        return 1
    print(f"文档链接检查通过，共 {len(paths)} 份")
    return 0


if __name__ == "__main__":
    sys.exit(main())
