"""离线读取社区诊断报告，只解析固定集合的结构化事件。

公开附件固定为 diagnostic.txt，唯一内容是严格字段的 JSON 文本。解析器不执行
命令、不联网、不读取其他文件，也不接受原始文本、ID 或原始时间戳。
"""
from __future__ import annotations

import argparse
from collections import Counter
import json
from pathlib import Path
import sys

REPORT_NAME = "diagnostic.txt"
MAX_BYTES = 256 * 1024
MAX_EVENTS = 400
VERSION = 1
APP = "2.32.0+139"
PLATFORMS = frozenset({"android", "windows"})
EDITIONS = frozenset({"community", "personal"})
SOURCES = frozenset({"phone", "desktop"})
AREAS = frozenset({"app", "pair", "task", "model", "file", "sync", "storage", "network", "ui", "reminder","action","marker","performance","nav","worker","router","observe","terminal","update","modelChoice"})
STATES = frozenset({"start", "ok", "fail", "wait", "retry", "cancel", "timeout", "offline", "denied", "crash", "info","debug","warn","marked","skipped","pending","running","unresolved"})
CODES = frozenset({"gap","taskRead","taskChange","peerModels","pairing","peerOffice","chatRead","chatSend","noteRead","attachment","approval","syncWorkspace","bundle","routine","memory","slowFrame","modelRetry","historyFail","systemCancelled","syncLog", "displayed", "displayMismatch", "reminderOff","noTime","badOverride","noTrigger","skipped","done","scheduled","exactDenied","rejected","attempted","kept","deferred","past","later","cancelled","persistFailed","userCancelled","superseded","conflict","revoked","abandoned","hashMismatch","manualMark","modelSaved","modelReady","modelMatch","modelMismatch","modelOverride","modelCall","connection","boot","turn","stall","processExit","trace","native","observed","stored","uiEvent","refresh","logRecord"})
ENTRIES = frozenset({"coldStart","settingsChanged","taskChanged"})
MAX_OFFSET_MS = 604800000
MAX_MS = 3600000
MAX_REF = 400
TOP_KEYS = frozenset({"v", "app", "platform", "edition", "events"})
EVENT_KEYS = frozenset({"source", "offset", "area", "state", "ms", "ref"})


class DiagnosticError(ValueError):
    """报告体积、结构或字段值不符合公开格式。"""


def _is_int(value: object) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _valid_app(value: object) -> bool:
    if value == "unknown":
        return True
    if not isinstance(value, str):
        return False
    main, sep, build = value.partition("+")
    parts = main.split(".")
    if len(parts) != 3 or any(not part.isascii() or not part.isdigit() for part in parts):
        return False
    if not sep:
        return True
    return bool(build) and build.isascii() and build.isdigit()


def _fail(message: str) -> None:
    raise DiagnosticError(message)


def _no_duplicate_keys(pairs: list[tuple[str, object]]) -> dict:
    obj: dict = {}
    for key, value in pairs:
        if key in obj:
            _fail("报告含重复字段")
        obj[key] = value
    return obj


def parse_report(data: bytes | str) -> dict:
    """校验并返回规范化报告；输入过大或含额外字段时拒绝。"""
    if isinstance(data, str):
        raw = data.encode("utf-8")
    else:
        raw = data
    if not raw:
        _fail("报告为空")
    if len(raw) > MAX_BYTES:
        _fail("报告超过大小上限")
    try:
        obj = json.loads(raw.decode("utf-8"), object_pairs_hook=_no_duplicate_keys,
                         parse_constant=lambda _: (_ for _ in ()).throw(ValueError))
    except (UnicodeError, ValueError, RecursionError) as exc:
        raise DiagnosticError("报告不是有效的 UTF-8 JSON") from exc
    if not isinstance(obj, dict) or set(obj) != TOP_KEYS:
        _fail("顶层字段必须严格为 v/app/platform/edition/events")
    if obj["v"] != VERSION or _is_int(obj["v"]) is False:
        _fail("仅支持版本 1")
    if not _valid_app(obj["app"]):
        _fail("版本格式无效")
    if (not isinstance(obj["platform"], str) or not isinstance(obj["edition"], str)
            or obj["platform"] not in PLATFORMS or obj["edition"] not in EDITIONS):
        _fail("平台或版本标识无效")
    events = obj["events"]
    if not isinstance(events, list) or len(events) > MAX_EVENTS:
        _fail("事件必须是数组且不超过 400 条")
    for event in events:
        if not isinstance(event, dict) or not EVENT_KEYS <= set(event) <= EVENT_KEYS | {"code","entry","step"}:
            _fail("事件字段必须严格为 source/offset/area/state/ms/ref")
        for key, allowed in (("code", CODES), ("entry", ENTRIES)):
            if key in event and (not isinstance(event[key], str) or event[key] not in allowed):
                _fail("未知的技术事件类型")
        if "step" in event and (not _is_int(event["step"]) or not 0 <= event["step"] <= 1000000):
            _fail("步骤编号超出范围")
        if not all(isinstance(event[key], str) for key in ("source", "area", "state")):
            _fail("事件枚举字段必须是字符串")
        if event["source"] not in SOURCES or event["area"] not in AREAS or event["state"] not in STATES:
            _fail("事件枚举值无效")
        if not (_is_int(event["offset"]) and 0 <= event["offset"] <= MAX_OFFSET_MS):
            _fail("offset 超出范围")
        if not (_is_int(event["ms"]) and 0 <= event["ms"] <= MAX_MS):
            _fail("ms 超出范围")
        if not (_is_int(event["ref"]) and 0 <= event["ref"] <= MAX_REF):
            _fail("ref 超出范围")
    return obj


