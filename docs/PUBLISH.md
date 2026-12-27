# Publishing

ZNTC monorepo 를 npm 에 올리는 **절차**. version / breaking 정책 (무엇이 어느 bump 인지, lockstep 이유 등) 은 [RELEASE_STRATEGY.md](./RELEASE_STRATEGY.md) 참조 — 이 문서는 **how**, 그쪽이 **what / why**.

## TL;DR — 한 번 release 하려면

```bash
# 0. 변경 사항과 changeset이 반영된 최신 main에서 시작한다 (§5).
git switch main && git pull --ff-only

# 1. 누적 changeset을 적용하고 버전과 CHANGELOG를 확인한다.
bun run changeset:version
git diff
# 릴리스에 해당하는 파일만 스테이징하고 커밋한다.
git add --interactive
git diff --cached
git commit -m "chore: release vX.Y.Z"
# 전체 테스트와 §8의 배포 전 검사를 통과한 커밋을 직접 푸시한다.
git push origin HEAD:main

# 2. 원격 main의 커밋을 확인한 뒤 태그를 푸시한다.
git fetch origin main &&
  test "$(git rev-parse HEAD)" = "$(git rev-parse FETCH_HEAD)" &&
  git tag vX.Y.Z && git push origin vX.Y.Z
```

`v*` 태그가 push 되면 `release.yml`이 9개 플랫폼 NAPI/CLI 빌드 → 실제 설치·실행 검증 → `release.ts --publish` → GitHub Release까지 자동 실행한다. 어느 플랫폼이든 검증이 실패하거나 생략되면 게시하지 않는다. 사람이 직접 `npm publish` 칠 일은 hotfix fallback (§7) 뿐.

> **첫 `0.1.0` publish** 는 changeset 없이 진행 — version 이 이미 `0.1.0` 이므로 §1 (`changeset:version`) 을 건너뛰고 바로 `git tag v0.1.0 && git push origin v0.1.0`. CHANGELOG.md 는 다음 patch 부터 changesets 가 자동 생성.

---

## 1. 검증 인프라 — pre-release-check

publish 안전을 위한 5 layer. `release.ts` 가 publish 전 자동 실행하고, CI 의 publish-smoke job 에서도 모두 돈다:

| Layer | 명령 | 검증 항목 |
|---|---|---|
| **Build** | `bun run build:publishable` | 모든 publishable 패키지 dist 생성 |
| **publish-smoke** | `bun run test:publish-smoke` | tarball layout / files / metadata / private dep leak / sensitive 파일 누수 |
| **publint** | `bun run test:publint` | npm 표준 모범 사례 (exports order / file extension 정합성 등) |
| **sherif** | `bun run test:sherif` | workspace metadata 일관성 (license / packageManager / types-in-deps) |
| **publishable-deps** | `bun run test:publishable-deps` | publishable 패키지가 private workspace 패키지에 런타임 의존하지 않는지 |
| **publish-install** | `bun run test:publish-install` | 실제 `npm install <tarball>` + dynamic ESM import |

한 번에:

```bash
bun run pre-release-check    # 위 전부 — 통과해야 publish 권장
```

### 자동 안전망: prepublishOnly

각 publishable `package.json` 에 등록되어 있어, 검증 안 한 채 `npm publish` / `bun publish` 를 직접 쳐도 npm/bun 이 자동으로 막는다:

```jsonc
"prepublishOnly": "bun run build && bunx publint --strict --level error ."
```

build + publint 통과 못 하면 publish 중단. **publish 명령을 명시 호출했을 때만** 실행 — `bun install` / `bun run dev` 등에는 영향 0.

platform sub-package (`@zntc/core-*`) 의 prepublishOnly 는 다름 — `node ../../scripts/check-platform-binary.mjs` 로 `zntc.node` 가 비어있지 않은 정상 binary 인지 검증. 빈 placeholder publish 차단.

---

## 2. GitHub Actions 자동 release (`.github/workflows/release.yml`)

**트리거**: `git push` 의 `v*` 태그 (`v0.1.0`, `v0.2.0-rc.1`, ...).

### Job 흐름

