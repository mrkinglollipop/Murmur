#!/usr/bin/env bash
# Publish a Murmur DMG + Sparkle appcast to the public Murmur-updates repo.
# Prefer notarized publishes (NOTARIZE=1). ALLOW_UNNOTARIZED=1 produces a
# local artifact only; it never contacts the public updates repository.
# Does NOT extend make-dmg.sh — calls it, then signs/merges/uploads.
#
# Required:
#   NOTARIZE=1   (or ALLOW_UNNOTARIZED=1 for a local-only artifact)
#   SPARKLE_PRIVATE_KEY=/path/to/sparkle_ed25519  (signs; Keychain key, if
#                readable via SPARKLE_ACCOUNT, must be the same key)
#   Notarization credentials when NOTARIZE=1 (NOTARY_PROFILE / notarytool store)
#
# Optional:
#   NOTARY_PROFILE=AC_PASSWORD (default; same as make-dmg.sh)
#   SPARKLE_BIN=/path/to/Sparkle/bin  (else this checkout's build/DerivedData/SourcePackages only)
#   SPARKLE_SIGN_UPDATE_SHA256=<sha256 of sign_update>  (refuse any other binary)
#   UPDATES_REPO=mrkinglollipop/Murmur-updates
#   SKIP_VERSION_BUMP=1  (use versions already in project.yml)
#
# Flow matches plans/015: bump → xcodegen → DMG (notarized when NOTARIZE=1) →
# sign_update + --verify → prepend-only appcast merge → staged-appcast asserts →
# upload versioned DMG → download that DMG from its public URL and
# sign_update --verify the DOWNLOADED bytes against the staged signature
# (BEFORE the appcast goes live) → back up the live appcast to
# build/appcast.backup.<UTC>.xml → appcast --clobber (a failed upload re-uploads
# the backup and exits non-zero) → also clobber stable appcast/Murmur.dmg
# (marketing download alias) → curl -sfL (feed + versioned DMG + stable alias)
# → compare the live feed's newest item (version + edSignature) to the staged one.
#
# Fail-closed gates (no override unless named):
#   - Config/Team.xcconfig (or DEVELOPMENT_TEAM) must be a real 10-char team id.
#   - The app's SUPublicEDKey must equal the public half of SPARKLE_PRIVATE_KEY
#     (the file that actually signs); a readable Keychain key must match too.
#   - Release v<SHORT> must not already hold a DMG (the previous appcast item
#     still points at it). ALLOW_REPUBLISH_VERSION no longer overrides this.
#   - SKIP_MAKE_DMG=1 is refused for public publishing: reuse has no authenticated
#     committed-source provenance. Always inspect the mounted DMG payload.
#   Feed missing but release 'appcast' exists? scripts/recover-appcast.sh.
#
# After AudioRecorder / HAL / engine.start / bind changes: VoiceTests is not
# the product oracle. install-local + fn-hold + bash scripts/oracle-dictation-start.sh
# (2026-08-17: Sparkle 0.1.36 shipped on green tests; every hold SIGABRT).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=release-lib.sh
source "$ROOT/scripts/release-lib.sh"

initialize_publish() {
cd "$ROOT"
trap cleanup_publish_temp EXIT
if [[ "${NOTARIZE:-0}" != "1" && "${ALLOW_UNNOTARIZED:-0}" != "1" ]]; then
  echo "error: NOTARIZE=1 is required (or ALLOW_UNNOTARIZED=1 for a local-only artifact)." >&2
  echo "  Notarization needs a configured notarytool profile (default NOTARY_PROFILE=AC_PASSWORD)." >&2
  echo "  Without credentials, do not invent them — configure notarytool store-credentials, then re-run." >&2
  exit 1
fi
if [[ "${ALLOW_UNNOTARIZED:-0}" == "1" ]]; then
  echo "warning: ALLOW_UNNOTARIZED=1 — local DMG only; no public release, appcast, or stable alias will be changed." >&2
elif [[ "${NOTARIZE:-0}" == "1" ]]; then
  echo "==> Notarization required (NOTARY_PROFILE=${NOTARY_PROFILE:-AC_PASSWORD}). If notarytool fails, fix credentials — do not set ALLOW_UNNOTARIZED for peer installs." >&2
fi

UPDATES_REPO="${UPDATES_REPO:-mrkinglollipop/Murmur-updates}"
FEED_URL="https://github.com/${UPDATES_REPO}/releases/download/appcast/appcast.xml"
NOTARY_PROFILE="${NOTARY_PROFILE:-AC_PASSWORD}"
DERIVED="${DERIVED:-$ROOT/build/DerivedData}"
STAGE_APPCAST="$ROOT/build/appcast.xml"
PREV_APPCAST="$ROOT/build/appcast.prev.xml"
SPARKLE_ACCOUNT="${SPARKLE_ACCOUNT:-murmur}"
SPARKLE_PRIVATE_KEY="${SPARKLE_PRIVATE_KEY:-}"
PRIVATE_DMG_DIR=""
PRIVATE_DMG=""

}

resolve_sparkle_bin() {
  local dir=""
  if [[ -n "${SPARKLE_BIN:-}" && -x "${SPARKLE_BIN}/sign_update" ]]; then
    dir="$SPARKLE_BIN"
  else
    # Only this checkout's own resolved package. Never scan the shared Xcode
    # DerivedData: it can hold another project's sign_update, which would be
    # handed the EdDSA private key. Elsewhere, set SPARKLE_BIN explicitly.
    local found
    found="$(find "$DERIVED/SourcePackages" \
      -path '*/Sparkle/bin/sign_update' -type f 2>/dev/null | head -1 || true)"
    if [[ -n "$found" ]]; then
      dir="$(dirname "$found")"
    fi
  fi
  if [[ -z "$dir" ]]; then
    echo "error: Sparkle CLI not found under $DERIVED/SourcePackages. Set SPARKLE_BIN to …/Sparkle/bin (sign_update + generate_keys)." >&2
    exit 1
  fi
  # Optional pin: SPARKLE_SIGN_UPDATE_SHA256 = shasum -a 256 of sign_update.
  local actual
  actual="$(shasum -a 256 "$dir/sign_update" | awk '{print $1}')"
  echo "  sign_update sha256: $actual" >&2
  if [[ -n "${SPARKLE_SIGN_UPDATE_SHA256:-}" && "$actual" != "$SPARKLE_SIGN_UPDATE_SHA256" ]]; then
    echo "error: sign_update sha256 $actual != pinned SPARKLE_SIGN_UPDATE_SHA256. Refusing to give it the signing key." >&2
    exit 1
  fi
  echo "$dir"
}