def read_report(path: Path) -> dict:
    """只读取单个固定名称的普通文件，不跟随链接或目录。"""
    if path.name != REPORT_NAME:
        _fail("附件必须命名为 diagnostic.txt")
    if path.is_symlink() or not path.is_file():
        _fail("报告必须是普通文件")
    if path.stat().st_size > MAX_BYTES:
        _fail("报告超过大小上限")
    with path.open("rb") as stream:
        return parse_report(stream.read(MAX_BYTES + 1))


def summarize(report: dict) -> dict:
    """输出不含原始文本的聚合摘要，供 Issue 维护者阅读。"""
    events = report["events"]
    states = Counter(event["state"] for event in events)
    areas = Counter(event["area"] for event in events)
    sources = Counter(event["source"] for event in events)
    problems = [event for event in events if event["state"] in {"fail", "crash", "timeout", "denied", "offline", "warn", "unresolved"}]
    spans = [event["offset"] for event in events]
    return {
        "app": report["app"],
        "platform": report["platform"],
        "edition": report["edition"],
        "events": len(events),
        "sources": dict(sorted(sources.items())),
        "states": dict(sorted(states.items())),
        "decisions": dict(Counter(e["code"] for e in events if "code" in e)),
        "areas": dict(sorted(areas.items())),
        "problem_states": dict(sorted(Counter(event["state"] for event in problems).items())),
        "first_offset_ms": min((event["offset"] for event in events), default=None),
        "last_offset_ms": max(spans, default=None),
        "max_duration_ms": max((event["ms"] for event in events), default=None),
    }


def replay(report: dict) -> dict:
    """Drive a deterministic in-memory fault sequence, with no real operations."""
    actions = []
    connections = {"phone": "unknown", "desktop": "unknown"}
    requests = {}
    clock = 0
    for event in sorted(report["events"], key=lambda item: item["offset"]):
        now = event["offset"]
        source, state, ref = event["source"], event["state"], event["ref"]
        if event["area"] == "network":
            if state in ("offline", "timeout", "fail"):
                connections[source] = "offline"
            elif state == "ok":
                connections[source] = "online"
            elif state == "retry":
                connections[source] = "reconnecting"
        if ref:
            requests.setdefault(str(ref), {})[source] = state
        actions.append({"afterMs": now-clock, "device": source, "step": event["area"],
                        "ref": ref, "outcome": state, "connection": connections[source],
                        **{k: event[k] for k in ("code", "entry") if k in event}})
        clock = now
    return {"synthetic": True, "durationMs": clock, "steps": actions,
            "finalByRequest": requests, "connections": connections}


def example_report() -> dict:
    """合成故障复现示例，全部虚构，不含原始文本或真实标识。"""
    return {
        "v": 1,
        "app": APP,
        "platform": "android",
        "edition": "community",
        "events": [
            {"source": "phone", "offset": 0, "area": "app", "state": "start", "ms": 120, "ref": 1},
            {"source": "phone", "offset": 150, "area": "pair", "state": "wait", "ms": 900, "ref": 2},
            {"source": "desktop", "offset": 1100, "area": "pair", "state": "timeout", "ms": 3000, "ref": 2},
            {"source": "desktop", "offset": 4200, "area": "sync", "state": "retry", "ms": 600, "ref": 3},
        ],
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("path", nargs="?", type=Path, help="单个 diagnostic.txt 路径")
    actions=parser.add_mutually_exclusive_group()
    actions.add_argument("--summary", action="store_true", help="只输出聚合摘要")
    actions.add_argument("--replay", action="store_true", help="按相对时间重演合成状态，不发出请求")
    parser.add_argument("--example", action="store_true", help="输出合成故障复现示例")
    args = parser.parse_args(argv)
    try:
        if args.example:
            report = parse_report(json.dumps(example_report(), ensure_ascii=False, separators=(",", ":")))
        elif args.path is not None:
            report = read_report(args.path)
        else:
            parser.error("提供 diagnostic.txt 路径，或使用 --example")
            return 2
        result = replay(report) if args.replay else summarize(report) if args.summary else report
        print(json.dumps(result, ensure_ascii=False, sort_keys=True, separators=(",", ":")))
        return 0
    except (DiagnosticError, OSError) as exc:
        reason = str(exc) if isinstance(exc, DiagnosticError) else "无法读取文件"
        print(f"diagnostic.txt 无效：{reason}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