```
build-platform (9 platforms, NAPI + CLI를 같은 job에서 빌드)
  Linux x64 glibc 행에서 공용 ESM/CJS/dts와 검증 manifest도 생성
  │
  └──────── release-smoke (9 platforms)
               npm tarball 설치 + ESM/CJS API 실행
               CLI --help + TypeScript 변환 실행
               │
               ▼
          publish-npm (전체 smoke 성공 + 버전 태그에서만)
            NAPI / 공유 wrapper / 검증 결과 artifact 다운로드
            pre-release-check 후 검증한 배포 payload와 hash 비교
            release.ts --publish --yes --tag <dist-tag>
               │
               ▼
          github-release (전체 smoke + npm publish 성공 필요)
            검증한 CLI 9종 + NOTICE를 tar.gz로 첨부
            + auto-generated release notes
```

일반 CI는 대표 OS/ABI 4종을 검사하고, 이 릴리스 gate는 9종 모두를 실제 실행한다.
빌드와 설치 검증은 총 18개 job이며, wrapper는 Linux x64 glibc 빌드 안에서 준비한다.
wrapper 준비·업로드가 실패하면 Linux 빌드가 실패하므로 게시도 차단된다.
musl은 Alpine에서, Windows ia32는 Node 22/x86에서 검사한다. Windows arm64는
Zig native 빌드의 제약 때문에 x64에서 cross-build하고 ARM runner의 Node arm64로 실행한다.
`workflow_dispatch`와 관련 빌드 설정 변경 PR은 같은 빌드·검증만 실행하며 게시하지 않는다.

CI의 `release.ts`는 smoke 증거와 배포 payload의 일치를 첫 publish 전에 검증한다.
core는 이미 검증된 결과를 `--ignore-scripts`로 게시해 prepublish 단계에서 다시 바뀌지
않게 한다. 기존 `pre-release-check`와 publint, 다른 패키지의 publish hook은 유지한다.

### dist-tag 자동 감지

태그 이름에서 prerelease identifier 를 추출:

| 태그 | dist-tag |
|---|---|
| `v0.1.0` | `latest` |
| `v0.2.0-rc.1` | `rc` |
| `v0.2.0-beta.3` | `beta` |
| `v0.3.0-next.5` | `next` |

`release.ts --tag <name>` 으로 전달됨.

### 인증 — NPM_TOKEN → OIDC

- **현재**: `secrets.NPM_TOKEN` 으로 publish. workflow 는 `id-token: write` 권한도 이미 켜둠 (OIDC 준비).
- **향후**: npm 의 trusted publisher 에 이 repo + workflow 등록 → `NPM_TOKEN` secret 삭제 → OIDC 만으로 publish + `--provenance` 자동 부착. 사용자가 npm 페이지에서 빌드 출처 검증 가능.

### 부분 실패

`fail-fast: false` — 한 플랫폼이 실패해도 나머지 빌드·실행 결과를 수집한다. `publish-npm`은 전체 `build-platform`과 `release-smoke`의 성공을 요구하므로, 한 플랫폼이 깨지면 게시하지 않는다. 실패한 job만 `Re-run failed jobs`로 재실행할 수 있다.

---

## 3. End-to-end 절차 (자동 경로)

```bash
# ── ① 변경마다 changeset을 함께 커밋하고 검증 후 main에 직접 푸시한다 (§5). ──

# ── ② 최신 main에서 릴리스 버전을 준비한다. ──
git switch main && git pull --ff-only
bun run changeset:version
#   → 누적 .changeset/*.md 소비
#   → main 7개 패키지 package.json version 동시 bump (lockstep — fixed 그룹)
#   → 각 패키지 CHANGELOG.md 생성/갱신
#   → workspace internal deps 자동 sync
#   → bun install (--no-frozen-lockfile) 으로 lockfile 갱신
git status --short
git diff
# 릴리스 파일만 스테이징한 뒤 커밋한다.
git add --interactive
git diff --cached
git commit -m "chore: release vX.Y.Z"
# 전체 테스트와 §8의 배포 전 검사를 통과한 뒤 실행한다.
git push origin HEAD:main

# ── ③ 원격 main의 커밋을 확인한 뒤 태그를 푸시한다. ──
git fetch origin main &&
  test "$(git rev-parse HEAD)" = "$(git rev-parse FETCH_HEAD)" &&
  git tag vX.Y.Z && git push origin vX.Y.Z
#   → release.yml: build-platform(9, Linux 행에서 공용 wrapper도 준비) + release-smoke(9)
#                  + publish-npm + github-release
#   → npm 에 7개 main + 9개 platform sub-package 출시, GitHub Release 생성

# ── ④ 확인 ──
npm view @zntc/core version            # 새 version 떴는지
npm view @zntc/core dist-tags          # latest 가 새 version 가리키는지
gh release view vX.Y.Z                 # CLI tarball 9종 첨부됐는지
```

