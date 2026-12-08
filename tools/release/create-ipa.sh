#!/bin/sh

set -eu

CLANG_PATH="$(xcrun --sdk iphoneos --find clang)"
SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)"
ARCHIVE_DIR="$ROOT_DIR/dist/Reynard.xcarchive"
APP_DIR="$ARCHIVE_DIR/Products/Applications"
WORK_DIR="$ROOT_DIR/dist/Reynard"

BUILD_TYPE="${1:-normal}"
case "$BUILD_TYPE" in
	--trollstore)
		OUTPUT_NAME="ChatGPT-TrollStore.tipa"
		PTRACE_JIT_NAME="ts_ptrace_jit"
		;;
	--jailbroken)
		OUTPUT_NAME="ChatGPT-Jailbroken.ipa"
		PTRACE_JIT_NAME="jb_ptrace_jit"
		;;
	*)
		BUILD_TYPE="normal"
		OUTPUT_NAME="ChatGPT.ipa"
		;;
esac

cd "$ROOT_DIR"

if [ ! -d "$APP_DIR" ]; then
	echo "Missing archive output at $APP_DIR"
	echo "Run tools/release/build-app.sh first."
	exit 1
fi

APP_PATH="$(find "$APP_DIR" -maxdepth 1 -type d -name '*.app' | head -n 1)"
if [ -z "$APP_PATH" ]; then
	echo "No .app found in $APP_DIR"
	exit 1
fi

rm -rf "$WORK_DIR" "$ROOT_DIR/dist/$OUTPUT_NAME"
mkdir -p "$WORK_DIR/Payload"
cp -R "$APP_PATH" "$WORK_DIR/Payload/"

# B.4 — Sửa Bundle ID TRÊN BẢN COPY trong $WORK_DIR, SAU bước copy .app
# (trước đây sửa thẳng $APP_PATH trong .xcarchive). Giữ .xcarchive gốc
# nguyên vẹn để đóng gói lại nhiều biến thể từ 1 archive khi cần.
COPIED_APP="$WORK_DIR/Payload/$(basename "$APP_PATH")"
# I absolutely hate Apple for this
# Why is my bundle identifier just become unavailable for no reason?
plutil -replace CFBundleIdentifier -string "ai.chatgpt.browser" "$COPIED_APP/Info.plist"
plutil -replace CFBundleIdentifier -string "ai.chatgpt.browser.Helper" "$COPIED_APP/PlugIns/Reynard Helper.appex/Info.plist"
plutil -replace CFBundleIdentifier -string "ai.chatgpt.browser.OpenIn" "$COPIED_APP/PlugIns/OpenIn.appex/Info.plist"

cd "$WORK_DIR"

if [ "$BUILD_TYPE" != "normal" ]; then
	PTRACE_JIT_SRC="$ROOT_DIR/browser/Reynard/JIT/Unsandboxed/ptrace_jit.c"
	PTRACE_JIT_OUT="Payload/Reynard.app/$PTRACE_JIT_NAME"

	"$CLANG_PATH" \
		-arch arm64 \
		-isysroot "$SDK_PATH" \
		-miphoneos-version-min=13.0 \
		-Os \
		"$PTRACE_JIT_SRC" \
		-o "$PTRACE_JIT_OUT"

	chmod 0755 "$PTRACE_JIT_OUT"
	ldid -S"$ROOT_DIR/browser/Reynard/JIT/Unsandboxed/ptrace_jit.entitlements" "$PTRACE_JIT_OUT"
	ldid -S"$ROOT_DIR/browser/Reynard/Entitlements/Reynard.private.entitlements" "Payload/Reynard.app/Reynard"
	ldid -S"$ROOT_DIR/browser/Helper/Entitlements/Reynard-Helper.private.entitlements" "Payload/Reynard.app/PlugIns/Reynard Helper.appex/Reynard Helper"
fi

if [ "$BUILD_TYPE" = "--jailbroken" ]; then
	# Since releases are now built on GitHub Actions, and it does not have proper signing yet (i believe it
	# requires a paid Apple developer account because of using the free one we would have to replace the
	# provisioning profile once every 7 days?). So this is a workaround for the issue where libhooker-based
	# jailbreaks just refuse to load the adhoc signed dylib and cause the app to crash.
	curl --location --output "Reynard-0.10.0.ipa" "https://github.com/minh-ton/reynard-browser/releases/download/0.10.0/Reynard.ipa" # 0.10.0 is the last one that is properly signed
	unzip -p "Reynard-0.10.0.ipa" "Payload/Reynard.app/Frameworks/libswift_Concurrency.dylib" > "Payload/Reynard.app/Frameworks/libswift_Concurrency.dylib"
fi

# ChatGPT: zip without directory entries (-D) and at max compression (-9).
# The plain `zip -r` packed 509 empty directory entries into the .tipa
# and used default compression; this saves ~800 KB on a ~103 MB file.
# Only the zip container changes — the signed app bundle inside is
# untouched, so the code signature stays valid.
zip -r -9 -D "../$OUTPUT_NAME" Payload -x "._*" -x ".DS_Store" -x "__MACOSX"

# B.4 — Đóng gói riêng .dSYM của các target Xcode trong archive, TÁCH KHỎI
# TIPA (không nhét vào Payload) và KHÔNG bắt buộc publish công khai:
# file dist/ChatGPT-dSYMs.zip để riêng, workflow chỉ upload khi cần đối chiếu
# crash (build-release.yml hiện chỉ upload 3 file IPA — dSYM không tự lên
# release). Số lượng target "4" trong kế hoạch là CHƯA XÁC MINH (chưa có
# archive thật để đếm) — script glob toàn bộ *.dSYM có trong archive và in
# số lượng thực tế ra log.
if [ -d "$ARCHIVE_DIR/dSYMs" ]; then
	DSYM_COUNT="$(find "$ARCHIVE_DIR/dSYMs" -maxdepth 1 -type d -name '*.dSYM' | wc -l | tr -d ' ')"
	echo "create-ipa.sh: tìm thấy $DSYM_COUNT .dSYM trong archive — đóng gói riêng ra dist/ChatGPT-dSYMs.zip (không đưa vào TIPA)."
	(cd "$ARCHIVE_DIR/dSYMs" && zip -r -9 -D "$ROOT_DIR/dist/ChatGPT-dSYMs.zip" . -x "._*" -x ".DS_Store" -x "__MACOSX")
else
	echo "create-ipa.sh: không có thư mục dSYMs trong archive — bỏ qua gói dSYM."
fi
