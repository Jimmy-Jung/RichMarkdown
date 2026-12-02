#!/bin/bash
# Author: JunyoungJung
# Date: 2026-12-02
#
# README «스크린샷» 표의 정지컷 캡처.
#   all(기본)    → DocumentationScreenshotTests/testCaptureReadmeScreenshots
#                  01~06, 09~12, 14~16 PNG
#   code-blocks → DocumentationScreenshotTests/testCaptureCodeBlockScreenshots
#                  09-mermaid, 10-highlight, 14~16(Mermaid 세 버튼·코드 모드·받는 중) PNG
#
# 사용법: scripts/capture-readme-screenshots.sh [all|code-blocks] [simulator-udid]
# 요구: python3, iPhone 16 Pro / iOS 18.6 시뮬레이터.
#
# 원리: 촬영 모드 UI 테스트(TEST_RUNNER_RICHMARKDOWN_CAPTURE_DOCS=1)가 남긴 스크린샷 첨부를
# xcresult에서 추출하고, 첨부 이름(예: 14-mermaid-controls-preview)을 파일명으로 되돌려
# 원본 픽셀 크기 그대로 Docs/screenshots/에 넣는다. 상태 표시줄은 9:41·배터리 가득으로 고정한다.
# 시뮬레이터는 이 스크립트가 부팅했을 때만 종료한다(다른 작업이 쓰는 기기는 건드리지 않는다).
set -euo pipefail
cd "$(dirname "$0")/.."

target="all"
case "${1:-}" in
    all|code-blocks) target="$1"; shift ;;
esac
case "$target" in
    all) test_name="testCaptureReadmeScreenshots" ;;
    code-blocks) test_name="testCaptureCodeBlockScreenshots" ;;
esac

volume="/Volumes/990EVO-1TB"
diskutil info -plist "$volume" | python3 -c '
import plistlib, sys
info = plistlib.loads(sys.stdin.buffer.read())
expected = {"MountPoint": sys.argv[1], "VolumeUUID": "85D9ECCC-1754-48CD-856D-C41DC3D56220",
            "Internal": False, "WritableVolume": True}
if any(type(info.get(key)) is not type(value) or info.get(key) != value
       for key, value in expected.items()):
    sys.exit("외장 SSD 확인 실패: 빌드를 중단한다")
' "$volume"

root="$(pwd -P)"
key="$(basename "$root")-$(printf %s "$root" | shasum -a 256 | cut -c1-12)"
agent_build_dir="$volume/Developer/AgentBuilds/$key"
derived_data="$HOME/Library/Developer/Xcode/DerivedData"
test -L "$derived_data" && test -d "$derived_data" && test -w "$derived_data" \
    || { echo "기존 외장 DerivedData 연결을 사용할 수 없다: $derived_data"; exit 1; }
python3 - "$volume" "$agent_build_dir" "$agent_build_dir/tmp" "$derived_data" <<'PY'
import os, sys
for path in sys.argv[2:]:
    if not os.path.realpath(path).startswith(sys.argv[1] + os.sep):
        sys.exit("외장 볼륨 밖의 작업 경로: " + path)
PY
mkdir -p "$agent_build_dir/tmp"
work=$(mktemp -d "$agent_build_dir/readme-screenshots-$target.XXXXXX")
echo "작업 디렉터리: $work"

