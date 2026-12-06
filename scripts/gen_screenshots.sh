#!/usr/bin/env bash
# gen_screenshots.sh — рендер скриншотов: каждый захваченный вывод
# из results/capture/*.txt превращается в PNG «терминального окна».
# Это fallback для real_screenshots.sh: пропускает пустые и уже снятые
# «настоящими» кадрами, порядок отсортирован для повторяемости.
set -uo pipefail
PROJ_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CAPTURE="$PROJ_DIR/results/capture"
SHOTS="$PROJ_DIR/results/screenshots"
mkdir -p "$SHOTS"
for f in $(ls "$CAPTURE"/*.txt 2>/dev/null | sort); do
  [ -s "$f" ] || continue
  name="$(basename "$f" .txt)"
  if [ -s "$SHOTS/$name.png" ]; then
    echo "пропуск $name: настоящий скриншот уже есть"
    continue
  fi
  python3 "$PROJ_DIR/tools/render_screenshots.py" "$f" "$SHOTS/$name.png" \
    || echo "не удалось: $name"
done
echo "Скриншоты: $SHOTS"
