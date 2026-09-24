#!/usr/bin/env bash

set -euo pipefail

paste_text() {
  local mode=()
  if [[ "${1:-}" == "--primary" ]]; then
    mode=(--primary)
  fi

  local types type
  types="$(wl-paste "${mode[@]}" --list-types 2>/dev/null || true)"

  for type in "text/plain;charset=utf-8" "text/plain"; do
    if grep -qxF "$type" <<<"$types"; then
      wl-paste "${mode[@]}" --no-newline --type "$type" 2>/dev/null || true
      return 0
    fi
  done

  type="$(grep -E '^text/' <<<"$types" | head -n1 || true)"
  if [[ -n "${type:-}" ]]; then
    wl-paste "${mode[@]}" --no-newline --type "$type" 2>/dev/null || true
    return 0
  fi

  return 0
}

text="$(paste_text --primary)"
if [[ -z "${text//[[:space:]]/}" ]]; then
  text="$(paste_text)"
fi

text="${text//$'\n'/ }"
text="$(printf '%s' "$text" | sed -e 's/[[:space:]]\+/ /g' -e 's/^ *//;s/ *$//')"

if [[ -z "$text" ]]; then
  exit 0
fi

exec goldendict "$text"
