#!/bin/zsh
# 사용법
#   ./build.sh           빌드만 (build/CpuRamBar.app)
#   ./build.sh test      계산 검사
#   ./build.sh install   빌드 → /Applications 에 설치 → 실행(이미 떠 있으면 재시작)
#
# 앱은 open 으로만 켤 것: 실행 파일을 터미널에서 직접 띄우면 macOS 26 제어 센터가 상단바 항목을
# 터미널 앱 소유로 기록해 숨길 수 있다.
set -euo pipefail
cd "${0:A:h}"

APP=build/CpuRamBar.app
TARGET=arm64-apple-macos13.0

build() {
  rm -rf "$APP"
  mkdir -p "$APP/Contents/MacOS"
  swiftc -O -parse-as-library -target "$TARGET" Sources/*.swift -o "$APP/Contents/MacOS/CpuRamBar"
  cp Info.plist "$APP/Contents/Info.plist"
  codesign --force --sign - "$APP" 2>/dev/null
  echo "빌드 완료: $APP"
}

case "${1:-build}" in
  build)
    build
    ;;
  test)
    mkdir -p build
    swiftc -target "$TARGET" Sources/Stats.swift Tests/main.swift -o build/tests
    ./build/tests
    ;;
  install)
    build
    pkill -x CpuRamBar 2>/dev/null && sleep 1 || true
    rm -rf /Applications/CpuRamBar.app
    cp -R "$APP" /Applications/
    open /Applications/CpuRamBar.app
    echo "설치·실행: /Applications/CpuRamBar.app"
    ;;
  *)
    echo "알 수 없는 명령: $1 (build | test | install)"
    exit 1
    ;;
esac
