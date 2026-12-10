#!/bin/sh

set -eu

GECKO_DIST_BIN="${GECKO_DIST}/bin"
APP_BUNDLE="${TARGET_BUILD_DIR}/${WRAPPER_NAME}"
FRAMEWORKS_DIR="${APP_BUNDLE}/Frameworks"
GECKOVIEW_FW="${FRAMEWORKS_DIR}/GeckoView.framework"
GECKOVIEW_FW_FRAMEWORKS="${GECKOVIEW_FW}/Frameworks"

SIGN_IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:-}"
if [ "${CODE_SIGNING_ALLOWED:-YES}" = "NO" ] || [ -z "${SIGN_IDENTITY}" ]; then
	SIGN_IDENTITY=-
fi

# B.2 — default-theme: ưu tiên đọc từ thư mục Prebuilt (${GECKO_DIST}/../default-theme,
# tức gốc gói prebuilt — export-engine.sh đóng gói default-theme/ ở gốc gói theo
# đúng layout B.1 trong kế hoạch GPT phê duyệt, KHÔNG nằm trong dist/).
# SỬA KHI TỔNG HỢP GÓI (coordinator): bản staged ban đầu đọc ${GECKO_DIST}/default-theme
# (trong dist/) nhưng export lại đặt default-theme/ ở gốc gói → AddGecko sẽ exit 1
# trên mọi build app-only từ prebuilt. Đã sửa về ${GECKO_DIST}/../default-theme
# (giống track MuSe). Chỉ dùng source engine/firefox khi build tại chỗ.
# Không tìm thấy ở đâu thì dừng rõ ràng thay vì chép rỗng.
if [ -d "${GECKO_DIST}/../default-theme" ]; then
	DEFAULT_THEME_SRC="${GECKO_DIST}/../default-theme"
elif [ -d "${SRCROOT}/../engine/firefox/toolkit/mozapps/extensions/default-theme" ]; then
	DEFAULT_THEME_SRC="${SRCROOT}/../engine/firefox/toolkit/mozapps/extensions/default-theme"
else
	echo "AddGecko.sh: không tìm thấy default-theme (cần \${GECKO_DIST}/../default-theme hoặc engine/firefox source)" >&2
	exit 1
fi

mkdir -p "${FRAMEWORKS_DIR}"
mkdir -p "${GECKOVIEW_FW_FRAMEWORKS}"

# copy dylibs and XUL, then sign
cp -fL "${GECKO_DIST_BIN}/"*.dylib "${FRAMEWORKS_DIR}/"
cp -fL "${GECKO_DIST_BIN}/XUL" "${FRAMEWORKS_DIR}/XUL"

# B.5 — Strip local symbol (strip -x), MẶC ĐỊNH TẮT (STRIP_GECKO_SYMBOLS=0).
# Vị trí: ngay sau cp -fL, TRƯỚC vòng lặp codesign (binary chỉ ký 1 lần).
# CHỈ strip theo allowlist; vòng thử ĐẦU TIÊN chỉ có XUL. Mở rộng dần bằng
# STRIP_GECKO_ALLOWLIST, ví dụ:
#   STRIP_GECKO_ALLOWLIST="XUL libGLESv2.dylib libgkcodecs.dylib libmozavcodec.dylib libmozinference.dylib"
# KHÔNG BAO GIỜ strip: libswift_Concurrency.dylib, Reynard (app ChatGPT),
# app extension, thư viện NSS. strip -x chỉ cắt local symbol trong LC_SYMTAB,
# không chạm dynamic symbol (dlsym vẫn tra được) và không xóa entitlements
# chưa ký — nhưng phía browser sạch không có nghĩa XUL nội bộ an toàn tuyệt đối.
# TIÊU CHÍ NGHIỆM THU (GPT yêu cầu, đo trên bản thử trước khi bật mặc định):
#   - Dung lượng: đo TIPA, XUL và symbol table TRƯỚC/SAU strip.
#   - Metadata: bảo toàn dữ liệu Mach-O cần thiết (kiểm tra 1 lần).
#   - Chữ ký: kiểm tra binary đã sửa + kết quả codesign sau strip.
#   - TrollStore: cài mới VÀ cập nhật đều thành công.
#   - JIT: duyệt web nặng bình thường (JIT hoạt động).
#   - WebExtensions: không lỗi hồi quy.
#   - Crash reporting: phân tích được bằng artifact tương ứng (gói debug B.1).
# Chỉ bật mặc định sau khi người dùng chấp thuận đổi chính sách giữ symbol
# ngày 13/11/2026. Kỳ vọng có điều kiện (chưa đo thực tế): giảm 8–11 MB TIPA.
STRIP_GECKO_SYMBOLS="${STRIP_GECKO_SYMBOLS:-0}"
STRIP_GECKO_ALLOWLIST="${STRIP_GECKO_ALLOWLIST:-XUL}"
if [ "${STRIP_GECKO_SYMBOLS}" = "1" ]; then
	stripped=0
	for strip_file in ${STRIP_GECKO_ALLOWLIST}; do
		if [ -f "${FRAMEWORKS_DIR}/${strip_file}" ]; then
			echo "AddGecko.sh: strip -x ${strip_file}"
			xcrun strip -x "${FRAMEWORKS_DIR}/${strip_file}" || { echo "AddGecko.sh: ERROR: strip failed for ${strip_file}"; exit 1; }
			stripped=$((stripped + 1))
		else
			echo "AddGecko.sh: ERROR: strip target missing: ${strip_file}"
			exit 1
		fi
	done
	if [ "${stripped}" = "0" ]; then
		echo "AddGecko.sh: ERROR: STRIP_GECKO_SYMBOLS=1 but nothing was stripped"
		exit 1
	fi
