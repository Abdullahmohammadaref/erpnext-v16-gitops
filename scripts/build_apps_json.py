#!/usr/bin/env python3
"""Convert config/apps.jsonc -> strict apps.json with optional production pin enforcement."""
import argparse
import json
import re
import sys
from pathlib import Path

MOVING_BRANCHES = {"main", "master", "develop", "version-14", "version-15", "version-16", "head"}
# Upstream repos that publish no git tags (stock bench init rejects raw commit SHAs).
NO_TAG_BRANCH_ALLOWLIST = {
    "https://github.com/frappe/telephony": {"develop"},
}
HEX_SHA_RE = re.compile(r"^[0-9a-fA-F]{40}$")
TAG_RE = re.compile(r"^v?\d+\.\d+\.\d+([-.][0-9A-Za-z.]+)?$")


def strip_jsonc_comments(text: str) -> str:
    """Remove full-line // comments and trailing commas without corrupting URLs."""
    no_comments = re.sub(r"^\s*//.*$", "", text, flags=re.MULTILINE)
    return re.sub(r",\s*([}\]])", r"\1", no_comments)


def main() -> int:
    parser = argparse.ArgumentParser(description="Build strict apps.json from apps.jsonc")
    parser.add_argument("src", nargs="?", default="config/apps.jsonc")
    parser.add_argument("dst", nargs="?", default="apps.json")
    parser.add_argument("--strict", action="store_true", help="Fail on placeholders, moving branches, or invalid pins")
    args = parser.parse_args()

    raw = Path(args.src).read_text(encoding="utf-8")
    data = json.loads(strip_jsonc_comments(raw))

    if not isinstance(data, list) or not data:
        raise ValueError("apps.jsonc must be a non-empty JSON array.")

    seen_urls: set[str] = set()
    errors: list[str] = []

    for idx, entry in enumerate(data):
        if not isinstance(entry, dict) or not entry.get("url") or not entry.get("branch"):
            errors.append(f"Entry {idx} missing 'url' or 'branch'.")
            continue
        url = entry["url"].strip()
        ref = entry["branch"].strip()
        norm_url = url.lower().rstrip("/").removesuffix(".git")
        if norm_url in seen_urls:
            errors.append(f"Duplicate app URL: {url}")
        seen_urls.add(norm_url)

        if "REPLACE_WITH" in ref:
            errors.append(f"Unfilled placeholder ref for {url}: '{ref}'")
        elif ref.lower() in NO_TAG_BRANCH_ALLOWLIST.get(norm_url, set()):
            print(
                f"INFO: allowing '{ref}' for {url} (upstream publishes no tags; bench init rejects raw SHAs).",
                file=sys.stderr,
            )
        elif ref.lower() in MOVING_BRANCHES:
            msg = f"{url} tracks moving branch '{ref}' (pin a tag or 40-char SHA for production)."
            if args.strict:
                errors.append(msg)
            else:
                print(f"WARNING: {msg}", file=sys.stderr)
        elif not (HEX_SHA_RE.match(ref) or TAG_RE.match(ref)):
            msg = f"{url} uses non-standard ref '{ref}' (expected semver tag or 40-char commit SHA)."
            if args.strict:
                errors.append(msg)
            else:
                print(f"WARNING: {msg}", file=sys.stderr)

    if errors:
        for err in errors:
            print(f"ERROR: {err}", file=sys.stderr)
        return 1

    Path(args.dst).write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    print(f"Wrote {len(data)} apps to {args.dst}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