# --- helpers ---
plist_get() {
  /usr/libexec/PlistBuddy -c "Print :$1" "$2" 2>/dev/null
}

yaml_get_voice_version() {
  # Read CFBundle* from the Voice application target only (stops at VoiceTests).
  python3 - <<'PY'
import re, sys
text = open("project.yml").read()
# First "  Voice:" under targets:; stop at sibling "  VoiceTests:" (not schemes).
m = re.search(r'(?ms)^  Voice:\n(.*?)(?=^  VoiceTests:)', text)
if not m:
    sys.exit("could not find Voice: target block in project.yml")
block = m.group(0)
if "type: application" not in block:
    sys.exit("Voice block is not the application target")
m_ver = re.search(r'CFBundleVersion:\s*"([^"]+)"', block)
m_short = re.search(r'CFBundleShortVersionString:\s*"([^"]+)"', block)
if not m_ver or not m_short:
    sys.exit("could not parse versions from Voice target in project.yml")
print(m_short.group(1))
print(m_ver.group(1))
PY
}

# True only when the release is confirmed present. On CLI/auth/network failure:
# exit 1 (fail closed) — never treat a gh outage as "missing → create/upload."
# Usage: gh_release_exists <tag> [context-label]
#   return 0 = present; return 1 = confirmed missing; exit 1 = other error.
gh_release_exists() {
  local tag="$1"
  local ctx="${2:-release check}"
  local err ec
  err="$(mktemp "${TMPDIR:-/tmp}/gh-release.XXXXXX")"
  set +e
  gh release view "$tag" --repo "$UPDATES_REPO" >/dev/null 2>"$err"
  ec=$?
  set -e
  if [[ $ec -eq 0 ]]; then
    rm -f "$err"
    return 0
  fi
  # Confirmed absence only (gh 404 / release not found). Anything else → abort.
  if grep -qiE 'HTTP 404|Not Found|could not find|release not found|no releases? found' "$err"; then
    rm -f "$err"
    return 1
  fi
  echo "error: gh release view ${tag} failed (exit $ec); refusing ${ctx}." >&2
  echo "  (CLI/auth/network failure is not 'missing release' — fix gh and re-run.)" >&2
  sed 's/^/  /' "$err" >&2 || true
  rm -f "$err"
  exit 1
}

appcast_release_exists() {
  gh_release_exists appcast bootstrap
}

# Load versioned tagNames into GH_VERSIONED_TAGS. Call directly (not in a
# pipeline / $()) so exit 1 fail-closes the main shell — bash runs those in
# subshells where exit would not abort publish.
# --limit 100: paginate enough that older v* tags still trip the secondary guard.
GH_VERSIONED_TAGS=""
load_gh_versioned_release_tags() {
  local err ec out
  err="$(mktemp "${TMPDIR:-/tmp}/gh-tags.XXXXXX")"
  set +e
  out="$(gh release list --repo "$UPDATES_REPO" --limit 100 --json tagName \
    --jq '.[].tagName' 2>"$err")"
  ec=$?
  set -e
  if [[ $ec -ne 0 ]]; then
    echo "error: gh release list failed (exit $ec); refusing bootstrap." >&2
    echo "  (CLI/auth/network failure is not 'no versioned releases' — fix gh and re-run.)" >&2
    sed 's/^/  /' "$err" >&2 || true
    rm -f "$err"
    exit 1
  fi
  rm -f "$err"
  GH_VERSIONED_TAGS="$out"
}

FETCH_PRIOR_CURL_STATUS=0

fetch_prior_appcast() {
  # GitHub release asset URLs often 404 on HEAD; use GET -L like Sparkle does.
  # $ROOT/build may not exist yet on a fresh checkout/worktree — curl -o into
  # a missing directory exits 56 and masquerades as a network failure
  # (hit twice on the 0.1.41 cut, 2026-08-25).
  mkdir -p "$(dirname "$PREV_APPCAST")"
  local curl_status=0
  curl -sfL "$FEED_URL" -o "$PREV_APPCAST" 2>/dev/null || curl_status=$?
  if [[ "$curl_status" -eq 0 ]]; then
    echo "$PREV_APPCAST"
    return 0
  fi
  FETCH_PRIOR_CURL_STATUS="$curl_status"
  return 1
}

# Mask XML comments/CDATA with same-length spaces (shared with prepend merge +
# pre-clobber asserts) so commented/CDATA sparkle:version cannot under/overstate.
# item_sparkle_version: per-item prefer element else attribute; strip; whitespace-
# only / empty → None (unparseable). Callers must fail closed on newest=None.
# NOTE: this bash single-quoted blob must not contain unescaped ASCII apostrophes.
mask_xml_noise_py='
def mask_xml_noise(text):
    import re
    masked = re.sub(r"<!--.*?-->", lambda m: " " * len(m.group(0)), text, flags=re.DOTALL)
    masked = re.sub(r"<!\[CDATA\[.*?\]\]>", lambda m: " " * len(m.group(0)), masked, flags=re.DOTALL)
    return masked

def item_sparkle_version(block):
    """Prefer element, else attribute. Strip; whitespace-only is unparseable."""
    import re
    m = re.search(r"<sparkle:version>([^<]+)</sparkle:version>", block)
    if m:
        v = m.group(1).strip()
        return v if v else None
    m = re.search(r"sparkle:version=\"([^\"]+)\"", block)
    if m:
        v = m.group(1).strip()
        return v if v else None
    return None
'

prior_sparkle_version() {
  local file="$1"
  python3 - "$file" <<PY
import re, sys
${mask_xml_noise_py}
text = open(sys.argv[1]).read()
masked = mask_xml_noise(text)
# Newest-first feed: only the first <item>. Prefer element, else attribute
# (same as pre-clobber). Whitespace-only / missing on newest → "" (fail closed);
# never scan older items for a fallback version.
for item_m in re.finditer(r"<item\b[^>]*>.*?</item>", masked, flags=re.DOTALL | re.IGNORECASE):
    v = item_sparkle_version(item_m.group(0))
    print(v if v else "")
    raise SystemExit(0)
print("")
PY
}

