#!/usr/bin/env bash
# 把 500 Lines or Less 抓成本地单文件 HTML（CSS、图片内联进单个 .html）。
# 该书没有免费成书电子版，官网只提供 HTML，所以用 monolith 逐页固化。
# 依赖：brew install monolith
set -euo pipefail

cd "$(dirname "$0")"
command -v monolith >/dev/null || { echo "缺少 monolith：brew install monolith" >&2; exit 1; }

BASE="https://aosabook.org/en/500L"
mkdir -p 500lines

# 章节列表从目录页解析，书更新时脚本不用改
index=$(mktemp -t 500l)
curl -fsSL --retry 3 "$BASE/index.html" -o "$index"
monolith -o 500lines/index.html "$BASE/index.html"

pages=$(grep -oE 'href="[^"#]+\.html"' "$index" | sed 's/href="//; s/"$//' | sort -u)
[[ -n "$pages" ]] || { echo "目录页未解析出章节链接，官网结构可能变了" >&2; exit 1; }

for page in $pages; do
  case "$page" in
    http*|/*) url="$page" ;;          # 目录页里既有相对路径也有绝对 URL
    *)        url="$BASE/$page" ;;
  esac
  name=$(basename "${url%%#*}")
  monolith -o "500lines/$name" "$url"
  printf 'ok     %s (%s)\n' "$name" "$(du -h "500lines/$name" | cut -f1)"
done

echo
echo "共 $(ls 500lines | wc -l | tr -d ' ') 个文件，位于 $(pwd)/500lines"
