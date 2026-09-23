#!/usr/bin/env bash
# 把 500 Lines or Less 抓成本地单文件 HTML（CSS、图片内联进单个 .html）。
# 该书没有免费成书电子版，官网只提供 HTML，所以用 monolith 逐页固化。
# 章节列表取自官网首页的目录表——这本书没有自己的目录页。
# 依赖：brew install monolith
set -euo pipefail

cd "$(dirname "$0")"
command -v monolith >/dev/null || { echo "缺少 monolith：brew install monolith" >&2; exit 1; }

BASE="https://aosabook.org/en"
mkdir -p 500lines

home=$(mktemp -t aosa)
curl -fsSL --retry 3 "$BASE/index.html" -o "$home"

pages=$(grep -oE "href=['\"]500L/[^'\"#]+\.html" "$home" | sed -E "s/href=['\"]//" | sort -u)
[[ -n "$pages" ]] || { echo "首页未解析出 500L 章节链接，官网结构可能变了" >&2; exit 1; }

for page in $pages; do
  name=$(basename "$page")
  monolith -o "500lines/$name.tmp" "$BASE/$page"
  mv "500lines/$name.tmp" "500lines/$name"
  printf 'ok     %-52s %s\n' "$name" "$(du -h "500lines/$name" | cut -f1)"
done

# 章节间引用在官网是绝对地址（http://aosabook.org/en/500L/x.html），改成同目录相对链接，
# 离线打开时点击才能在本地的文件之间跳转
python3 - <<'PY'
import pathlib, re

d = pathlib.Path("500lines")
names = {p.name for p in d.glob("*.html")}
pattern = re.compile(r'href="https?://aosabook\.org/en/500L/([^"#?]+\.html)')

count = 0
for page in d.glob("*.html"):
    html = page.read_text(encoding="utf-8")
    rewritten, hits = pattern.subn(
        lambda m: f'href="{m.group(1)}"' if m.group(1) in names else m.group(0), html
    )
    if hits:
        page.write_text(rewritten, encoding="utf-8")
        count += hits
print(f"章节间链接改写 {count} 处为本地相对链接")
PY

echo
echo "共 $(ls 500lines | wc -l | tr -d ' ') 个文件，位于 $(pwd)/500lines"
