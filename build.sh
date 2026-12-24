#!/bin/bash
# Сборка Claude Usage Widget (без Xcode, только Command Line Tools)
set -e

GREEN="\033[0;32m"; YELLOW="\033[1;33m"; RED="\033[0;31m"; NC="\033[0m"
info()  { echo -e "${GREEN}▶ $1${NC}"; }
warn()  { echo -e "${YELLOW}⚠ $1${NC}"; }
error() { echo -e "${RED}✖ $1${NC}"; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/ClaudeWidget"
OUT="$SCRIPT_DIR/build/Release"
APP="$OUT/ClaudeWidget.app"
BIN="$APP/Contents/MacOS/ClaudeWidget"

echo ""
echo "  ✦ Claude Usage Widget (menu bar) — сборка"
echo "  ─────────────────────────────────────────────"
echo ""

# Проверяем swiftc
SWIFTC=$(xcrun --find swiftc 2>/dev/null) || error "swiftc не найден. Установи Xcode Command Line Tools: xcode-select --install"
info "Компилятор: $SWIFTC"

# Создаём структуру бандла
info "Создаю бандл..."
mkdir -p "$APP/Contents/MacOS"
mkdir -p "$APP/Contents/Resources"

# Копируем Info.plist
cp "$SRC/Info.plist" "$APP/Contents/Info.plist"

# SDK путь. Берём последний SDK 26.x, если он есть, иначе системный: код собирается
# и с SDK 27, пока в нём нет @State (там это макрос, а его плагин есть только в Xcode).
SDK=$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.*.sdk 2>/dev/null | sort -V | tail -1)
[ -n "$SDK" ] || SDK=$(xcrun --sdk macosx --show-sdk-path)
info "SDK: $SDK"

# Компилируем (старый бинарь удаляем, чтобы ошибка сборки не прошла незаметно)
rm -f "$BIN"
info "Компилирую Swift..."
xcrun swiftc \
    -parse-as-library \
    -O \
    -sdk "$SDK" \
    -target arm64-apple-macosx15.0 \
    -framework AppKit \
    -framework SwiftUI \
    -framework Foundation \
    -framework Combine \
    -framework Security \
    "$SRC"/*.swift \
    -o "$BIN" \
    2>&1 | grep -v "^$" || true

if [ ! -f "$BIN" ]; then
    error "Компиляция не удалась"
fi

info "Устанавливаю в /Applications..."
rm -rf "/Applications/ClaudeWidget.app"
cp -rf "$APP" "/Applications/ClaudeWidget.app"

info "Запускаю..."
# Останавливаем старый процесс по точному имени: с -f pkill задел бы
# и любой процесс, в аргументах которого есть путь к этой папке
pkill -x ClaudeWidget 2>/dev/null || true
sleep 0.5
open "/Applications/ClaudeWidget.app"

echo ""
echo -e "${GREEN}✔ Готово!${NC}"
echo ""
echo "  Иконка появится в строке меню (вверху экрана)."
echo "  Кликни по ней — откроется попап с данными."
echo ""
