#!/usr/bin/env python3
"""检查 vendored 的 CarWithin 文件与上游 checkout 的差异（只读，不改任何文件）。

用法:
    python3 scripts/check_upstream.py /path/to/CarWithin [--json]

依据 ThirdParty/CarWithin/UPSTREAM.json 中每条记录的 upstream / local 路径和
upstream_sha256（上次同步时上游文件的哈希），对每个文件计算本地、上游当前、
记录三方 sha256 并分类:

    unchanged                  三方一致，无需处理
    upstream-changed-safe-copy 上游变了、本地未改，可直接覆盖同步
    local-only-changed         只有本地改过，上游未变，保留本地修改
    both-changed-conflict      两边都改过且不一致，需人工合并
    already-synced             本地已与上游当前一致，但 UPSTREAM.json 记录的
                               哈希已过期，只需更新记录哈希
    missing                    本地或上游文件不存在

退出码:
    0  没有上游变化（只有 unchanged / local-only-changed）
    1  存在需要处理的上游变化（safe-copy / conflict / already-synced / missing）
    2  用法或输入错误（路径不存在、UPSTREAM.json 损坏等）

仅使用 Python 标准库。
"""

import argparse
import hashlib
import json
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
MANIFEST_PATH = REPO_ROOT / "ThirdParty" / "CarWithin" / "UPSTREAM.json"

# 分类 -> (中文标题, 处理建议)
CATEGORIES = {
    "unchanged": ("未变化", "无需处理。"),
    "upstream-changed-safe-copy": (
        "上游已更新（可直接覆盖）",
        "本地未改动，可把上游文件复制过来，并更新 UPSTREAM.json 的 upstream_sha256。",
    ),
    "local-only-changed": (
        "仅本地修改",
        "上游未变，保留本地修改，不要覆盖。",
    ),
    "both-changed-conflict": (
        "两边都改过（冲突）",
        "本地和上游都相对记录版本改过且不一致，需人工 diff 合并后再更新记录哈希。",
    ),
    "already-synced": (
        "已同步（记录哈希过期）",
        "本地已与上游当前一致，只需把 UPSTREAM.json 的 upstream_sha256 更新为当前哈希。",
    ),
    "missing": (
        "文件缺失",
        "本地或上游文件不存在，确认是上游删除/改名还是本地误删后再处理。",
    ),
}

# 出现这些分类时退出码为 1（有上游变化需要处理）。
ACTIONABLE = {
    "upstream-changed-safe-copy",
    "both-changed-conflict",
    "already-synced",
    "missing",
}


def sha256_of(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(65536), b""):
            digest.update(chunk)
    return digest.hexdigest()


def resolve_within(root, relative):
    """把清单里的相对路径解析到 root 内；越界返回 None。"""
    candidate = (root / relative).resolve()
    try:
        candidate.relative_to(root.resolve())
    except ValueError:
        return None
    return candidate


def classify(local_hash, upstream_hash, recorded_hash):
    if local_hash is None or upstream_hash is None:
        return "missing"
    if local_hash == upstream_hash:
        return "unchanged" if local_hash == recorded_hash else "already-synced"
    if upstream_hash == recorded_hash:
        return "local-only-changed"
    if local_hash == recorded_hash:
        return "upstream-changed-safe-copy"
    return "both-changed-conflict"


def check(upstream_root):
    manifest = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
    entries = manifest.get("files")
    if not isinstance(entries, list):
        raise ValueError(f"{MANIFEST_PATH} 缺少 files 数组")

    results = []
    for entry in entries:
        upstream_rel = entry["upstream"]
        local_rel = entry["local"]
        recorded = entry.get("upstream_sha256")
        local_path = resolve_within(REPO_ROOT, local_rel)
        upstream_path = resolve_within(upstream_root, upstream_rel)
        local_hash = (
            sha256_of(local_path)
            if local_path is not None and local_path.is_file()
            else None
        )
        upstream_hash = (
            sha256_of(upstream_path)
            if upstream_path is not None and upstream_path.is_file()
            else None
        )
        category = classify(local_hash, upstream_hash, recorded)
        missing_side = None
        if category == "missing":
            sides = []
            if local_hash is None:
                sides.append("本地")
            if upstream_hash is None:
                sides.append("上游")
            missing_side = "、".join(sides)
        results.append(
            {
                "upstream": upstream_rel,
                "local": local_rel,
                "category": category,
                "missing_side": missing_side,
                "local_sha256": local_hash,
                "upstream_sha256": upstream_hash,
                "recorded_upstream_sha256": recorded,
            }
        )
    return manifest, results


def print_summary(manifest, results, upstream_root):
    counts = {name: 0 for name in CATEGORIES}
    for result in results:
        counts[result["category"]] += 1

    print("CarWithin 上游同步检查（只读）")
    print(f"上游仓库: {manifest.get('repository', '未知')}")
    print(f"记录版本: {manifest.get('ref', '未知')}")
    print(f"上游路径: {upstream_root}")
    print(f"共检查 {len(results)} 个 vendored 文件。")
    print()
    for name, (title, advice) in CATEGORIES.items():
        group = [r for r in results if r["category"] == name]
        print(f"[{title}] {len(group)} 个 — {advice}")
        # unchanged 通常最多，只列数量不逐个刷屏；其余逐个列出便于处理。
        if name != "unchanged":
            for result in group:
                suffix = (
                    f"（缺失: {result['missing_side']}）"
                    if result["missing_side"]
                    else ""
                )
                print(f"  - {result['local']}  <-  {result['upstream']}{suffix}")
        print()

    actionable = sum(counts[name] for name in ACTIONABLE)
    if actionable:
        print(f"结论: 有 {actionable} 个文件需要处理上游变化（退出码 1）。")
    else:
        print("结论: 上游无变化，无需同步（退出码 0）。")
    return counts


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="比较 vendored CarWithin 文件与上游 checkout（只读）。"
    )
    parser.add_argument("upstream", help="CarWithin checkout 的路径")
    parser.add_argument(
        "--json", action="store_true", help="以 JSON 输出完整结果（含三方哈希）"
    )
    args = parser.parse_args(argv)

    upstream_root = Path(args.upstream).expanduser()
    if not upstream_root.is_dir():
        print(f"错误: 上游路径不存在或不是目录: {upstream_root}", file=sys.stderr)
        return 2
    if not MANIFEST_PATH.is_file():
        print(f"错误: 找不到清单 {MANIFEST_PATH}", file=sys.stderr)
        return 2

    try:
        manifest, results = check(upstream_root.resolve())
    except (OSError, ValueError, KeyError, json.JSONDecodeError) as error:
        print(f"错误: 读取清单或文件失败: {error}", file=sys.stderr)
        return 2

    counts = {name: 0 for name in CATEGORIES}
    for result in results:
        counts[result["category"]] += 1
    actionable = sum(counts[name] for name in ACTIONABLE)

    if args.json:
        print(
            json.dumps(
                {
                    "repository": manifest.get("repository"),
                    "ref": manifest.get("ref"),
                    "upstream_path": str(upstream_root.resolve()),
                    "total": len(results),
                    "counts": counts,
                    "actionable": actionable,
                    "files": results,
                },
                ensure_ascii=False,
                indent=2,
            )
        )
    else:
        print_summary(manifest, results, upstream_root.resolve())

    return 1 if actionable else 0


if __name__ == "__main__":
    sys.exit(main())