# GET -L with limited retries (GitHub asset URLs can 404 briefly after upload).
curl_assert_url() {
  local label="$1" url="$2"
  local attempt=1 max=3
  local code
  while true; do
    code="$(curl -sfL -o /dev/null -w "%{http_code}" "$url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      echo "  ${label}: ${code}"
      return 0
    fi
    if (( attempt >= max )); then
      echo "error: ${label} URL assert failed after ${max} attempts (last HTTP ${code:-none}): $url" >&2
      return 1
    fi
    echo "  ${label}: attempt ${attempt}/${max} failed (HTTP ${code:-none}); retrying…" >&2
    sleep 2
    attempt=$((attempt + 1))
  done
}

# Mount a DMG read-only; set DMG_MOUNT + DMG_APP. Detach via cleanup_dmg_mount.
DMG_MOUNT=""
DMG_APP=""
cleanup_dmg_mount() {
  if [[ -n "${DMG_MOUNT:-}" ]]; then
    hdiutil detach "$DMG_MOUNT" -quiet 2>/dev/null || hdiutil detach "$DMG_MOUNT" -force -quiet 2>/dev/null || true
    rmdir "$DMG_MOUNT" 2>/dev/null || true
    DMG_MOUNT=""
  fi
}

cleanup_private_dmg_dir() {
  if [[ -n "${PRIVATE_DMG_DIR:-}" ]]; then
    rm -rf "$PRIVATE_DMG_DIR" 2>/dev/null || true
    PRIVATE_DMG_DIR=""
    PRIVATE_DMG=""
  fi
}

cleanup_publish_temp() {
  cleanup_dmg_mount
  cleanup_private_dmg_dir
}

# Copy the freshly built DMG into a private per-run directory (0700) and point
# DMG at that copy. A concurrent rebuild/overwrite of build/Murmur-<short>.dmg
# must not change the bytes we validate, sign, upload, or publish as stable.
stage_private_dmg_copy() {
  local src="$1"
  cleanup_private_dmg_dir
  mkdir -p "$ROOT/build" || return 1
  PRIVATE_DMG_DIR="$(mktemp -d "$ROOT/build/publish-dmg.XXXXXX")" || return 1
  chmod 700 "$PRIVATE_DMG_DIR" || return 1
  PRIVATE_DMG="$PRIVATE_DMG_DIR/$(basename "$src")"
  if ! cp "$src" "$PRIVATE_DMG"; then
    echo "error: could not copy DMG into private per-run directory: $src" >&2
    return 1
  fi
  if ! cmp -s "$src" "$PRIVATE_DMG"; then
    echo "error: private per-run DMG copy differs from the built artifact: $src" >&2
    return 1
  fi
  DMG="$PRIVATE_DMG"
}
mount_dmg_app() {
  local dmg="$1"
  cleanup_dmg_mount
  mkdir -p "$ROOT/build" || return 1
  DMG_MOUNT="$(mktemp -d "$ROOT/build/dmg-mount.XXXXXX")" || return 1
  if ! hdiutil attach "$dmg" -nobrowse -readonly -mountpoint "$DMG_MOUNT" >/dev/null; then
    echo "error: failed to mount DMG: $dmg" >&2
    rmdir "$DMG_MOUNT" 2>/dev/null || true
    DMG_MOUNT=""
    exit 1
  fi
  if [[ -d "$DMG_MOUNT/Murmur.app" ]]; then
    DMG_APP="$DMG_MOUNT/Murmur.app"
  else
    DMG_APP="$(find "$DMG_MOUNT" -maxdepth 2 -name 'Murmur.app' -type d 2>/dev/null | head -1 || true)"
  fi
  if [[ -z "$DMG_APP" || ! -d "$DMG_APP" ]]; then
    echo "error: Murmur.app not found inside DMG: $dmg" >&2
    exit 1
  fi
}

version_greater() {
  python3 - "$1" "$2" <<'PY'
import sys
a, b = sys.argv[1], sys.argv[2]
def parts(s):
    return [int(x) if x.isdigit() else x for x in s.replace("-", ".").split(".")]
pa, pb = parts(a), parts(b)
# pad
n = max(len(pa), len(pb))
pa += [0] * (n - len(pa))
pb += [0] * (n - len(pb))
print("yes" if pa > pb else "no")
PY
}

# Key comparison lives in release-lib.sh (sparkle_public_key_from_seed_file,
# sparkle_keychain_public_key, check_sparkle_keys) so it is unit-testable.

# Newest-item fingerprint "<sparkle:version>|<edSignature>" of an appcast, with
# comments/CDATA masked. Empty output = newest item unparseable (callers fail
# closed). Used to compare the live feed against the staged appcast.
appcast_newest_fingerprint() {
  local file="$1"
  python3 - "$file" <<PY
import re, sys
${mask_xml_noise_py}
masked = mask_xml_noise(open(sys.argv[1]).read())
for item_m in re.finditer(r"<item\b[^>]*>.*?</item>", masked, flags=re.DOTALL | re.IGNORECASE):
    block = item_m.group(0)
    v = item_sparkle_version(block)
    m = re.search(r"sparkle:edSignature=\"([^\"]+)\"", block)
    sig = m.group(1).strip() if m else ""
    print(f"{v}|{sig}" if v and sig else "")
    raise SystemExit(0)
print("")
PY
}

# Load the asset names of release <tag> into GH_RELEASE_ASSET_NAMES (one per
# line). Direct call only (exit 1 must reach the main shell). Fail-closed on any
# CLI/auth/network error — never read "gh failed" as "no assets".
GH_RELEASE_ASSET_NAMES=""
load_gh_release_asset_names() {
  local tag="$1" err ec out
  err="$(mktemp "${TMPDIR:-/tmp}/gh-assets.XXXXXX")"
  set +e
  out="$(gh release view "$tag" --repo "$UPDATES_REPO" --json assets --jq '.assets[].name' 2>"$err")"
  ec=$?
  set -e
  if [[ $ec -ne 0 ]]; then
    echo "error: gh release view ${tag} --json assets failed (exit $ec); refusing to publish." >&2
    sed 's/^/  /' "$err" >&2 || true
    rm -f "$err"
    exit 1
  fi
  rm -f "$err"
  GH_RELEASE_ASSET_NAMES="$out"
}

# The build uses ROOT regardless of the caller's Git repository environment.
source_git() (
  unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
    GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_IMPLICIT_WORK_TREE GIT_GRAFT_FILE \
    GIT_SHALLOW_FILE GIT_NAMESPACE GIT_PREFIX GIT_CONFIG GIT_CONFIG_PARAMETERS \
    GIT_CONFIG_COUNT GIT_NO_REPLACE_OBJECTS GIT_REPLACE_REF_BASE
  git -C "$ROOT" "$@"
)

