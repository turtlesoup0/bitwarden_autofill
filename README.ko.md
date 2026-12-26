# BW Autofill

macOS 네이티브 Bitwarden 자동 입력 도구.
1Password의 `Cmd+\` Quick Access 경험을 Bitwarden에서 구현합니다.

*English: [README.md](README.md)*

## 사전 요구사항

- macOS 13 (Ventura) 이상
- Bitwarden CLI (`bw`)

```bash
brew install bitwarden-cli
```

## 설치

### 빌드 스크립트 (권장)

```bash
git clone https://github.com/turtlesoup0/bitwarden_autofill.git
cd bitwarden_autofill
./scripts/build.sh
```

빌드 완료 후 `dist/BW Autofill.app`이 생성됩니다.

```bash
# ~/Applications에 설치 (admin 비밀번호 불필요)
mkdir -p ~/Applications
cp -r "dist/BW Autofill.app" ~/Applications/
```

`~/Applications` 설치를 권장합니다. 앱 내 **업데이트 실행…** 메뉴가 sudo 없이 번들을 교체할 수 있기 때문입니다. `/Applications`도 동작하지만 업데이트 시 관리자 권한이 필요합니다.

### 직접 빌드

```bash
swift build -c release
# 바이너리: .build/release/BWAutofill
```

### 테스트

```bash
./scripts/test.sh
```

Swift Testing을 사용하므로 Xcode가 없어도 됩니다. Command Line Tools만 있는 환경에서는 그냥 `swift test`를 실행하면 `plugin for module 'TestingMacros' not found`로 실패할 수 있어, 스크립트가 플러그인을 직접 지정합니다. 테스트는 가짜 백엔드로 동작하므로 실제 Keychain이나 `bw`를 건드리지 않습니다.

## 사용 방법

### 최초 설정

1. **터미널에서 로그인** (2FA·대화형 프롬프트 이슈를 피하기 위해 로그인은 앱이 아닌 CLI로 수행). 로그아웃된 상태에서 `Cmd+\`를 누르면 뜨는 안내 창의 **터미널에서 로그인**으로도 할 수 있음
   ```bash
   bw login
   ```
2. 앱 실행 → 메뉴바에 열쇠 아이콘 표시
3. 메뉴 → **Vault 잠금해제** (`⌘U`) → 마스터 비밀번호 입력
   - 이후 세션 토큰은 Keychain에 암호화 저장되어 **`Cmd+\` 누를 때 자동 복원**

### 평상시 사용

1. 로그인이 필요한 앱/브라우저에서 `Cmd+\` 입력
2. 항목을 고르고 `⌥Enter` → ID가 복사되고 패널이 닫힘 → 붙여넣기
3. 다시 `Cmd+\` → 방금 쓴 항목이 선택되어 있음 → `Enter` → 비밀번호 복사 → 붙여넣기

같은 앱(브라우저는 같은 사이트)에서 2분 안에 다시 열 때만 직전 항목을 선택합니다. 항목을 펼쳐 마우스로 복사할 수도 있으며, 이때는 패널이 닫히지 않습니다.

### 검색 패널 단축키

| 키 | 동작 |
|----|------|
| ↑ ↓ | 항목 이동 |
| Enter | 비밀번호 복사 후 닫기 |
| ⌥Enter | ID 복사 후 닫기 |
| ⇧Enter | 2단계 인증 코드 복사 후 닫기 (Bitwarden에 인증 키를 저장한 항목, 프리미엄 필요) |
| → / ← | 항목 펼치기 / 접기 (→는 커서가 검색어 끝에 있을 때) |
| Cmd+R | 새로고침 (Bitwarden 동기화) |
| ESC | 닫기 |

### 앱 컨텍스트 자동 감지

Slack에서 `Cmd+\`를 누르면 자동으로 "slack" 검색어로 필터링됩니다. 일치하는 항목이 없으면 검색어를 비우고 전체 목록을 표시합니다.
지원 앱: Slack, Spotify, Figma, Linear, Notion, GitHub, Teams, Discord, Zoom 등.

### 브라우저의 현재 사이트

Safari, Chrome, Aside, Edge, Brave에서 열면 현재 탭의 사이트와 일치하는 항목을 맨 위에 선택합니다. 같은 호스트가 먼저이고, 상위·하위 도메인(`naver.com` ↔ `nid.naver.com`), 상위 도메인만 같은 항목(`accounts.google.com` ↔ `mail.google.com`) 순입니다. `co.kr`, `github.io`처럼 여럿이 나눠 쓰는 공용 도메인만 같으면 다른 사이트로 봅니다. 공용 도메인은 `BrowserSite.swift`의 짧은 목록으로 판별합니다.

처음 사용할 때 브라우저마다 macOS가 자동화 권한을 묻습니다. 거부해도 나머지 기능은 그대로 쓸 수 있고, 나중에 시스템 설정 → 개인정보 보호 및 보안 → 자동화에서 바꿀 수 있습니다.

### 검색 결과 랭킹

검색어를 공백으로 나눠 모든 단어가 이름·username·도메인 중 어디든 있으면 일치합니다. 주소는 도메인만 검색하며 경로와 포트는 검색하지 않습니다. 매칭 품질 점수에 따라 정렬됩니다:

| 매칭 유형 | 점수 |
|---|---|
| 이름 정확 일치 | 1000 |
| 이름 접두사 일치 | 500 |
| 도메인 일치 (`git` → `git.example.com`) | 400 |
| 이름 부분 일치 | 300 |
| username에 포함, 또는 도메인 중간·공용 도메인 부분만 일치 | 100 |

단어가 여럿이면 단어별 점수를 더합니다. 검색어 전체를 이름과 비교한 점수에 단어 수를 곱한 값이 더 크면 그 값을 씁니다.

동점 시 원본 순서 유지 (Swift stable sort).

### 오류 표시

검색 패널에 연결/파싱 문제를 구분해 표시합니다:

- **Vault 연결 안 됨 — 잠금 해제 필요**: `bw serve` 미기동
- **bw serve 응답 없음**: 서버는 떠 있으나 통신 실패
- **응답 해석 실패**: JSON 파싱 오류

모든 오류는 `⌘R`로 재시도 가능합니다.

잠금 해제에 실패하면 비밀번호 불일치, 서버 연결 실패, 시간 초과(30초)를 구분해 안내합니다.

### 오프라인 사용

패널은 가지고 있는 목록을 먼저 표시하고 동기화는 뒤에서 진행합니다. 동기화에 실패하면 하단에 **동기화 실패 — 이전 데이터를 표시합니다**가 나타나며, 목록은 그대로 쓸 수 있습니다.

단, 계정에 따라 `bw unlock`이 비밀번호 확인 뒤 서버 동기화를 요구할 수 있습니다. 이 경우 오프라인에서는 비밀번호가 맞아도 잠금 해제가 되지 않습니다.

### 자동 잠금

화면이 잠기거나 Mac이 잠자기에 들어가면 Vault를 잠그고, 다음에 쓸 때 마스터 비밀번호를 다시 묻습니다. 메뉴바 → **화면 잠금·잠자기 때 자동 잠금**에서 끌 수 있습니다 (기본값: 켜짐).

### 문제 진단

오류는 macOS 통합 로그에 남습니다. 비밀번호, 토큰, 항목 내용, 방문 주소는 기록하지 않습니다.

```bash
log show --last 1d --predicate 'subsystem == "com.bwautofill.app"'
```

### 로그인 시 자동 시작

메뉴바 → **로그인 시 자동 시작**으로 켜고 끕니다. 메뉴에 `-` 표시가 있으면 시스템 설정 → 일반 → 로그인 항목에서 허용해야 합니다.

### 핫키 등록 실패

다른 앱이 `⌘\`를 이미 점유한 경우, 메뉴바 아이콘이 `🔑̶`(key.slash)로 바뀌고 메뉴에 경고가 표시됩니다.

### 앱 내 업데이트 실행

메뉴바 → **업데이트 실행…** 클릭 시 Terminal 세션이 열리며 아래를 자동 수행합니다:

1. 선택한 소스 저장소에서 `git pull --ff-only`
2. `./scripts/build.sh`
3. 실행 중인 앱 종료 대기
4. **현재 실행 중이던 위치**의 `.app` 번들 교체 (실패하면 기존 앱 유지, 이전 버전은 같은 폴더의 `.BW Autofill.previous`에 하나 보관)
5. 새 앱 실행

첫 사용 시 로컬 `bitwarden_autofill` 저장소 폴더를 한 번 선택하면 UserDefaults에 경로가 기억됩니다. 앱이 로컬 빌드이므로 코드서명/공증 절차가 없고 Gatekeeper 대상이 아닙니다.

## 권한 설정

필수 권한은 없습니다. 브라우저의 현재 사이트를 인식하려면 **자동화** 권한이 필요하며 선택 사항입니다. 전역 단축키는 Carbon `RegisterEventHotKey`를 사용하고 앱은 클립보드 복사만 하므로 **손쉬운 사용** 권한이 필요하지 않습니다.

이전 버전에서 손쉬운 사용 권한을 허용했다면 **시스템 설정 → 개인 정보 보호 및 보안 → 손쉬운 사용**에서 제거해도 됩니다.

## 보안

- 비밀번호를 프로세스 인자로 노출하지 않음 (`BW_PASSWORD` 환경변수로 전달 — `ps` 명령어에 보이지 않음)
- `bw serve`는 `127.0.0.1`에만 바인딩 (외부 접근 차단)
- 세션 토큰은 macOS Keychain에 암호화 저장 (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`)
- 비밀번호 클립보드 복사 시 `org.nspasteboard.ConcealedType` 적용 (클립보드 히스토리 제외)
- 클립보드 10초 후 자동 클리어
- 화면 잠금·잠자기 때 `bw serve` 종료, 저장된 세션 토큰 삭제, 클립보드 클리어
- 잠금 해제 중에는 이 Mac에서 실행되는 다른 프로그램도 `127.0.0.1:8087`에 접근할 수 있음 (`bw serve`에 인증이 없음)
- **앱 종료 시에도 클립보드에 우리가 복사한 내용이 남아 있으면 즉시 클리어** (`changeCount` 매칭)
- 환경변수 최소화 (`PATH` / `HOME` / `BW_SESSION` / 필요 시 `BW_PASSWORD`만 전달)

