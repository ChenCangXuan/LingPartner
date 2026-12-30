"""只将投稿元数据用于固定提示，不执行或回显外部输入。"""

import json
import os
import re
import urllib.request

MARKER = "<!-- lingpartner-pr-review:v1 -->"
BOT = "github-actions[bot]"
MAX_FILES = 3000


def has_evidence(body):
    # 忽略示例、模板标题和勾选项。这里仅检测是否提供了线索，不评判真实性。
    body = re.sub(r"<!--.*?-->", "", body or "", flags=re.S)
    body = re.sub(r"(?m)^\s*(?:#+|[-*] \[[ xX]\]|>).*$", "", body)
    body = body.replace("实际检查过的步骤、平台与结果", "").replace("尚未覆盖的情况和希望别人帮忙验证的部分", "")
    return bool(re.search(
        r"\b(?:pytest|flutter test|dart test|npm test|passed|reproduced|untested)\b"
        r"|测试通过|用例通过|复现步骤|实测|修复前|修复后|未验证|未测试|无法验证|需要补测|验证结果|已验证",
        body, flags=re.I,
    ))


def summarize(files, total, body):
    def is_doc(path):
        return path.lower().endswith((".md", ".rst", ".txt")) or path.startswith(".github/ISSUE_TEMPLATE/")

    def ignore(item):
        path = item["filename"]
        return (item["status"] == "renamed" and not item["changes"]) or path.endswith(
            (".lock", ".g.dart", ".freezed.dart", ".gen.dart", "/package-lock.json")
        )

    code = [f for f in files if not ignore(f) and not is_doc(f["filename"])]
    changes = sum(f["changes"] for f in code)
    truncated = len(files) < total
    notes = []
    if truncated:
        notes.append("文件清单不完整，请维护者核对全部改动。")
    if len(code) >= 20 or changes >= 800:
        notes.append("改动较大。若包含可独立验证的工作，请拆成多个 PR。若必须一起修改，请说明原因。")
    if (code or truncated) and not has_evidence(body):
        notes.append("暂未识别到验证说明。请补充复现步骤、实际验证结果或测试命令。缺设备时请写明未验证的部分，无需提交私人截图或日志。")
    if not code and not truncated:
        notes.append("本次以文档、表单或辅助文件为主，请确认改动的示例和链接。无需提供设备测试。")
    if not notes:
        notes.append("已找到验证说明，具体结果仍需审阅。")
    return "\n".join([
        MARKER, "### 灵伙伴 · 自动初审", "",
        f"本次共修改 {total} 个文件。已统计的非文档改动涉及 {len(code)} 个文件，增删共 {changes} 行。", "",
        *["- " + message for message in notes], "",
        "此提醒只核对范围和说明，不代表批准或拒绝。离线检查结果请看下方 Checks。更新代码或说明后，此评论会随之更新。",
    ])


def api(path, method="GET", body=None):
    url = "https://api.github.com/repos/" + os.environ["GITHUB_REPOSITORY"] + path
    req = urllib.request.Request(url, method=method, headers={
        "Authorization": "Bearer " + os.environ["GITHUB_TOKEN"],
        "Accept": "application/vnd.github+json",
        "Content-Type": "application/json",
    }, data=json.dumps({"body": body}).encode() if body is not None else None)
    with urllib.request.urlopen(req, timeout=20) as response:
        return json.load(response)


def pages(request, path, limit=None):
    page = 1
    while limit is None or (page - 1) * 100 < limit:
        rows = request(f"{path}?per_page=100&page={page}")
        yield from rows
        if len(rows) < 100:
            break
        page += 1


def review(number, request=api):
    pull = f"/pulls/{int(number)}"
    pr = request(pull)
    if pr["draft"] or pr["state"] != "open" or pr["base"]["ref"] != "main":
        return
    total = pr["changed_files"]
    files = list(pages(request, pull + "/files", min(total, MAX_FILES)))
    text = summarize(files, total, pr["body"])
    path = f"/issues/{int(number)}/comments"
    for item in pages(request, path):
        if (item.get("user") or {}).get("login") == BOT and (item.get("body") or "").startswith(MARKER):
            if item["body"] != text:
                request(f"/issues/comments/{int(item['id'])}", "PATCH", text)
            return
    request(path, "POST", text)


if __name__ == "__main__":
    review(os.environ["PR_NUMBER"])