assert_clean_source() {
  local status
  if ! status="$(source_git status --porcelain --untracked-files=all)"; then
    echo "error: git status failed; cannot establish committed-source provenance." >&2
    return 1
  fi
  if [[ -n "$status" ]]; then
    echo "error: working tree is dirty; release artifacts must be built from a committed source revision." >&2
    return 1
  fi
}

# Versioned assets are immutable, even when a previous publish was interrupted.
# The override cannot prove that an existing DMG is unadvertised or unused.
guard_version_collision() {
  if gh_release_exists "v${SHORT}" "version-collision check"; then
    load_gh_release_asset_names "v${SHORT}"
    local asset_status=0
    printf '%s\n' "$GH_RELEASE_ASSET_NAMES" | assets_include_dmg || asset_status=$?
    if [[ "$asset_status" -eq 0 ]]; then
      echo "error: release v${SHORT} on $UPDATES_REPO already has a DMG asset." >&2
      echo "  Versioned DMGs are immutable; ALLOW_REPUBLISH_VERSION cannot override this." >&2
      echo "  Bump CFBundleShortVersionString/CFBundleVersion in project.yml." >&2
      return 1
    elif [[ "$asset_status" -ne 1 ]]; then
      echo "error: cannot inspect release assets; refusing public publish." >&2
      return 1
    fi
  fi
}

require_fresh_public_build() {
  if [[ "${SKIP_MAKE_DMG:-0}" == "1" ]]; then
    echo "error: SKIP_MAKE_DMG=1 is not permitted for public publishing." >&2
    echo "  A reused DMG has no authenticated binding to the committed source revision; rebuild it." >&2
    return 1
  fi
}

prepare_public_dmg() {
  require_fresh_public_build || return 1
  echo "==> make-dmg.sh (NOTARIZE=${NOTARIZE:-0})"
  # make-dmg.sh honors DMG_PATH; clear it and stale output so the public path
  # always receives the artifact built during this invocation.
  DMG="$ROOT/build/Murmur-$SHORT.dmg"
  rm -f "$DMG" || return 1
  env -u DMG_PATH NOTARIZE="${NOTARIZE:-0}" NOTARY_PROFILE="$NOTARY_PROFILE" bash "$ROOT/scripts/make-dmg.sh" || return 1
  if [[ ! -f "$DMG" ]]; then
    echo "error: expected DMG at $DMG" >&2
    return 1
  fi
}

dmg_sha256() {
  local digest
  if ! digest="$(shasum -a 256 "$1" | awk '{print $1}')" || [[ ! "$digest" =~ ^[0-9a-f]{64}$ ]]; then
    echo "error: could not fingerprint DMG: $1" >&2
    return 1
  fi
  printf '%s\n' "$digest"
}

assert_dmg_fingerprint() {
  local digest
  digest="$(dmg_sha256 "$1")" || return 1
  if [[ "$digest" != "$DMG_SHA256" ]]; then
    echo "error: DMG bytes differ from the notarization and app validation input: $1" >&2
    return 1
  fi
}

validate_dmg_payload() {
  # DerivedData can point at a different app than make-dmg.sh packages.
  # All identity, version and signature checks must use the uploaded payload.
  echo "==> Mounting DMG to verify Murmur.app"
  mount_dmg_app "$DMG" || return 1
  APP="$DMG_APP"
  APP_SHORT="$(plist_get CFBundleShortVersionString "$APP/Contents/Info.plist")" || return 1
  APP_BUILD="$(plist_get CFBundleVersion "$APP/Contents/Info.plist")" || return 1
  APP_FEED="$(plist_get SUFeedURL "$APP/Contents/Info.plist")" || return 1
  APP_PUBKEY="$(plist_get SUPublicEDKey "$APP/Contents/Info.plist")" || return 1
  if [[ -z "$APP_PUBKEY" ]]; then
    echo "error: Release app missing SUPublicEDKey" >&2
    return 1
  fi
  if [[ -z "$APP_FEED" || "$APP_FEED" == *example.com* ]]; then
    echo "error: Release app has missing or placeholder SUFeedURL: $APP_FEED" >&2
    return 1
  fi
  if [[ "$APP_SHORT" != "$SHORT" || "$APP_BUILD" != "$BUILD" ]]; then
    echo "error: DMG Murmur.app version $APP_SHORT/$APP_BUILD != project.yml $SHORT/$BUILD." >&2
    return 1
  fi
  if ! xcrun stapler validate "$DMG"; then
    echo "error: DMG has no valid notarization ticket: $DMG" >&2
    return 1
  fi
  if ! codesign --verify --deep --strict "$APP"; then
    echo "error: Murmur.app inside the DMG fails codesign --verify --deep --strict." >&2
    return 1
  fi
  cleanup_dmg_mount
}

upload_versioned_dmg() {
  # Without --clobber, an asset created after preflight is also preserved.
  if gh_release_exists "$TAG" "DMG upload"; then
    gh release upload "$TAG" "$DMG" --repo "$UPDATES_REPO" || return 1
    gh release edit "$TAG" --repo "$UPDATES_REPO" --notes "$WHATSNEW_NOTES" || return 1
  else
    gh release create "$TAG" "$DMG" --repo "$UPDATES_REPO" --title "Murmur $SHORT" --notes "$WHATSNEW_NOTES"
  fi
}