fi

for file in "${FRAMEWORKS_DIR}/XUL" "${FRAMEWORKS_DIR}/"*.dylib; do
	if [ -f "${file}" ]; then
		codesign --force --sign "${SIGN_IDENTITY}" --preserve-metadata=identifier,entitlements "${file}"
	fi
done

# B.6 — omni.ja (nếu có trong GECKO_DIST, do stage-omnijar.py tạo từ Prebuilt):
# các thư mục đã gom vào omni.ja (liệt kê trong omni-includes.txt) thì loại
# khỏi rsync rời bên dưới, để runtime không bị trùng lặp.
# U12: chi khi OMNIJA_ENABLED=1 — tuc workflow da stage thanh cong trong lan
# build nay (Stage step ghi OMNIJA_ENABLED=1 vao $GITHUB_ENV; build_omnijar=false
# thi flag o 0). Mac dinh 0: khong doc omni-includes.txt, khong chep omni.ja hay
# chrome.manifest; file staging cu trong prebuilt/objdir khong bao gio tu nhan.
# Cleanup step trong workflow chi la lop phong ve bo sung.
OMNIJA_ENABLED="${OMNIJA_ENABLED:-0}"
OMNI_RSYNC_EXCLUDES=""
if [ "${OMNIJA_ENABLED}" = "1" ] && [ -f "${GECKO_DIST}/omni-includes.txt" ]; then
	while IFS= read -r omni_dir || [ -n "${omni_dir}" ]; do
		case "${omni_dir}" in
			''|'#'*) continue ;;
		esac
		OMNI_RSYNC_EXCLUDES="${OMNI_RSYNC_EXCLUDES} --exclude ${omni_dir}"
	done < "${GECKO_DIST}/omni-includes.txt"
fi

# copy the rest of the files, excluding the ones we already copied and the test files
# B.4 — Thêm --delete-excluded (chỉ scope trong ${GECKOVIEW_FW_FRAMEWORKS},
# TRƯỚC bước chép default-theme) để file đã tồn tại ở đích nhưng nay bị
# exclude cũng bị xóa; mở rộng --exclude cho CLI/test đã kiểm tra (A.3):
# certutil + pk12util: 0 tham chiếu trong XUL; xpcshell + pingsender: tham chiếu
# chỉ là text/tên, file binary không chạy được trên iOS jailed.
# GIỮ plugin-container (có tham chiếu tên tiến trình con, chưa chứng minh xong).
# shellcheck disable=SC2086
rsync -pvtrlL --delete --delete-excluded --exclude "XUL" --exclude "*.dylib" --exclude "Test*" --exclude "test_*" --exclude "*_unittest" --exclude "certutil" --exclude "pk12util" --exclude "pingsender" --exclude "xpcshell" --exclude ".lldbinit" --exclude "*.gtest" --exclude "gmp-fake*" --exclude ".mkdir.done" ${OMNI_RSYNC_EXCLUDES} "${GECKO_DIST_BIN}/" "${GECKOVIEW_FW_FRAMEWORKS}"

# B.6 — Chép omni.ja đã staging vào GeckoView.framework/Frameworks/ (nếu có).
if [ "${OMNIJA_ENABLED}" = "1" ] && [ -f "${GECKO_DIST}/omni.ja" ]; then
	cp -fL "${GECKO_DIST}/omni.ja" "${GECKOVIEW_FW_FRAMEWORKS}/omni.ja"
fi
# B.6 — chrome.manifest do mozpack sinh ra (nằm cạnh omni.ja ở ${GECKO_DIST}/,
# với các entry đã viết lại thành jar:omni.ja!...) thì ghi đè lên bản gốc
# mà rsync vừa chép từ dist/bin/ (bản gốc trỏ tới file rời đã gom vào jar).
if [ "${OMNIJA_ENABLED}" = "1" ] && [ -f "${GECKO_DIST}/chrome.manifest" ]; then
	cp -fL "${GECKO_DIST}/chrome.manifest" "${GECKOVIEW_FW_FRAMEWORKS}/chrome.manifest"
fi

# default theme missing error fix
mkdir -p "${GECKOVIEW_FW_FRAMEWORKS}/default-theme"
cp -RfL "${DEFAULT_THEME_SRC}/" "${GECKOVIEW_FW_FRAMEWORKS}/default-theme/"
# B.4 — grep -qF trước khi ghi để không nhân đôi dòng resource nếu
# chrome.manifest đã có (ví dụ khi chạy lại trên thư mục đích cũ).
if ! grep -qF "resource default-theme file:default-theme/" "${GECKOVIEW_FW_FRAMEWORKS}/chrome.manifest" 2>/dev/null; then
	echo "resource default-theme file:default-theme/" >> "${GECKOVIEW_FW_FRAMEWORKS}/chrome.manifest"
fi

# sign the GeckoView.framework
codesign --force --sign "${SIGN_IDENTITY}" "${GECKOVIEW_FW}"
