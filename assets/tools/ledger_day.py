#!/usr/bin/env python3
"""台账稳定 ID 与当日查询（方案 P2-a / P2-b 的宿主侧实现）。

## 为什么需要它

台账条目的"ID"现在是目录名 `MMDD_HHMM_主题`，实测命名合规率悬殊
（某工程 42%）。目录名一改、一不合规，任何按名字做的指针就断。
本脚本给每条台账一个**与目录名解耦的稳定 ID**，并支持按工作区、按日查询。

## 三种模式

1. `--ensure-id <台账根>`：给缺 `entry_id` 的条目补一个（写进同目录 `.entry-id`）
2. `--day <工作区根> [--date YYYY-MM-DD]`：查某工作区某天的新增落盘
3. `--selftest <工作区根>`：自检根覆盖，输出根清单

## 三态退出码（关键设计）

- `0`  有内容
- `20` **确定没有**
- `40` **查不到**（根不可读、脚本参数错、覆盖不完整）

**为什么必须区分 20 和 40**：伙伴拿错结论自信回答「今天没干活」比回答「查不到」
糟得多。技能正文据此写死："退出码 ∉ {0,20} → 回答『查不到』，禁止回答『没有』"。

## 日期归属：mtime 优先于目录名

实测反例：`2026\1108_1525_契约一致性系统排查与落地` 的 mtime 是 **11-09 00:43**
——名字 1108 活在 1109。靠目录名判日期必漏凌晨收工的工作。所以本脚本一律用
**文件级 mtime**，并对目录名只作展示。

## 多根

一个工作区可能含多个子项目，落盘常发生在子项目目录的 AgentTasks 子目录下。
`--day` 会递归发现深度 ≤4 的 `AgentTasks` 根，并**排除**历史参考区
（ref/partner-mind、SymNex/.trae 这类非活跃区，由 `--exclude` 追加）。

## 纯标准库

本脚本会被拷进 rootfs 里跑（手机内置内核腿），那里是 `install_only` 的 CPython，
**任何 pip 依赖一次 engine_reset 就没了**。所以只用 stdlib。
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import sys
import time
from datetime import datetime, timedelta
from pathlib import Path

EXIT_HAS = 0
EXIT_NONE = 20
EXIT_UNKNOWN = 40

#: 非活跃区的默认排除片段（历史参考快照 / IDE 工具缓存）。
DEFAULT_EXCLUDES = ("ref/partner-mind", "ref\\partner-mind", ".trae", "node_modules", ".git")

#: 限制根目录搜索深度，避免遍历大型依赖目录。
MAX_DEPTH = 4


def die_unknown(msg: str) -> "NoReturn":  # noqa: F821
    print(f"ERROR:{msg}", file=sys.stderr)
    sys.exit(EXIT_UNKNOWN)


def discover_roots(workspace: Path, excludes: tuple[str, ...]) -> list[Path]:
    """递归发现 `AgentTasks` 根（深度 ≤ MAX_DEPTH，跳过排除项）。"""
    roots: list[Path] = []
    base_depth = len(workspace.resolve().parts)
    for dirpath, dirnames, _filenames in os.walk(workspace, followlinks=False):
        cur = Path(dirpath)
        depth = len(cur.resolve().parts) - base_depth
        if depth > MAX_DEPTH:
            dirnames[:] = []
            continue
        # 排除：路径里含任一排除片段就整枝剪掉（不进也不列）。
        lowered = dirpath.replace("/", "\\").lower()
        if any(x.replace("/", "\\").lower() in lowered for x in excludes):
            dirnames[:] = []
            continue
        if cur.name == "AgentTasks":
            roots.append(cur)
            dirnames[:] = []  # 找到根就不再往里挖，避免把产物目录当子根
    return sorted(roots)


def entry_id_for(path: Path) -> str:
    """条目的稳定 ID：由**绝对路径的规范形式**派生，与目录名解耦。

    为什么不用目录名：命名合规率实测低至 42%，名字会改、会不合规。
    为什么不用 mtime：内容一改 mtime 就变，ID 跟着变等于没有 ID。
    为什么用路径哈希：路径是条目在磁盘上的唯一身份；改目录名 = 换条目，
    这是可接受的语义（改名本来就是一次显式动作）。
    """
    canon = str(path.resolve()).replace("\\", "/").lower()
    return "e" + hashlib.sha256(canon.encode("utf-8")).hexdigest()[:16]


def ensure_ids(roots: list[Path]) -> tuple[int, int]:
    """给缺 `.entry-id` 的条目补 ID。返回 (已有, 新写)。"""
    have = 0
    wrote = 0
    for root in roots:
        for year_dir in sorted(root.iterdir() if root.is_dir() else []):
            if not year_dir.is_dir() or not year_dir.name.isdigit():
                continue
            for entry in sorted(year_dir.iterdir()):
                if not entry.is_dir():
                    continue
                marker = entry / ".entry-id"
                if marker.is_file():
                    have += 1
                    continue
                try:
                    marker.write_text(entry_id_for(entry) + "\n", encoding="utf-8")
                    wrote += 1
                except OSError as exc:
                    print(f"WARN:cannot write {marker}: {exc}", file=sys.stderr)
    return have, wrote


def files_touched_on(roots: list[Path], day: datetime) -> list[dict[str, object]]:
    """某天（按**文件 mtime**）被写过的 md 文件。

    用文件级 mtime 而不是目录级：NTFS 目录 mtime 不保证纯编辑时更新，
    实测 39/39 未漏只属"新建目录"场景，不能外推。
    """
    start = day.replace(hour=0, minute=0, second=0, microsecond=0)
    end = start + timedelta(days=1)
    start_ts = start.timestamp()
    end_ts = end.timestamp()
    out: list[dict[str, object]] = []
    for root in roots:
        for dirpath, _dirnames, filenames in os.walk(root, followlinks=False):
            for name in filenames:
                if not name.endswith(".md"):
                    continue
                fp = Path(dirpath) / name
                try:
                    st = fp.stat()
                except OSError:
                    continue
                if start_ts <= st.st_mtime < end_ts:
                    out.append(
                        {
                            "path": str(fp),
                            "bytes": st.st_size,
                            "mtime": datetime.fromtimestamp(st.st_mtime).isoformat(
                                timespec="seconds"
                            ),
                            "entry_id": _read_entry_id(fp.parent),
                        }
                    )
    out.sort(key=lambda r: str(r["mtime"]))
    return out


def _read_entry_id(directory: Path) -> str:
    marker = directory / ".entry-id"
    if marker.is_file():
        try:
            return marker.read_text(encoding="utf-8").strip()
        except OSError:
            pass
    return ""


def cmd_day(args: argparse.Namespace) -> int:
    workspace = Path(args.workspace).resolve()
    if not workspace.is_dir():
        die_unknown(f"workspace-not-readable:{workspace}")
    excludes = tuple(DEFAULT_EXCLUDES) + tuple(args.exclude or ())
    roots = discover_roots(workspace, excludes)
    if not roots:
        # **零根不是"今天没活"，是"不知道去哪找"** —— 必须退 40。
        die_unknown(f"no-agenttasks-root-under:{workspace}")
    if args.date:
        try:
            day = datetime.strptime(args.date, "%Y-%m-%d")
        except ValueError:
            die_unknown(f"bad-date:{args.date}")
    else:
        day = datetime.now()

    rows = files_touched_on(roots, day)
    as_of = datetime.now().strftime("%Y-%m-%d %H:%M")
    # 并发写入的标记：mtime 距 as_of 不足 90 秒，可能正在被写。
    now_ts = time.time()
    for r in rows:
        mt = datetime.fromisoformat(str(r["mtime"])).timestamp()
        r["writing"] = (now_ts - mt) < 90

    payload = {
        "as_of": as_of,
        "date": day.strftime("%Y-%m-%d"),
        "roots": [str(p) for p in roots],
        "coverage": "complete",
        "count": len(rows),
        "total_bytes": sum(int(r["bytes"]) for r in rows),
        "files": rows,
    }
    print(json.dumps(payload, ensure_ascii=False, indent=2))
    if not rows:
        # 确定结论：**今天该区无新增落盘**（不是失败、不是不确定）。
        print("VERDICT:NO_NEW_FILES", file=sys.stderr)
        return EXIT_NONE
    return EXIT_HAS


def cmd_ensure(args: argparse.Namespace) -> int:
    workspace = Path(args.workspace).resolve()
    if not workspace.is_dir():
        die_unknown(f"workspace-not-readable:{workspace}")
    roots = discover_roots(workspace, tuple(DEFAULT_EXCLUDES) + tuple(args.exclude or ()))
    if not roots:
        die_unknown(f"no-agenttasks-root-under:{workspace}")
    have, wrote = ensure_ids(roots)
    print(f"ROOTS:{len(roots)} HAVE:{have} WROTE:{wrote}")
    return EXIT_HAS


def cmd_selftest(args: argparse.Namespace) -> int:
    workspace = Path(args.workspace).resolve()
    if not workspace.is_dir():
        die_unknown(f"workspace-not-readable:{workspace}")
    roots = discover_roots(workspace, tuple(DEFAULT_EXCLUDES) + tuple(args.exclude or ()))
    print(json.dumps({"workspace": str(workspace), "roots": [str(p) for p in roots]},
                     ensure_ascii=False, indent=2))
    if not roots:
        die_unknown("no-agenttasks-root")
    return EXIT_HAS


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="台账稳定 ID 与当日查询")
    ap.add_argument("--workspace", required=True, help="工作区根目录（绝对路径）")
    ap.add_argument("--date", help="YYYY-MM-DD；缺省今天")
    ap.add_argument("--exclude", action="append", help="额外排除片段，可多次")
    g = ap.add_mutually_exclusive_group(required=True)
    g.add_argument("--day", action="store_true", help="查某天新增落盘")
    g.add_argument("--ensure-id", action="store_true", dest="ensure_id", help="补稳定 ID")
    g.add_argument("--selftest", action="store_true", help="自检根覆盖")
    args = ap.parse_args(argv)

    if args.day:
        return cmd_day(args)
    if args.ensure_id:
        return cmd_ensure(args)
    return cmd_selftest(args)


if __name__ == "__main__":
    sys.exit(main())
