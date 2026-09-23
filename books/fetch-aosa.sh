#!/usr/bin/env bash
# 下载 AOSA 系列离线版本。
# 官网只提供 HTML，且 buy 页只有 Lulu / Kindle 付费链接；这里用的是 Internet Archive
# 上按 CC BY 3.0 授权的成书电子版，直链稳定、可重复执行。
set -euo pipefail

cd "$(dirname "$0")"

# name|url|bytes|md5
FILES=(
  "aosa-v1.pdf|https://archive.org/download/aosa_v1/aosa_v1.pdf|6119038|"
  "aosa-v2.pdf|https://archive.org/download/aosa_v2/aosa_v2.pdf|5445899|"
  "posa.pdf|https://archive.org/download/perfosa/posa.pdf|4666938|"
)

fail=0
for entry in "${FILES[@]}"; do
  IFS='|' read -r name url bytes md5 <<<"$entry"

  # 只在期望大小已知且一致时跳过；否则重下，避免把上次中断的半截文件当成完整的
  if [[ -f "$name" && -n "$bytes" ]]; then
    actual=$(wc -c <"$name" | tr -d ' ')
    if [[ "$actual" == "$bytes" ]]; then
      echo "skip   $name (已存在，$actual 字节)"
      continue
    fi
    echo "重下   $name (本地 $actual 字节，期望 $bytes)"
  fi

  # 先落 .tmp 再改名，中断时不会留下看似完整的文件
  curl -fL --retry 3 --retry-delay 2 --connect-timeout 15 -o "$name.tmp" "$url"
  actual=$(wc -c <"$name.tmp" | tr -d ' ')
  if [[ -n "$bytes" && "$actual" != "$bytes" ]]; then
    echo "FAIL   $name 大小不符：$actual != $bytes" >&2
    rm -f "$name.tmp"
    fail=1
    continue
  fi
  if [[ -n "$md5" ]] && [[ "$(md5 -q "$name.tmp")" != "$md5" ]]; then
    echo "FAIL   $name md5 不符" >&2
    rm -f "$name.tmp"
    fail=1
    continue
  fi
  mv "$name.tmp" "$name"
  echo "ok     $name ($actual 字节)"
done

echo
find . -maxdepth 1 -type f -name '*.pdf' -exec ls -lh {} +
exit $fail