### Prerelease (RC) 경로

```bash
# version 을 prerelease 모드로 bump
bun run changeset pre enter rc          # .changeset/pre.json 생성
bun run changeset:version               # X.Y.Z-rc.0
# §3의 ②와 ③에 따라 RC 커밋을 검증하고 main에 직접 푸시한 뒤 원격 커밋을 확인한다.
git tag vX.Y.Z-rc.0 && git push origin vX.Y.Z-rc.0
#   → release.yml 이 dist-tag 'rc' 로 publish (latest 안 건드림)

# RC 검증 끝나면 stable 로
bun run changeset pre exit
bun run changeset:version               # X.Y.Z
# 같은 절차로 정식 버전 커밋을 검증하고 main에 직접 푸시한 뒤 원격 커밋을 확인한다.
git tag vX.Y.Z && git push origin vX.Y.Z
#   → 'latest' 로 publish
```

`rc.0` → `rc.1` 추가 changeset 으로 반복. 채널 정책은 [RELEASE_STRATEGY.md §5](./RELEASE_STRATEGY.md).

---

## 4. `scripts/release.ts` — publish 엔진

`release.yml` 이 내부적으로 호출하는 스크립트. 로컬 수동 publish (§7) 에도 동일하게 쓰임.

```bash
bun run release:dry-run     # = release.ts            (변경 없음)
bun run release:publish     # = release.ts --publish  (confirm 후 실제 publish)
```

동작:
1. `pre-release-check` 강제 실행 — 실패 시 중단
2. publishable 패키지 목록 + 각각의 npm registry 가용성 표시 (🟢 available / 🟡 taken / ⚪ unknown)
3. dry-run 이면 여기서 종료
4. publish 모드면 `'yes'` confirm (CI 는 `--yes` 로 우회)
5. platform sub-package 의 `zntc.node` 무결성 재검증 (defense-in-depth)
6. **토폴로지 순서**로 sequential `bun publish --access public [--tag <name>]`

### publish 순서 (`PUBLISH_ORDER`)

```
platform sub-package 9개 (@zntc/core-{linux,darwin,win32}-*)   ← main 의 optionalDependencies 가 reference, 먼저
  → @zntc/core
  → @zntc/web
  → @zntc/react-native
  → @zntc/vite-plugin
  → @zntc/rspack-loader
  → @zntc/wasm
  → @zntc/init
```

`@zntc/server` 는 `private: true` 라 자동 skip. 정확한 순서는 `scripts/release.ts` 의 `PUBLISH_ORDER` 가 single source of truth — changesets 의 bump 대상 / `release.yml` 매트릭스와 어긋나면 안 됨.

### idempotent

registry 에 이미 같은 version 이 있는 패키지는 자동 skip. publish 중간에 실패 후 재실행해도 안전 (§6).

---

## 5. Changesets — version bump + changelog

`@changesets/cli`. 변경 단위로 의도를 markdown 으로 기록 → release 시 일괄 version bump + CHANGELOG.md 자동 생성.

> 역할 분리: **changesets = version bump + changelog**, **release.ts = pre-release-check + sequential publish**. `changeset publish` 는 사용 안 함 (release.ts 가 가드가 더 많음).

### 변경 작업 중 — 변경 의도 기록

```bash
bun run changeset
#   → 변경된 패키지 선택 (space)  ※ lockstep 이라 1개만 골라도 fixed 그룹 7개 전부 bump
#   → bump 종류 (patch / minor / major)
#   → 변경 사유 입력 → .changeset/<random>.md 생성 → commit
```

breaking 이 있으면 changeset 본문에 `### Breaking` 섹션 + 마이그레이션 한 줄 필수 ([RELEASE_STRATEGY.md §6](./RELEASE_STRATEGY.md)).

### Release 시점 — version 적용

```bash
bun run changeset:version
#   → 각 패키지 package.json version bump (lockstep)
#   → CHANGELOG.md 생성/업데이트
#   → workspace internal deps 자동 sync (^X.Y.Z)
#   → bun install (--no-frozen-lockfile) — lockfile 갱신
#   → git diff 확인 후 커밋하고 전체 테스트를 통과하면 main에 직접 푸시
```

