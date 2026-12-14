#!/bin/bash
# 친구 배포용 파일을 release/ 에 만든다 (개인 데이터 없이)
#   release/Haru-mac.zip   맥 앱 (Apple Silicon)
#   release/Haru-iOS.ipa   서명 안 한 아이폰 앱 → Sideloadly/AltStore 로 각자 서명해서 설치
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
mkdir -p release

# 맥
./build.sh >/dev/null
rm -f release/Haru-mac.zip
ditto -c -k --keepParent Haru.app release/Haru-mac.zip
echo "✅ release/Haru-mac.zip"

# 아이폰: iOS 폴더를 복사하되 Data(개인 데이터)는 비운 채로 빌드
rm -rf iOS-release
rsync -a --exclude build --exclude build-sim --exclude MusicGlassIOS.xcodeproj --exclude 'Data/*' iOS/ iOS-release/
mkdir -p iOS-release/Data && touch iOS-release/Data/.keep
cd iOS-release
xcodegen generate >/dev/null
xcodebuild -project MusicGlassIOS.xcodeproj -scheme MusicGlass -destination 'generic/platform=iOS' \
  -configuration Release -derivedDataPath build CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build >/dev/null
APP="build/Build/Products/Release-iphoneos/MusicGlass.app"
# 혹시라도 개인 데이터가 들어갔으면 멈춘다
if [ -n "$(ls -A "$APP/Data" 2>/dev/null | grep -v '^\.keep$')" ]; then echo "❌ 앱 안에 Data 파일이 있어요. 중단"; exit 1; fi
rm -rf Payload && mkdir Payload && cp -R "$APP" Payload/
rm -f "$ROOT/release/Haru-iOS.ipa"
zip -qry "$ROOT/release/Haru-iOS.ipa" Payload
cd "$ROOT" && rm -rf iOS-release
echo "✅ release/Haru-iOS.ipa"
