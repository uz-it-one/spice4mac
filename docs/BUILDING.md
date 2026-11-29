# 빌드 및 릴리스

Apple Silicon, macOS 26 이상, macOS 26 SDK 이상이 포함된 Xcode, Python 3.12 이상과 Homebrew가 필요합니다. 개발 의존성은 `Brewfile`, SPICE 소스와 패치의 고정 버전은 `Dependencies/native-lock.json`에서 확인할 수 있습니다.

```sh
brew bundle --file Brewfile
python3 Build/build-dependencies.py --server
./Build/build-app.sh
./Build/test.sh
python3 Build/archive-app.py
python3 Build/archive-sources.py
```

앱은 `dist/Spice4Mac.app`, CLI는 `dist/spice4mac`에 생성됩니다. 빌드 도구·네이티브 소스는 `.build-native`에 설치됩니다. Homebrew 전이 의존성의 버전은 설치 환경에 따라 달라질 수 있습니다. 바이너리별 아키텍처·최소 OS·소스 해시는 공개 경로 정보만 담은 `dist/native-audit.json`에 기록합니다. 번들에 포함된 라이브러리가 지원 최소 버전(macOS 26.0)보다 새 OS를 요구하면 패키징이 실패합니다. 의도적으로 최소 버전을 올릴 때만 `SPICE4MAC_ALLOW_MINIMUM_OS=27.0`처럼 지정하십시오.

## 앱 구조와 프로토콜 엔진

SPICE 서버 데이터는 앱 프로세스가 아니라 샌드박스 XPC 서비스에서 해석합니다.

```
Spice4Mac.app/Contents/
  MacOS/Spice4MacApp                 UI, Metal 표시, Keychain·프로필, 클립보드 (SPICE 라이브러리 미링크)
  Resources/ca-bundle.pem            CA를 지정하지 않은 TLS 연결에 쓰는 루트 인증서
  XPCServices/org.spice4mac.client.engine.xpc/
    MacOS/SpiceEngineService         bridge.c + spice-client-glib, 세션 하나당 프로세스 하나
    Frameworks/*.dylib               spice-client-glib, GLib, OpenSSL, libjpeg, Opus, Pixman 등
```

- 엔진은 App Sandbox와 `com.apple.security.network.client`만 가집니다(`Build/SpiceEngine.entitlements`). 사용자 파일, Keychain, 클립보드, 장치에 접근할 수 없습니다.
- 앱은 CA 파일을 직접 읽어 PEM으로 전달하고, 엔진이 보내는 모든 값을 다시 검증합니다(`Sources/EngineIPC`).
- 화면은 엔진과 공유하는 IOSurface 3개로 전달합니다. 엔진은 앱이 반납한 surface에만 쓰고, 앱은 복사 없이 Metal 텍스처로 그립니다.
- 엔진은 세션이 끝나거나 연결이 끊기면 종료합니다. 엔진이 비정상 종료되면 앱은 연결 실패로 표시합니다.
- App Sandbox는 상위 앱의 `Contents/Frameworks`에서 라이브러리를 읽지 못하게 하므로, dylib은 엔진 번들 안에 둡니다. `Build/verify-app.py`는 엔타이틀먼트 구성과 앱 실행 파일이 SPICE 스택을 링크하지 않는지를 검사합니다.
- XPC 서비스는 앱 번들 안에서만 실행됩니다. `swift run Spice4MacApp`처럼 번들 없이 실행하면 연결 시 엔진을 찾지 못해 실패하므로, `./Build/build-app.sh`로 만든 `dist/Spice4Mac.app`을 사용하십시오.

GUI와 Metal 시험에는 로그인된 그래픽 세션이 필요합니다. 일반 CI의 필수 검사와 구분합니다.

```sh
python3 Tests/Integration/run-gui.py
python3 Tests/Integration/run-engine.py   # 세션 중 엔진 강제 종료 → 실패 보고·종료 확인
SPICE_FIXTURE_WIDTH=3840 SPICE_FIXTURE_HEIGHT=2160 python3 Tests/Integration/run-display.py
```

## 태그 기반 릴리스

1. `VERSION`을 새 버전으로 변경하고 `python3 Build/version.py`를 실행합니다.
2. 변경 사항을 커밋하고 push합니다.
3. 해당 커밋에 `0.1.0` 또는 `v0.1.0` 형태의 태그를 push합니다.

```sh
git tag -a 0.1.0 -m 'Spice4Mac 0.1.0'
git push origin 0.1.0
```

`Release` workflow는 **태그 이벤트의 커밋 SHA를 checkout**하고, 태그와 VERSION 일치 여부를 검사합니다. arm64 macOS runner에서 의존성·앱을 빌드하고 Swift/upstream/SPICE 통합 시험을 실행한 후 앱·CLI ZIP, 의존성 소스, SHA-256, native audit를 GitHub Release에 게시합니다. 태그를 붙인 커밋의 코드를 빌드하며 main의 최신 코드를 대신 사용하지 않습니다.

모든 pull request에서는 `CI` workflow가 의존성·앱 빌드와 시험 타깃 컴파일만 검사합니다. 시험 실행, 태그 생성, 릴리스 게시, 릴리스 자산 업로드는 하지 않으며 실패 시에만 빌드 로그를 7일간 보관합니다.