## 동작 원리

```
            Cmd+\
              │
      HotkeyManager (Carbon)
              │
         AppDelegate
              │
   ┌──────────┼──────────┐
   ▼          ▼          ▼
BitwardenAPI SearchPanel AppContext
(bw serve    (NSPanel    Detector
 REST API)   + SwiftUI)
              │
              ▼ (항목 선택)
         클립보드 복사
    (Concealed + 10s 자동삭제
     + 앱 종료 시 즉시 클리어)
```

### 동시성 모델

- `BitwardenAPI`는 `actor` — 내부 상태(`serveProcess`, `cachedItems`, `sessionToken`) 직렬화
- 모든 HTTP 호출은 `URLSession.data(for:)` async API 사용 (actor 스레드 블로킹 없음)
- CLI 프로세스는 `DispatchGroup` + `withCheckedContinuation`으로 대기하고 30초가 지나면 종료
- 앱 종료는 `applicationShouldTerminate` + `.terminateLater` 패턴 (UI 프리즈 방지)

## 프로젝트 구조

```
bitwarden_autofill/
├── Package.swift
├── Info.plist
├── scripts/build.sh          # .app 번들 빌드 스크립트
├── scripts/replace_app.sh    # 앱 번들을 안전하게 교체
├── scripts/test.sh           # 테스트 실행 (Xcode 불필요)
├── Tests/BWAutofillTests/    # Swift Testing 단위 테스트
└── Sources/BWAutofill/
    ├── App.swift              # SwiftUI 앱 진입점
    ├── AppDelegate.swift      # 메뉴바 + 이벤트 오케스트레이션
    ├── HotkeyManager.swift    # Cmd+\ 글로벌 단축키 (Carbon)
    ├── BitwardenAPI.swift     # bw serve REST API 클라이언트 (actor)
    ├── BitwardenBackend.swift # bw 프로세스 실행 · HTTP 호출 (테스트에서 대체)
    ├── BitwardenModels.swift  # 항목 모델 · 상태 · 오류
    ├── AppContextDetector.swift # 앱별 초기 검색어
    ├── AutoLockMonitor.swift  # 화면 잠금 · 잠자기 감지
    ├── BrowserSite.swift      # 브라우저의 현재 사이트 확인 · 주소 비교
    ├── Log.swift              # 비밀 정보를 뺀 오류 기록
    ├── SearchPanel.swift      # Floating 패널 + 컨트롤러 (NSPanel)
    ├── SearchViewModel.swift  # 검색 · 선택 · 복사 · 동기화 로직
    ├── SearchView.swift       # 검색 화면 (SwiftUI)
    ├── UpdateRunner.swift     # 앱 내 업데이트 (Terminal에서 scripts/update.sh 실행)
    └── SecurityManager.swift  # Keychain + 클립보드 보안
```

## 개발 메모

### 왜 로그인은 터미널에서 하나요?

`bw login`은 2FA 입력을 `inquirer.js` 대화형 프롬프트로 요구하는데, macOS 앱에서 이 프롬프트를 안정적으로 주입하기 어렵고 `ERR_USE_AFTER_CLOSE` 문제가 발생합니다. `bw unlock`은 `--passwordenv` 플래그로 비대화형 처리가 가능하므로 앱에서 처리합니다.

### 왜 `--passwordenv` 대신 stdin을 쓰지 않나요?

stdin 주입은 일부 `bw` 버전에서 파이프가 끊어지는 문제가 있어, 공식 지원되는 `BW_PASSWORD` 환경변수 방식이 더 안정적입니다.
