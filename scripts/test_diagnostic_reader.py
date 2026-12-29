"""离线诊断报告解析器的合成数据测试。"""
from __future__ import annotations

import copy
import json
from pathlib import Path

import pytest

from scripts import diagnostic_reader as reader


@pytest.mark.parametrize("key", ["platform", "edition"])
def test_non_text_platform_fields_rejected(key):
    data = reader.example_report()
    data[key] = []
    with pytest.raises(reader.DiagnosticError):
        reader.parse_report(json.dumps(data))


def test_example_report_is_valid_and_summarized():
    report = reader.parse_report(json.dumps(reader.example_report(), separators=(",", ":")))
    summary = reader.summarize(report)
    assert report["app"] == reader.APP
    assert summary["events"] == 4
    assert summary["states"]["timeout"] == 1
    assert summary["sources"] == {"desktop": 2, "phone": 2}
    assert summary["first_offset_ms"] == 0
    assert summary["last_offset_ms"] == 4200


def test_ordinary_reminder_decisions_are_visible_in_summary_and_replay():
    payload = reader.example_report()
    event = payload["events"][0]
    event.update(area="reminder", state="skipped", code="reminderOff", entry="taskChanged")
    payload["events"] = [event]
    data = reader.parse_report(json.dumps(payload))
    assert reader.summarize(data)["decisions"] == {"reminderOff": 1}
    assert not reader.summarize(data)["problem_states"]
    assert reader.replay(data)["steps"][0]["code"] == "reminderOff"
    for key, value in [("code", "arbitrary"), ("entry", "private"), ("due", 100), ("step", True)]:
        with pytest.raises(reader.DiagnosticError):
            reader.parse_report(json.dumps({**data, "events": [{**event, key: value}]}))


def test_replay_uses_end_times_not_double_latency():
    report=reader.example_report()
    report["events"].reverse()
    trace=reader.replay(report)
    assert trace["durationMs"]==4200
    assert [s["afterMs"] for s in trace["steps"]]==[0,150,950,3100]
    assert trace["finalByRequest"]["2"]=={"phone":"wait","desktop":"timeout"}
    assert reader.replay(report)==trace


def test_read_report_accepts_only_plain_diagnostic_txt(tmp_path: Path):
    path = tmp_path / reader.REPORT_NAME
    path.write_text(json.dumps(reader.example_report()), encoding="utf8")
    assert reader.read_report(path) == reader.example_report()
    (tmp_path / "other.txt").write_text(path.read_text(encoding="utf8"), encoding="utf8")
    with pytest.raises(reader.DiagnosticError):
        reader.read_report(tmp_path / "other.txt")
    link = tmp_path / "link-diagnostic.txt"
    link.symlink_to(path)
    with pytest.raises(reader.DiagnosticError):
        reader.read_report(link)


def test_rejects_size_limit_and_extra_fields(tmp_path: Path):
    path = tmp_path / reader.REPORT_NAME
    path.write_bytes(b" " * (reader.MAX_BYTES + 1))
    with pytest.raises(reader.DiagnosticError):
        reader.read_report(path)
    report = reader.example_report()
    report["note"] = "synthetic"
    with pytest.raises(reader.DiagnosticError):
        reader.parse_report(json.dumps(report))
    report = reader.example_report()
    report["events"][0]["text"] = "synthetic"
    with pytest.raises(reader.DiagnosticError):
        reader.parse_report(json.dumps(report))


@pytest.mark.parametrize("field,bad_value", [
    ("v", 2),
    ("app", "2.32.0+139.1"),
    ("app", "2.32"),
    ("platform", "macos"),
    ("edition", "owner"),
    ("events", {"source": "phone"}),
])
def test_rejects_invalid_top_level_values(field, bad_value):
    report = reader.example_report()
    report[field] = bad_value
    with pytest.raises(reader.DiagnosticError):
        reader.parse_report(json.dumps(report))


@pytest.mark.parametrize("field,bad_value", [
    ("source", "cloud"),
    ("offset", -1),
    ("offset", reader.MAX_OFFSET_MS + 1),
    ("offset", True),
    ("area", "camera"),
    ("state", "unknown"),
    ("ms", reader.MAX_MS + 1),
    ("ref", reader.MAX_REF + 1),
])
def test_rejects_invalid_event_values(field, bad_value):
    report = reader.example_report()
    report["events"][0][field] = bad_value
    with pytest.raises(reader.DiagnosticError):
        reader.parse_report(json.dumps(report))


def test_accepts_boundaries_and_unknown_app():
    report = reader.example_report()
    report["app"] = "unknown"
    report["events"] = [
        {"source": "phone", "offset": 0, "area": "app", "state": "start", "ms": 0, "ref": 0},
        {"source": "desktop", "offset": reader.MAX_OFFSET_MS,
         "area": "network", "state": "crash", "ms": reader.MAX_MS, "ref": reader.MAX_REF},
    ] * (reader.MAX_EVENTS // 2)
    assert len(reader.parse_report(json.dumps(report))["events"]) == reader.MAX_EVENTS


def test_cli_example_and_summary(capsys):
    assert reader.main(["--example", "--summary"]) == 0
    summary = json.loads(capsys.readouterr().out)
    assert summary["problem_states"] == {"timeout": 1}
    assert reader.main(["--example"]) == 0
    assert json.loads(capsys.readouterr().out) == reader.example_report()


def test_cli_rejects_extra_text_and_large_file(tmp_path: Path, capsys):
    path = tmp_path / reader.REPORT_NAME
    report = reader.example_report()
    report["events"][0]["raw"] = "synthetic"
    path.write_text(json.dumps(report), encoding="utf8")
    assert reader.main([str(path)]) == 1
    assert "无效" in capsys.readouterr().err
    path.write_bytes(b"x" * (reader.MAX_BYTES + 1))
    assert reader.main([str(path)]) == 1


@pytest.mark.parametrize("field,bad_value", [
    ("source", ["phone"]),
    ("area", ["app"]),
    ("state", ["start"]),
])
def test_rejects_non_string_enum_fields(field, bad_value):
    report = reader.example_report()
    report["events"][0][field] = bad_value
    with pytest.raises(reader.DiagnosticError):
        reader.parse_report(json.dumps(report))


@pytest.mark.parametrize("payload", [
    '{"v":1,"v":1,"app":"unknown","platform":"android","edition":"community","events":[]}',
    '{"v":1,"app":"unknown","platform":"android","edition":"community",'
    '"events":[{"source":"phone","offset":0,"area":"app","state":"start","ms":0,"ref":0,'
    '"ref":0}]}',
])
def test_rejects_duplicate_json_keys(payload):
    with pytest.raises(reader.DiagnosticError):
        reader.parse_report(payload)


def test_cli_bad_data_exits_cleanly(tmp_path: Path, capsys):
    path = tmp_path / reader.REPORT_NAME
    path.write_text('{"v":1,"app":"unknown","platform":"android","edition":"community",'
                    '"events":[{"source":"phone","offset":0,"area":["app"],'
                    '"state":"start","ms":0,"ref":0}]}', encoding="utf8")
    assert reader.main([str(path)]) == 1
    assert "无效" in capsys.readouterr().err