수동 `workflow_dispatch`는 릴리스 전 빌드 검증용이며 **릴리스를 게시하지 않습니다**. 일반 branch push에는 실행하지 않습니다. 실패한 빌드는 릴리스를 공개하지 않고 로그를 Actions artifact에 남깁니다. 배포에는 job 범위의 `contents: write` 권한과 기본 GITHUB_TOKEN만 사용하며 별도 토큰이 필요하지 않습니다.

현재 릴리스는 ad-hoc 서명이며 Developer ID 서명·공증은 수행하지 않습니다. 모든 Mach-O는 hardened runtime으로 서명하고, 앱·CLI·엔진에는 Enhanced Security 엔타이틀먼트(hardened heap, 읽기 전용 dyld 상태, 플랫폼 제한)를 적용합니다(`Build/Spice4Mac.entitlements`, `Build/SpiceEngine.entitlements`). ad-hoc 서명 dylib에는 Team ID가 없어 엔진에서만 라이브러리 검증을 끕니다. Developer ID로 서명하게 되면 이 예외를 제거하십시오. 포인터 인증(arm64e)은 Homebrew 의존성이 arm64로만 제공되어 적용하지 않습니다.

네이티브 의존성과 브릿지는 `-ftrivial-auto-var-init=zero -fstack-protector-strong`으로 빌드합니다. macOS SDK의 `_FORTIFY_SOURCE`는 레벨 2까지이며 Apple clang이 최적화 빌드에서 기본으로 켭니다. 의존성 소스는 함께 배포하며, 기존 공개 릴리스 자산을 재실행으로 덮어쓰지 않습니다.

## 의존성 업데이트 자동화

| 대상 | 방식 |
| --- | --- |
| GitHub Actions(SHA 고정), Python 빌드 도구(`Build/requirements-build.txt`, 해시 고정) | Dependabot (`.github/dependabot.yml`) |
| 네이티브 소스 tarball·git 커밋 (`Dependencies/native-lock.json`) | `Dependency updates` workflow, 매주 월요일 |
| Homebrew 라이브러리 버전 (`system_pkg_config_baseline`) | 같은 workflow가 기준값과 실제 버전을 비교 |
| 출시된 구성 요소의 신규 CVE | 같은 workflow가 NVD에서 조회해 triage 이슈 생성 |

`Dependency updates` workflow는 `Build/update-dependencies.py --apply`로 같은 계열(`update.track`) 안의 새 버전과 upstream HEAD 커밋을 반영하고, 앱 빌드·전체 시험·ZIP 검증을 직접 실행한 뒤 `deps/native-updates` 브랜치의 pull request 하나를 열거나 갱신합니다. GITHUB_TOKEN으로 만든 pull request에서는 `CI`가 실행되지 않으므로 검증 결과를 본문에 기록하며, 자동 병합은 하지 않습니다. `Patches/`가 새 spice-gtk 커밋에 적용되지 않으면 그 커밋은 반영하지 않고 이슈를 엽니다. 저장소 설정의 **Actions → General → Allow GitHub Actions to create and approve pull requests**를 켜야 하며, `NVD_API_KEY` secret은 선택 사항입니다.

로컬에서는 다음처럼 확인합니다.

```sh
python3 Build/update-dependencies.py --check
python3 Build/update-dependencies.py --baseline
python3 Build/check-advisories.py --days 30
```

`build-dependencies.py`는 Homebrew 버전이 기준값과 다르면 경고만 출력합니다. `SPICE4MAC_STRICT_BASELINE=1`이면 빌드를 중단합니다.

## 새니타이저와 퍼징

| workflow | 주기 | 내용 |
| --- | --- | --- |
| `Sanitizers` | 매일 | spice-gtk(ASan+UBSan)와 fixture용 spice-server(ASan)를 계측 빌드한 뒤 브릿지 단위 검사와 TLS·ticket·100회 재연결 통합 시험 실행 |
| `Fuzz` | 매주 | QUIC 디코더와 서버 메시지 demarshaller를 libFuzzer(ASan+UBSan)로 대상마다 15분 실행, corpus는 Actions cache에 보관. LZ 대상은 로컬에서 `./Build/fuzz.sh lz`로 실행 |

관련 파일을 바꾼 pull request에서도 실행합니다. `Sanitizers`는 전체를, `Fuzz`는 대상마다 2분을, `Dependency updates`는 바꾸지 않고 확인만 합니다.

로컬 실행:

```sh
python3 Build/build-dependencies.py --server --sanitize && ./Build/test-sanitized.sh
python3 Build/build-dependencies.py --server          # 패키징 전 release 빌드로 복원
brew install llvm && FUZZ_SECONDS=120 ./Build/fuzz.sh  # 또는 ./Build/fuzz.sh lz
```

퍼저가 찾은 문제의 재현 입력은 `Artifacts/fuzz/<대상>/`에 남습니다. 고친 문제의 재현 입력은 `Tests/Fuzz/regressions/<대상>-*`에 두면 `fuzz.sh`가 매번 먼저 재실행합니다. 퍼저에서는 spice-common의 `spice_error`·`spice_assert` 실패를 입력 거부로 처리합니다. 실제 앱에서는 엔진 프로세스가 중단되고 세션이 실패로 끝납니다.