publish_main() {
initialize_publish
# --- 1) Load / bump versions ---
SHORT="$(yaml_get_voice_version | sed -n '1p')"
BUILD="$(yaml_get_voice_version | sed -n '2p')"
if [[ -z "$SHORT" || -z "$BUILD" ]]; then
  echo "error: could not read versions from project.yml" >&2
  exit 1
fi

assert_clean_source || exit 1
RELEASE_SHA="$(source_git rev-parse HEAD)" || {
  echo "error: could not determine the committed source revision." >&2
  exit 1
}

echo "==> App icon oracle (test-app-icon-helpers.sh)"
bash "$ROOT/scripts/test-app-icon-helpers.sh"

if [[ "${ALLOW_UNNOTARIZED:-0}" == "1" ]]; then
  DMG="${DMG_PATH:-$ROOT/build/Murmur-$SHORT.dmg}"
  set +e
  is_stable_dmg_path "$DMG" "$ROOT/build/Murmur.dmg"
  stable_dmg_path=$?
  set -e
  if [[ "$stable_dmg_path" -eq 0 ]]; then
    echo "error: ALLOW_UNNOTARIZED=1 refuses the stable alias path: $DMG" >&2
    exit 1
  elif [[ "$stable_dmg_path" -ne 1 ]]; then
    echo "error: cannot resolve the requested local DMG path; refusing to overwrite it." >&2
    exit 1
  fi
  echo "==> Building local unnotarized Murmur $SHORT (build $BUILD) from $RELEASE_SHA"
  DMG_PATH="$DMG" NOTARIZE=0 NOTARY_PROFILE="$NOTARY_PROFILE" bash "$ROOT/scripts/make-dmg.sh"
  echo "==> Local-only artifact: $DMG"
  echo "  Built from commit: $RELEASE_SHA"
  exit 0
fi

require_fresh_public_build || exit 1

if [[ -z "${SPARKLE_PRIVATE_KEY}" ]]; then
  echo "error: SPARKLE_PRIVATE_KEY is unset. Set it to your EdDSA private key file, or use Keychain via SPARKLE_ACCOUNT / generate_keys --account." >&2
  exit 1
fi
if [[ ! -f "${SPARKLE_PRIVATE_KEY}" ]]; then
  echo "error: SPARKLE_PRIVATE_KEY does not point to a readable file." >&2
  exit 1
fi
# Preflight before ANY network call: a placeholder team id (the example file's
# YOUR_TEAM_ID) would otherwise surface only after gh/curl work and a build.
resolve_development_team "$ROOT/Config/Team.xcconfig" >/dev/null || exit 1
SPARKLE_BIN="$(resolve_sparkle_bin)"
SIGN_UPDATE="$SPARKLE_BIN/sign_update"
GENERATE_KEYS="$SPARKLE_BIN/generate_keys"
echo "==> Sparkle CLI: $SPARKLE_BIN"

HAS_PRIOR=0
if fetch_prior_appcast; then
  HAS_PRIOR=1
  PRIOR_BUILD="$(prior_sparkle_version "$PREV_APPCAST")"
  echo "==> Prior appcast sparkle:version=$PRIOR_BUILD"
else
  # GET failed — only bootstrap when the appcast release/tag is truly missing.
  # If the release exists (or a versioned release was already published) but the
  # asset URL failed, abort so we never wipe history with a fresh feed.
  if appcast_release_exists; then
    echo "error: failed to download prior appcast from $FEED_URL (curl exit $FETCH_PRIOR_CURL_STATUS)," >&2
    echo "  but gh release 'appcast' exists on $UPDATES_REPO." >&2
    echo "  Refusing to bootstrap (would drop feed history). Fix network/URL and re-run." >&2
    exit 1
  fi
  # Also refuse bootstrap if any versioned Murmur release already exists —
  # that implies we are past first publish even if the appcast tag is missing.
  # Match on tagName JSON only (gh list default rows are title-first).
  # load_gh_versioned_release_tags fail-closes on CLI/auth/network errors
  # (must be a direct call — not piped / $() — so exit reaches this shell).
  load_gh_versioned_release_tags
  if printf '%s\n' "$GH_VERSIONED_TAGS" | grep -E '^v[0-9]' >/dev/null 2>&1; then
    echo "error: failed to download prior appcast from $FEED_URL (curl exit $FETCH_PRIOR_CURL_STATUS)," >&2
    echo "  and versioned releases already exist on $UPDATES_REPO, but no appcast release." >&2
    echo "  Refusing to bootstrap. Create/fix the appcast release asset, then re-run." >&2
    exit 1
  fi
  echo "==> No prior appcast at $FEED_URL and no appcast release (bootstrap)"
  rm -f "$PREV_APPCAST"
  PRIOR_BUILD=""
fi

# Fail closed: prior feed present but sparkle:version missing/unparseable must not
# skip the bump gate (empty PRIOR_BUILD used to fall through as "OK").
if [[ "$HAS_PRIOR" == "1" && -z "$PRIOR_BUILD" ]]; then
  echo "error: prior appcast downloaded but sparkle:version is missing/unparseable." >&2
  echo "  Refusing to publish (bump gate cannot run). Fix the live appcast and re-run." >&2
  exit 1
fi

if [[ "${SKIP_VERSION_BUMP:-0}" != "1" && "$HAS_PRIOR" == "1" ]]; then
  if [[ "$(version_greater "$BUILD" "$PRIOR_BUILD")" != "yes" ]]; then
    echo "error: CFBundleVersion ($BUILD) must be strictly greater than prior sparkle:version ($PRIOR_BUILD)." >&2
    echo "  Bump CFBundleVersion (and usually CFBundleShortVersionString) in project.yml, then re-run." >&2
    exit 1
  fi
fi

# A rebuild at the same short version would --clobber the DMG the previous
# appcast item still points at (its edSignature would then no longer match the
# bytes users download). Refuse before spending a build.
guard_version_collision || exit 1

echo "==> Publishing Murmur $SHORT (build $BUILD) → $UPDATES_REPO"
echo "  Built from commit: $RELEASE_SHA"

echo "==> xcodegen generate"
xcodegen generate

# --- 2) Notarized DMG ---
prepare_public_dmg || exit 1

# Bind the mounted app, notarization check, signing, upload, and stable alias
# to one private per-run copy, so a later overwrite of the build path cannot
# swap the artifact after validation.
stage_private_dmg_copy "$DMG" || exit 1
echo "==> Private per-run DMG copy: $DMG"
# Generated release-item and staged appcast XML also live in the private
# per-run folder (not shared build/), so no other run can alter them before
# upload or the post-upload fingerprint comparison.
STAGE_APPCAST="$PRIVATE_DMG_DIR/appcast.xml"
NEW_ITEM_FILE="$PRIVATE_DMG_DIR/appcast-new-item.xml"
DMG_SHA256="$(dmg_sha256 "$DMG")" || exit 1
validate_dmg_payload || exit 1

# Signing (sign_update below and --verify) uses the SPARKLE_PRIVATE_KEY FILE, so
# that file's public half — not the Keychain's — is what installed apps must
# trust. The app's SUPublicEDKey must equal it; a readable Keychain key must
# agree too, otherwise abort here, before anything is uploaded.
FILE_PUB="$(sparkle_public_key_from_seed_file "$SPARKLE_PRIVATE_KEY")" || {
  echo "error: could not derive the public key from SPARKLE_PRIVATE_KEY ($SPARKLE_PRIVATE_KEY)." >&2
  exit 1
}
KEYCHAIN_PUB="$(sparkle_keychain_public_key "$GENERATE_KEYS" "$SPARKLE_ACCOUNT")"
check_sparkle_keys "$APP_PUBKEY" "$FILE_PUB" "$KEYCHAIN_PUB" || exit 1
if [[ -z "$KEYCHAIN_PUB" ]]; then
  echo "==> SUPublicEDKey matches SPARKLE_PRIVATE_KEY file (Keychain key not readable; skipped)"
else
  echo "==> SUPublicEDKey matches SPARKLE_PRIVATE_KEY file and Keychain key"
fi

# --- 3) sign_update ---
assert_dmg_fingerprint "$DMG" || exit 1
echo "==> sign_update"
if [[ -n "${SPARKLE_PRIVATE_KEY:-}" && -f "${SPARKLE_PRIVATE_KEY}" ]]; then
  SIGN_OUT="$("$SIGN_UPDATE" --ed-key-file "$SPARKLE_PRIVATE_KEY" "$DMG")"
else
  SIGN_OUT="$("$SIGN_UPDATE" --account "$SPARKLE_ACCOUNT" "$DMG")"
fi
assert_dmg_fingerprint "$DMG" || exit 1
echo "  $SIGN_OUT"
# Expected: sparkle:edSignature="…" length="…"
ED_SIG="$(echo "$SIGN_OUT" | sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p')"
LENGTH="$(echo "$SIGN_OUT" | sed -n 's/.*length="\([^"]*\)".*/\1/p')"
if [[ -z "$ED_SIG" || -z "$LENGTH" ]]; then
  echo "error: could not parse edSignature/length from sign_update output" >&2
  exit 1
fi

echo "==> sign_update --verify"
if [[ -n "${SPARKLE_PRIVATE_KEY:-}" && -f "${SPARKLE_PRIVATE_KEY}" ]]; then
  "$SIGN_UPDATE" --verify --ed-key-file "$SPARKLE_PRIVATE_KEY" "$DMG" "$ED_SIG"
else
  "$SIGN_UPDATE" --verify --account "$SPARKLE_ACCOUNT" "$DMG" "$ED_SIG"
fi
echo "  signature verified against murmur key"

ENCLOSURE_URL="https://github.com/${UPDATES_REPO}/releases/download/v${SHORT}/Murmur-${SHORT}.dmg"
PUB_DATE="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"
RELEASES_JSON="$ROOT/Resources/WhatsNew/releases.json"

if [[ ! -f "$RELEASES_JSON" ]]; then
  echo "error: missing bundled What's New catalog: $RELEASES_JSON" >&2
  echo "  Add a release entry for $SHORT (build $BUILD) before publishing." >&2
  exit 1
fi

DESCRIPTION_XML="$(
  python3 - "$RELEASES_JSON" "$SHORT" "$BUILD" <<'PY'
import html
import json
import sys

path, short, build = sys.argv[1:4]
try:
    releases = json.load(open(path, encoding="utf-8"))
except (OSError, json.JSONDecodeError) as e:
    print(f"error: could not read What's New catalog {path}: {e}", file=sys.stderr)
    raise SystemExit(1)

if not isinstance(releases, list):
    print(f"error: {path} must be a JSON array of releases", file=sys.stderr)
    raise SystemExit(1)

match = None
for release in releases:
    if str(release.get("build", "")) == build:
        match = release
        break
if match is None:
    for release in releases:
        if release.get("version") == short:
            match = release
            break

if match is None:
    print(
        f"error: no What's New entry in {path} for build {build} / version {short}",
        file=sys.stderr,
    )
    print(
        "  Prepend a release to Resources/WhatsNew/releases.json before publishing.",
        file=sys.stderr,
    )
    raise SystemExit(1)

items = match.get("items") or []
if not items:
    print(
        f"error: What's New entry for {short} (build {build}) has no items",
        file=sys.stderr,
    )
    raise SystemExit(1)

def cdata_safe(text: str) -> str:
    return text.replace("]]>", "]]]]><![CDATA[>")

lis = "".join(f"<li>{html.escape(str(item), quote=False)}</li>" for item in items)
inner = cdata_safe(f"<ul>{lis}</ul>")
print(f"<description><![CDATA[\n{inner}\n]]></description>")
PY
)" || exit 1

if [[ -z "$DESCRIPTION_XML" ]]; then
  echo "error: empty release-notes description for $SHORT (build $BUILD)" >&2
  exit 1
fi

cat > "$NEW_ITEM_FILE" <<EOF
    <item>
      <title>Murmur ${SHORT}</title>
      <pubDate>${PUB_DATE}</pubDate>
      <sparkle:version>${BUILD}</sparkle:version>
      <sparkle:shortVersionString>${SHORT}</sparkle:shortVersionString>
      ${DESCRIPTION_XML}
      <enclosure
        url="${ENCLOSURE_URL}"
        sparkle:version="${BUILD}"
        sparkle:shortVersionString="${SHORT}"
        sparkle:edSignature="${ED_SIG}"
        length="${LENGTH}"
        type="application/octet-stream" />
    </item>
EOF

# --- 4) Build staged appcast (prepend-only) ---
mkdir -p "$ROOT/build"
if [[ "$HAS_PRIOR" == "1" && -f "$PREV_APPCAST" ]]; then
  python3 - "$PREV_APPCAST" "$STAGE_APPCAST" "$NEW_ITEM_FILE" <<PY
import re, sys
${mask_xml_noise_py}
prior = open(sys.argv[1]).read()
new_item = open(sys.argv[3]).read().rstrip() + "\n"
if not re.search(r'<channel[^>]*>', prior, re.I):
    raise SystemExit("prior appcast missing <channel>")
# Mask comments/CDATA with same-length spaces so <item> inside them is ignored
# while indices still map into the original prior text.
masked = mask_xml_noise(prior)
im = re.search(r'<item[\s>]', masked, re.I)
if im:
    out = prior[:im.start()] + new_item + prior[im.start():]
else:
    cm = re.search(r'</channel>', masked, re.I)
    if not cm:
        raise SystemExit("prior appcast missing </channel>")
    out = prior[:cm.start()] + new_item + prior[cm.start():]
open(sys.argv[2], "w").write(out)
PY
else
  {
    cat <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>Murmur</title>
    <link>${FEED_URL}</link>
    <description>Murmur Mac updates</description>
    <language>en</language>
EOF
    cat "$NEW_ITEM_FILE"
    cat <<'EOF'
  </channel>
</rss>
EOF
  } > "$STAGE_APPCAST"
fi

# --- 5) Pre-clobber asserts ---
echo "==> Pre-clobber asserts"
python3 - "$STAGE_APPCAST" "$BUILD" "$HAS_PRIOR" <<PY
import re, sys
${mask_xml_noise_py}
path, build, has_prior = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
text = open(path).read()
if "<enclosure" not in text or "sparkle:edSignature" not in text:
    raise SystemExit("staged appcast missing enclosure/edSignature")
# Same comment/CDATA mask + item_sparkle_version as prior_sparkle_version —
# do not let commented versions poison versions[0]/versions[1], and do not
# fall through to an older item when newest is missing/whitespace-only.
masked = mask_xml_noise(text)
# Per <item>: prefer element form, else attribute — strip; whitespace-only
# unparseable. Newest item must parse or fail closed (no older-item fallback).
versions = []
for item_m in re.finditer(r"<item\b[^>]*>.*?</item>", masked, flags=re.DOTALL | re.IGNORECASE):
    v = item_sparkle_version(item_m.group(0))
    if v is None:
        if not versions:
            raise SystemExit(
                "newest item has no parseable sparkle:version "
                "(missing/whitespace-only; refusing older-item fallback)"
            )
        continue
    versions.append(v)
if not versions:
    raise SystemExit("staged appcast has no sparkle:version")
# newest-first: first version must equal this build
first = versions[0]
if first != build:
    raise SystemExit(f"newest sparkle:version {first!r} != this build {build!r}")
if has_prior:
    if len(versions) < 2:
        raise SystemExit(
            "has_prior but staged appcast has no prior sparkle:version "
            "(attribute-only priors must still be collected)"
        )
    prior = versions[1]
    def parts(s):
        out = []
        for x in s.replace("-", ".").split("."):
            out.append(int(x) if x.isdigit() else x)
        return out
    pa, pb = parts(build), parts(prior)
    n = max(len(pa), len(pb))
    pa += [0] * (n - len(pa))
    pb += [0] * (n - len(pb))
    if not (pa > pb):
        raise SystemExit(f"build {build} not strictly greater than prior {prior}")
print("  staged appcast OK (newest=", first, ")")
PY

# --- 6) Upload DMG release ---
TAG="v${SHORT}"
echo "==> GitHub release $TAG on $UPDATES_REPO"
WHATSNEW_NOTES="$(python3 - "$SHORT" "$BUILD" <<'PY'
import json, sys
from pathlib import Path
short, build = sys.argv[1], sys.argv[2]
path = Path("Resources/WhatsNew/releases.json")
data = json.loads(path.read_text(encoding="utf-8"))
entry = next((e for e in data if str(e.get("build", "")) == build), None)
if entry is None:
    entry = next((e for e in data if str(e.get("version")) == short), None)
if not entry:
    print(f"Murmur {short} (build {build})")
else:
    title = str(entry.get("title") or f"Murmur {short}").strip()
    print(title)
    for item in entry.get("items") or []:
        item = str(item).strip()
        if item:
            print(f"- {item}")
PY
)"
assert_dmg_fingerprint "$DMG" || exit 1
upload_versioned_dmg || exit 1

# --- 6b) Verify the bytes users will actually download, BEFORE the appcast ---
# points at them. The local sign_update --verify covered the local file; this
# covers the uploaded asset (truncated/failed/stale upload, wrong file).
echo "==> Downloading $ENCLOSURE_URL to verify the published DMG"
VERIFY_DMG="$PRIVATE_DMG_DIR/verify-download-${SHORT}.dmg"
rm -f "$VERIFY_DMG"
if ! curl_fresh "enclosure DMG" "$ENCLOSURE_URL" "$VERIFY_DMG"; then
  echo "error: published DMG not downloadable; appcast NOT updated (feed unchanged)." >&2
  exit 1
fi
assert_dmg_fingerprint "$VERIFY_DMG" || exit 1
DL_LENGTH="$(wc -c < "$VERIFY_DMG" | tr -d '[:space:]')"
if [[ "$DL_LENGTH" != "$LENGTH" ]]; then
  echo "error: downloaded DMG is $DL_LENGTH bytes, staged appcast says length=$LENGTH; appcast NOT updated (feed unchanged)." >&2
  exit 1
fi
if ! "$SIGN_UPDATE" --verify --ed-key-file "$SPARKLE_PRIVATE_KEY" "$VERIFY_DMG" "$ED_SIG"; then
  echo "error: downloaded DMG fails sign_update --verify against the staged signature; appcast NOT updated (feed unchanged)." >&2
  exit 1
fi
rm -f "$VERIFY_DMG"
echo "  published DMG bytes verified against staged edSignature"

# --- 7) Appcast release (only after asserts) ---
if gh_release_exists appcast "appcast upload"; then
  :
else
  echo "==> Creating appcast release"
  gh release create appcast --repo "$UPDATES_REPO" --title "Appcast" --notes "Stable Sparkle appcast feed (asset overwritten each publish)." --latest=false
fi

# --clobber deletes the old asset before the new one lands; a failed upload can
# leave the feed missing for every installed copy. Keep a timestamped copy of
# the appcast we are replacing so it can be put back (automatically below, or
# via scripts/recover-appcast.sh).
APPCAST_BACKUP=""
if [[ "$HAS_PRIOR" == "1" && -s "$PREV_APPCAST" ]]; then
  APPCAST_BACKUP="$ROOT/build/appcast.backup.$(date -u +%Y%m%dT%H%M%SZ).xml"
  cp "$PREV_APPCAST" "$APPCAST_BACKUP"
  echo "==> Prior appcast backed up: $APPCAST_BACKUP"
fi

# Guard against a stale snapshot: if another publish landed since we fetched
# the prior feed, our staged appcast lacks that release and --clobber would
# erase it. Re-fetch now and require the same newest item as the snapshot.
if [[ "$HAS_PRIOR" == "1" && -s "$PREV_APPCAST" ]]; then
  PREUPLOAD_APPCAST="$ROOT/build/appcast.preupload.xml"
  rm -f "$PREUPLOAD_APPCAST"
  if ! curl_fresh "live feed (pre-upload)" "$FEED_URL" "$PREUPLOAD_APPCAST"; then
    echo "error: cannot re-read the live feed before replacing it; appcast NOT updated." >&2
    exit 1
  fi
  SNAP_FP="$(appcast_newest_fingerprint "$PREV_APPCAST")"
  NOW_FP="$(appcast_newest_fingerprint "$PREUPLOAD_APPCAST")"
  if [[ -z "$SNAP_FP" || "$SNAP_FP" != "$NOW_FP" ]]; then
    echo "error: live feed changed since this publish started (snapshot [${SNAP_FP:-unreadable}], now [${NOW_FP:-unreadable}]); appcast NOT updated. Re-run the publish." >&2
    exit 1
  fi
  rm -f "$PREUPLOAD_APPCAST"
fi

# Re-upload a backup as appcast.xml (the asset name comes from the file name).
restore_appcast_backup() {
  local backup="$1" dir rc=0
  if [[ -z "$backup" || ! -s "$backup" ]]; then
    echo "  no prior appcast to restore (first publish); the feed asset may now be missing." >&2
    return 1
  fi
  dir="$(mktemp -d "$ROOT/build/appcast-restore.XXXXXX")"
  cp "$backup" "$dir/appcast.xml"
  if gh release upload appcast "$dir/appcast.xml" --repo "$UPDATES_REPO" --clobber; then
    echo "  restored prior appcast from $backup" >&2
  else
    echo "  RESTORE FAILED — the feed may be MISSING. Run: bash scripts/recover-appcast.sh" >&2
    echo "  (backup: $backup)" >&2
    rc=1
  fi
  rm -rf "$dir"
  return $rc
}

echo "==> Uploading appcast.xml (--clobber)"
if ! gh release upload appcast "$STAGE_APPCAST" --repo "$UPDATES_REPO" --clobber; then
  echo "error: appcast upload failed; attempting to restore the prior appcast." >&2
  restore_appcast_backup "$APPCAST_BACKUP" || true
  echo "  The v${SHORT} DMG is uploaded but the feed does not advertise it. Verify with:" >&2
  echo "    curl -sfL '$FEED_URL' | head" >&2
  exit 1
fi

# Stable installer alias for marketing download links (kinglollipop.com/murmur/download).
# Same bytes as the versioned DMG; overwritten every publish so the site never hardcodes a version.
# Stage the alias (basename Murmur.dmg, which gh uses as the asset name) inside the
# private per-run dir so check and upload cannot see different bytes.
STABLE_DMG="$PRIVATE_DMG_DIR/Murmur.dmg"
STABLE_DMG_URL="https://github.com/${UPDATES_REPO}/releases/download/appcast/Murmur.dmg"
cp "$DMG" "$STABLE_DMG"
assert_dmg_fingerprint "$STABLE_DMG" || exit 1
echo "==> Uploading stable Murmur.dmg alias (--clobber)"
gh release upload appcast "$STABLE_DMG" --repo "$UPDATES_REPO" --clobber

# --- 8) Live URL asserts (GET -L; HEAD often 404s on GitHub XML assets) ---
echo "==> curl -sfL live URLs (up to 3 attempts each)"
curl_assert_url "feed" "$FEED_URL"
curl_assert_url "dmg" "$ENCLOSURE_URL"

# Download the stable website alias and compare its bytes to the published DMG
# (covers HTTP reachability, CDN staleness, and a stale alias in one GET).
VERIFY_STABLE="$PRIVATE_DMG_DIR/verify-stable-${SHORT}.dmg"
stable_match=0
for stable_attempt in 1 2 3 4; do
  rm -f "$VERIFY_STABLE"
  if curl_fresh "stable-dmg alias" "$STABLE_DMG_URL" "$VERIFY_STABLE" \
      && assert_dmg_fingerprint "$VERIFY_STABLE"; then
    stable_match=1
    break
  fi
  echo "  stable alias bytes differ from published DMG (attempt ${stable_attempt}/4); retrying…" >&2
  sleep 2
done
if [[ "$stable_match" != "1" ]]; then
  echo "error: downloaded stable Murmur.dmg alias does not match the published DMG (${DMG_SHA256})." >&2
  exit 1
fi
rm -f "$VERIFY_STABLE"
echo "  stable Murmur.dmg alias matches published DMG (${DMG_SHA256})"

# HTTP 200 does not prove the feed says what we staged (CDN staleness, a lost
# race, a wrong file). Compare the live feed's newest item — version +
# edSignature — with the staged appcast, cache-busted.
echo "==> Comparing live feed newest item to the staged appcast"
STAGED_FP="$(appcast_newest_fingerprint "$STAGE_APPCAST")"
if [[ -z "$STAGED_FP" ]]; then
  echo "error: staged appcast newest item has no version+edSignature fingerprint." >&2
  exit 1
fi
LIVE_APPCAST="$ROOT/build/appcast.live.xml"
LIVE_FP=""
live_match=0
for live_attempt in 1 2 3 4; do
  rm -f "$LIVE_APPCAST"
  if curl_fresh "live feed" "$FEED_URL" "$LIVE_APPCAST"; then
    LIVE_FP="$(appcast_newest_fingerprint "$LIVE_APPCAST")"
    if [[ "$LIVE_FP" == "$STAGED_FP" ]]; then
      live_match=1
      break
    fi
  fi
  echo "  live feed newest item [${LIVE_FP:-unreadable}] != staged [$STAGED_FP] (attempt ${live_attempt}/4); retrying…" >&2
  sleep 3
done
if [[ "$live_match" != "1" ]]; then
  echo "error: live feed newest item does not match the staged appcast." >&2
  echo "  staged: $STAGED_FP" >&2
  echo "  live:   ${LIVE_FP:-<unreadable>}  (downloaded to $LIVE_APPCAST)" >&2
  if [[ -n "$APPCAST_BACKUP" ]]; then
    echo "  Prior appcast backup: $APPCAST_BACKUP (bash scripts/recover-appcast.sh restores the newest backup)." >&2
  fi
  exit 1
fi
echo "  live feed newest item matches staged ($STAGED_FP)"
echo ""
echo "==> Done"
echo "  Feed:   $FEED_URL"
echo "  DMG:    $ENCLOSURE_URL"
echo "  Stable: $STABLE_DMG_URL"
echo "  App:    $SHORT ($BUILD) pubkey present"

}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  publish_main "$@"
fi