udid="${1:-$(xcrun simctl list devices "iOS 18.6" \
    | grep "iPhone 16 Pro (" | grep -v Max | grep -oE '[0-9A-F-]{36}' | head -1)}"
test -n "$udid" || { echo "iPhone 16 Pro (iOS 18.6) 시뮬레이터를 찾지 못했다"; exit 1; }

booted_here=0
runner=""
publishing=()
cleanup() {
    if [ -n "$runner" ]; then
        kill "$runner" 2>/dev/null || true
        wait "$runner" 2>/dev/null || true
    fi
    for path in ${publishing[@]+"${publishing[@]}"}; do
        rm -f "$path"
    done
    xcrun simctl status_bar "$udid" clear 2>/dev/null || true
    if [ "$booted_here" -eq 1 ]; then
        xcrun simctl shutdown "$udid" || true
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if xcrun simctl list devices | grep -F "($udid) (Shutdown)" > /dev/null; then
    xcrun simctl boot "$udid"
    booted_here=1
fi
xcrun simctl bootstatus "$udid" -b > /dev/null
xcrun simctl status_bar "$udid" override --time 9:41 --dataNetwork wifi --wifiMode active \
    --wifiBars 3 --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100

# 같은 DerivedData를 쓰는 이 데모 프로젝트의 빌드만 막는다. 다른 프로젝트 빌드는 출력 경로가 다르다.
check_xcodebuild() {
    local status=0
    pgrep -fl "xcodebuild.*RichMarkdownDemo.xcodeproj" || status=$?
    echo "pgrep exit=$status"
    test "$status" -eq 1 \
        || { echo "RichMarkdownDemo Xcode 빌드가 이미 실행 중이거나 프로세스 확인에 실패했다"; return 1; }
}

echo "build-for-testing…"
check_xcodebuild
build_log="$agent_build_dir/readme-screenshots-build.log"
TMPDIR="$agent_build_dir/tmp/" xcodebuild build-for-testing \
    -project Examples/RichMarkdownDemo/RichMarkdownDemo.xcodeproj \
    -scheme RichMarkdownDemo \
    -destination "platform=iOS Simulator,id=$udid" \
    > "$build_log" 2>&1 \
    || { echo "build-for-testing 실패 — 로그: $build_log"; exit 1; }

echo "$test_name…"
check_xcodebuild
log="$agent_build_dir/readme-screenshots-$target.log"
TEST_RUNNER_RICHMARKDOWN_CAPTURE_DOCS=1 TMPDIR="$agent_build_dir/tmp/" \
    xcodebuild test-without-building \
    -project Examples/RichMarkdownDemo/RichMarkdownDemo.xcodeproj \
    -scheme RichMarkdownDemo \
    -destination "platform=iOS Simulator,id=$udid" \
    -parallel-testing-enabled NO \
    -resultBundlePath "$work/capture.xcresult" \
    -only-testing:"RichMarkdownDemoUITests/DocumentationScreenshotTests/$test_name" \
    > "$log" 2>&1 &
runner=$!
status=0
wait "$runner" || status=$?
runner=""
test "$status" -eq 0 || { echo "$test_name 실패 — 로그: $log"; exit 1; }

frames="$work/attachments"
export_log="$agent_build_dir/readme-screenshots-export.log"
xcrun xcresulttool export attachments --path "$work/capture.xcresult" \
    --output-path "$frames" > "$export_log" 2>&1 \
    || { echo "스크린샷 첨부 추출 실패 — 로그: $export_log"; exit 1; }

# 첨부 이름 앞의 "NN-이름"만 파일명으로 쓴다. 같은 이름이 두 번 나오거나 해상도가 섞이면 멈춘다.
python3 - "$frames" "$work/staged" <<'PY'
import json, re, shutil, struct, sys
from pathlib import Path
folder, staged = Path(sys.argv[1]), Path(sys.argv[2])
staged.mkdir()
with (folder / "manifest.json").open() as file:
    manifest = json.load(file)
dimensions = None
for test in manifest:
    for attachment in test["attachments"]:
        match = re.match(r"(\d{2}-[a-z0-9-]+?)(?:_\d+)?(?:_[0-9A-F-]{36})?\.png$",
                         attachment["suggestedHumanReadableName"])
        if not match:
            continue
        name = attachment["exportedFileName"]
        if Path(name).name != name:
            sys.exit("첨부 파일 경로가 폴더를 벗어난다")
        with (folder / name).open("rb") as file:
            header = file.read(24)
        if len(header) != 24 or header[:8] != b"\x89PNG\r\n\x1a\n":
            sys.exit("PNG 파일 형식 오류: " + name)
        size = struct.unpack(">II", header[16:24])
        if min(size) < 1000 or (dimensions is not None and size != dimensions):
            sys.exit("정지컷은 동일한 원본 고해상도여야 한다: " + name)
        dimensions = size
        target = staged / (match.group(1) + ".png")
        if target.exists():
            sys.exit("같은 이름의 정지컷이 두 번 찍혔다: " + target.name)
        shutil.copyfile(folder / name, target)
if dimensions is None:
    sys.exit("NN-이름 형식의 PNG 첨부가 없다")
for path in sorted(staged.iterdir()):
    print(f"{path.name} {dimensions[0]}x{dimensions[1]}")
PY

# 테스트와 첨부 검증이 모두 성공한 뒤에 README 자산을 교체한다.
names=()
for path in "$work/staged"/*.png; do
    names+=("$(basename "$path")")
done
for name in "${names[@]}"; do
    publishing+=("$(mktemp "Docs/screenshots/.$name.XXXXXX")")
    cp "$work/staged/$name" "${publishing[${#publishing[@]} - 1]}"
done
chmod 644 "${publishing[@]}"
for index in "${!names[@]}"; do
    mv -f "${publishing[$index]}" "Docs/screenshots/${names[$index]}"
done
publishing=()
for name in "${names[@]}"; do
    echo "saved Docs/screenshots/$name ($(du -h "Docs/screenshots/$name" | cut -f1))"
done
echo "첨부 원본: $work"