> `changeset:version` 은 lockfile 갱신 위해 `--no-frozen-lockfile`. **로컬 릴리스 준비 환경 전용** — CI 의 일반 install (`--frozen-lockfile`) 과 충돌하지 않음 (CI 는 이 script 호출 안 함).

### 빠른 확인

```bash
bun run changeset:status   # 누적 changeset — 어느 패키지가 어떤 bump 인지
```

### `.changeset/config.json`

- `access: "public"` — `@zntc/*` 와 unscoped `@zntc/vite-plugin` 모두 public publish
- `ignore: ["documents"]` — `documents` 는 publishable name 인데 publish 의도 없음. private 인 server / examples / tests 는 `private: true` 로 자동 skip
- `baseBranch: "main"`
- `fixed`: main 7개 (`@zntc/core` / `web` / `vite-plugin` / `rspack-loader` / `react-native` / `init` / `wasm`) 를 한 그룹으로 묶어 **lockstep version** 강제. 어느 패키지 changeset 이 와도 7개 전부 같은 version. 근거는 [RELEASE_STRATEGY.md §1](./RELEASE_STRATEGY.md)
- **changesets 가 못 건드리는 3곳** — root `package.json`, platform 바이너리 9개(`packages/core-*`), `@zntc/core` 의 `optionalDependencies` 안 `@zntc/core-*` 버전. 앞의 둘은 `workspaces` 밖이라(platform 패키지를 workspaces 에 넣으면 `bun publish` 의 workspace→version 변환 semantics 가 바뀐다) changesets 의 시야에 없고, 셋째는 그래서 internal-dep 갱신 대상이 아니다.

  `bun run changeset:version` 이 `scripts/sync-release-versions.ts` 를 자동으로 돌려 셋 다 맞춘다 (진실의 원천 = `packages/core` 의 version). 손으로 올릴 필요 없다.

  > 이 셋 중 하나라도 빠지면 **`0.1.3` core 가 `0.1.2` 네이티브 바이너리를 받는다** — `optionalDependencies` 가 옛 버전을 가리키기 때문. v0.1.2 / v0.1.3 까지는 수동으로 올렸다.

  CI(`Lint` 잡)의 `Audit release version lockstep` 과 `pre-release-check` 가 정합성을 검사한다 — 수동으로 버전을 변경해 생긴 불일치도 검사한다. 어긋나면 `bun run sync-versions` 로 복구.

- **publish 직후 `bun.lock` 자동 동기화** — `@zntc/core` 의 `optionalDependencies` 가 가리키는 platform 바이너리 9개는 `workspaces` 밖이라 bun 이 **npm 에서 해석**한다. 릴리스 시점엔 그 버전이 아직 npm 에 없어 lockfile 에 안 들어가고, **publish 된 뒤에야** 해석 가능해진다. 그 순간부터 lockfile 이 stale 이 되어 **이후 모든 빌드의 `bun install --frozen-lockfile` 이 실패**한다.

  `release.yml`의 `sync-lockfile` 작업은 배포한 태그와 `main`이 같은 커밋일 때만 진행한다. npm에서 플랫폼 9개의 버전을 모두 확인한 뒤 `bun.lock`을 갱신한다. 고정 설치, 버전 일치 검사와 잠금 파일의 9개 항목 검사를 통과하면 `bun.lock`만 커밋해 `main`에 직접 푸시한다. 그 사이 `main`이 바뀌면 최신 `main`에서 동기화와 검증을 다시 진행한다.

  > v0.1.2 때 이 문제로 수습 커밋 3개가 필요했다. platform 패키지를 `workspaces` 에 넣으면 로컬 링크가 되어 근본 해결되지만, `publint` / `publish-smoke` 가 workspaces 를 훑어 publishable 패키지를 세는데 이들은 `dist/` 없는 바이너리 전용이라 그 검증이 통째로 깨진다 — 그래서 workspaces 밖에 둔 채 lockfile 동기화를 자동화했다.

---

## 6. 실패 / 롤백

### release.yml 중간 실패

- **build-platform/release-smoke 한 플랫폼 실패** → 실패 job만 `Re-run failed jobs`. 다른 플랫폼 artifact는 보존한다(retention 1일).
- **publish-npm 중간 실패** (예: 3번째 패키지에서 네트워크 끊김) → 앞 패키지는 이미 npm 에 올라간 상태. workflow 재실행 시 `release.ts` 가 registry 가용성 확인 → 이미 올라간 건 자동 skip, 안 올라간 것만 publish. **idempotent.**
- **태그는 그대로** — 같은 태그 push 는 안 되므로, 재실행은 GitHub UI 의 `Re-run jobs` 로.

