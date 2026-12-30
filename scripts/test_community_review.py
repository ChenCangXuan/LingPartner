"""使用合成投稿验证提醒，不联网。"""

from scripts import community_review as cr


def change(path="lib/demo.dart", size=2, status="modified"):
    return {"filename": path, "changes": size, "status": status}


def test_thresholds_and_no_echo():
    assert "请拆成" not in cr.summarize([change(size=799)], 1, "")
    text = cr.summarize([change("lib/@private.dart", 800)], 1, "private @private")
    assert "请拆成" in text and "暂未识别" in text and "private" not in text
    assert "请拆成" in cr.summarize([change()] * 20, 20, "pytest passed")


def test_docs_generated_and_moves():
    files = [change("README.md", 1200), change(".github/ISSUE_TEMPLATE/bug.yml"),
             change("pubspec.lock", 2000), change("lib/demo.g.dart", 3000),
             change("lib/renamed.dart", 0, "renamed")]
    text = cr.summarize(files, len(files), None)
    assert "无需提供设备" in text and "请拆成" not in text
    assert "清单不完整" in cr.summarize(files, 3001, "")


def test_ignore_template_and_allow_explicit_gaps():
    assert not cr.has_evidence("## 验证结果\n<!-- pytest passed -->\n- [x] 测试通过\n已测试")
    assert cr.has_evidence("Windows 尚未验证")
    assert cr.has_evidence("flutter test test/widget_test.dart")


def test_create_update_and_deduplicate():
    pr = {"draft": False, "state": "open", "changed_files": 1, "base": {"ref": "main"}, "body": ""}
    comments = [{"user": {"login": "visitor"}, "body": cr.MARKER, "id": 3}]
    writes = []

    def request(path, method="GET", body=None):
        if method != "GET":
            writes.append((method, path, body))
        elif path == "/pulls/7":
            return pr
        elif path.startswith("/pulls/7/files?"):
            return [change()]
        elif path.startswith("/issues/7/comments?"):
            return comments
        else:
            raise AssertionError(path)

    cr.review(7, request)
    assert writes[0][:2] == ("POST", "/issues/7/comments")
    comments.append({"user": {"login": cr.BOT}, "id": 42, "body": writes[0][2]})
    cr.review(7, request)
    assert len(writes) == 1
    pr["body"] = "pytest passed"
    cr.review(7, request)
    assert writes[-1][:2] == ("PATCH", "/issues/comments/42")
    assert "已找到验证" in writes[-1][2]
    pr["draft"] = True
    cr.review(7, request)
    assert len(writes) == 2


def test_pagination():
    def request(path):
        return [1] * (100 if path.endswith("page=1") else 3)

    assert len(list(cr.pages(request, "/list"))) == 103
    assert len(list(cr.pages(request, "/list", 100))) == 100
