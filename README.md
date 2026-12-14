# Haru

**🇰🇷 한국어** (지금 보는 문서) · 👉 [Click here for English](README.en.md)

유튜브 음원으로 듣는 개인용 음악 앱이에요 (맥 + 아이폰·아이패드). 친구들끼리 써 보려고 만든 테스트 버전이고요.
**개인적으로만 써 주세요.** 유튜브 영상·음원을 내려받는 건 유튜브 이용약관에서 허용하지 않아요.

## 이런 걸 할 수 있어요
- 스포티파이 보관함을 가져와서 유튜브 음원으로 재생하고, 뮤직비디오로도 볼 수 있어요
- 실시간 가사와 번역
- 유튜브 탭: 내 계정의 추천·시청 기록·좋아요·재생목록, 쇼츠, 작은 창(PiP), 앰비언트 조명
- 영상은 가장 높은 화질로 재생되고, 쇼츠에서는 화질을 직접 고를 수도 있어요
- 노래·영상을 저장해서 인터넷 없이 듣기
- 맥: 터치바에서 가사·파형·볼륨 조절, 라이트/다크 모드 자동 전환
- 아이폰: 잠금화면에서 영상 썸네일·재생 위치 조절, 홈으로 나가도 작은 창과 백그라운드 재생 유지

## 맥에 설치하기
1. [Releases](https://github.com/christiannomad/MusicGlass/releases)에서 `Haru-mac.zip`을 받아 압축을 풀고 **응용 프로그램** 폴더로 옮겨 주세요.
   (Apple Silicon 맥, macOS 26 이상)
2. 처음 열 때 "확인되지 않은 개발자" 경고가 뜨면
   **시스템 설정 › 개인정보 보호 및 보안**을 열고 맨 아래의 **"그래도 열기"**를 누르세요.
   터미널에서 이렇게 해도 돼요:
   ```bash
   xattr -dr com.apple.quarantine /Applications/Haru.app
   ```
3. 필요한 프로그램을 설치해 주세요 ([Homebrew](https://brew.sh)가 필요해요):
   ```bash
   brew install yt-dlp ffmpeg deno
   ```

### 내 유튜브 계정 연결하기 (맥)
평소 쓰는 브라우저(Chrome, Safari, 웨일, Edge, Brave, Firefox 등)에서 youtube.com에 로그인해 둔 다음,
앱의 YouTube 화면에서 그 브라우저를 고르면 끝이에요.
- 앱은 그 브라우저의 로그인 쿠키를 **이 맥 안에서만** 읽고, 어디에도 보내지 않아요.
- 크롬 계열 브라우저는 처음에 키체인 창이 뜨는데, **항상 허용**을 눌러 주세요.
- Safari는 **시스템 설정 › 개인정보 보호 및 보안 › 전체 디스크 접근 권한**에서 Haru를 켜야 해요.

### 스포티파이 연결하기 (선택)
앱의 Spotify 화면에 나오는 안내대로 [스포티파이 개발자 대시보드](https://developer.spotify.com/dashboard)에서
앱을 하나 만들고, Client ID를 붙여 넣으세요. (스포티파이 정책상 Premium 계정이 필요해요.)

## 아이폰에 설치하기
`Haru-iOS.ipa`는 서명이 안 된 파일이라, 각자 자기 Apple ID로 서명해서 설치해야 해요.
1. 컴퓨터에 [Sideloadly](https://sideloadly.io)를 설치하세요 (윈도우·맥 모두 가능해요).
2. 아이폰을 케이블로 연결하고, Sideloadly에 ipa 파일을 끌어다 놓은 뒤 Apple ID를 입력하고 Start를 누르세요.
3. 아이폰에서 **설정 › 개인정보 보호 및 보안 › 개발자 모드**를 켜세요 (다시 시작돼요).
4. **설정 › 일반 › VPN 및 기기 관리**에서 내 Apple ID로 된 앱을 **신뢰**하세요.
5. 무료 Apple ID는 **7일마다** 같은 방법으로 다시 설치해야 해요. 데이터는 그대로 남아요.

## 버그 제보 · 의견
[Issues](https://github.com/christiannomad/MusicGlass/issues)에서 **New issue**를 누르고 "버그 제보" 또는 "의견 · 기능 요청"을 골라 써 주세요.
스크린샷을 같이 주시면 큰 도움이 돼요.

## 직접 빌드하기 (개발자용)
```bash
./build.sh                 # 맥 앱 → ./Haru.app
cd iOS && xcodegen generate && open MusicGlassIOS.xcodeproj   # 아이폰 (Signing에서 내 Team 선택)
./scripts/release.sh       # 배포용 파일 → release/
```