### 잘못 publish 했을 때

- **npm unpublish 는 사실상 불가** — publish 후 72h 이내 + dependents 없을 때만, 그것도 정책상 강하게 비추천. 대신 `npm deprecate @zntc/core@X.Y.Z "사유"` 로 표시하고 patch 를 새로 올린다.
- **dist-tag 잘못 가리킴** (예: RC 가 `latest` 됨) → `npm dist-tag add @zntc/core@<good-version> latest` 로 정정. 7개 패키지 각각.
- **일부 패키지만 올라가고 나머지 실패** → 나머지를 같은 version 으로 마저 올린다 (`release.ts` 재실행 또는 §7 수동). lockstep 이 깨진 채로 두지 말 것.

### CHANGELOG / version 잘못

`changeset:version` 결과는 푸시 전에 확인한다. 푸시 후에 오류를 발견하면 `chore: fix vX.Y.Z changelog` 같은 후속 커밋으로 수정하고 다시 검증한다.

---

## 7. 수동 publish (hotfix fallback)

release.yml 우회. CI 가 막혔거나 단일 패키지 hotfix 일 때만.

```bash
# 전체 — 로컬에 platform binary 가 채워져 있어야 함 (보통 안 됨 → 비추천)
bun run release:publish

# 단일 패키지 — prepublishOnly 가 자동 build + publint
cd packages/web
bun publish --access public
```

> 수동 전체 publish는 9개 플랫폼 바이너리를 로컬에서 cross-compile해 `packages/core-*/zntc.node`에 채워야 한다(`release.yml`의 `build-platform`이 하는 일). 전체 release는 9개 대상의 실제 설치·실행을 gate하는 태그 push → release.yml 경로를 쓴다. 수동은 플랫폼 바이너리가 필요 없는 단일 JS 패키지 hotfix 정도에만 사용한다.

lockstep 정책상 단일 패키지만 올리는 건 예외 상황 — 올렸으면 곧바로 나머지 6개도 같은 version 으로 맞춰야 한다.

---

## 8. Release 직전 체크리스트

- [ ] `bun run pre-release-check` 통과 (또는 `release:dry-run` 으로 확인)
- [ ] `node scripts/check-first-build.mjs` 통과 — 첫 빌드가 배포된 버전보다 느려지거나 메모리를 더 쓰지 않는지 ([TESTING.md](./TESTING.md#첫-빌드-비교))
- [ ] `node scripts/check-disk-cache.mjs` 통과 — 디스크 캐시가 비어 있을 때와 차 있을 때의 번들이 캐시 없는 빌드와 같은지 ([TESTING.md](./TESTING.md#디스크-캐시-비교))
- [ ] `node scripts/compare-packages.mjs` 와 `node scripts/compare-packages.mjs --behaviour` 통과 — 실제 패키지가 번들에서도 같은 이름을 내보내고, 쓰면 Node 에서와 같은 것을 찍는지 ([TESTING.md](./TESTING.md#실제-패키지-비교))
- [ ] 누적 changeset 검토 — `bun run changeset:status` 의 bump 종류가 의도와 일치 (특히 minor/major 혼입 여부)
- [ ] `changeset:version` 결과 diff 검토 — 7개 패키지 version 이 **모두 동일** (lockstep 깨지지 않음), CHANGELOG.md 의 breaking 섹션 정확
- [ ] 검증한 릴리스 커밋과 원격 `main`의 커밋이 일치
- [ ] 태그 이름이 `package.json` version 과 일치 (`v0.1.1` ↔ `0.1.1`), prerelease 면 identifier 형식 (`v0.2.0-rc.1`)
- [ ] (prerelease 면) `latest` 를 안 건드리는지 — dist-tag 자동 감지가 `rc`/`beta`/`next` 로 잡히는지
- [ ] release.yml 완료 후 `npm view @zntc/core dist-tags` + `gh release view <tag>` 로 결과 확인

---

## 관련 PR

- publish-smoke (#2798), composite action (#2799)
- publint + types-first (#2801), publint --strict + .cjs (#2802)
- sherif + vite-plugin peer fix (#2810)
- publish-install (#2811)
- prepublishOnly + pre-release-check, 패키지 메타데이터 정비 (#3058)
- lockstep `fixed` 그룹 + RELEASE_STRATEGY.md (#3060)
