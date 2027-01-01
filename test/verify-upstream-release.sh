#!/usr/bin/env bash
# Offline regression for scripts/verify-upstream-release.sh: exercise the
# resolver against synthetic npm tarball / git tag / GitHub release fixtures
# served by a loopback-only local server (test/fixture-server.py). No
# external network access, no secrets. Run by pull-request.yml next to the
# existing sync-ocx-skill latest-release regression.
#
# Covered:
#   1. v2.100.22 shape (tag cut without a version bump + publish-time
#      native/ocx-child/SHA256SUMS) passes when every manifest digest equals
#      the release's ocx-child-*.sha256 asset.
#   2. Fail-closed: tampered digest, swapped digests, extra manifest entry,
#      trailing junk on a manifest line, a binary whose bytes differ from its
#      .sha256 record, missing manifest while the release ships ocx-child
#      assets, and an unrelated tarball-only file (generic-ignore guard).
#   3. Legacy shape without ocx-child assets keeps passing.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/verify-upstream-release.sh"
VERSION="2.100.22"
COMMIT="1111111111111111111111111111111111111111"
ASSETS="ocx-child-darwin-arm64 ocx-child-darwin-x64 ocx-child-linux-x64 ocx-child-linux-arm64 ocx-child-windows-x64.exe"

tmp="$(mktemp -d)"
srv_root="${tmp}/srv"
# The curl wrapper in the script flattens "https://<host>/<rest>" onto
# "<base>/<rest>", so fixtures mirror the path after the host only.
NPM_TGZ="${srv_root}/@bitkyc08/opencodex/-/opencodex-${VERSION}.tgz"
TAG_PKG="${srv_root}/lidge-jun/opencodex/v${VERSION}/package.json"
TAG_TGZ="${srv_root}/lidge-jun/opencodex/tar.gz/refs/tags/v${VERSION}"
RELEASE_DL="${srv_root}/lidge-jun/opencodex/releases/download/v${VERSION}"
TAG_SHA_FIXTURE="${srv_root}/fixture/tag-sha.txt"
trap 'kill "${server_pid:-}" 2>/dev/null || true; rm -rf "${tmp}"' EXIT

mkdir -p "$(dirname "${NPM_TGZ}")" "$(dirname "${TAG_PKG}")" \
         "$(dirname "${TAG_TGZ}")" "${RELEASE_DL}" "$(dirname "${TAG_SHA_FIXTURE}")"

die() { echo "FAIL: $*" >&2; exit 1; }

expect_ok() {
  local desc="$1"; shift
  echo "--- expect ok: ${desc}"
  if out="$(bash "$SCRIPT" "$@" 2>&1)"; then
    sed 's/^/    /' <<< "${out}"
  else
    sed 's/^/    /' <<< "${out}" >&2
    die "expected success: ${desc}"
  fi
}

expect_fail() {
  local desc="$1" want="$2"; shift 2
  echo "--- expect fail: ${desc}"
  if out="$(bash "$SCRIPT" "$@" 2>&1)"; then
    sed 's/^/    /' <<< "${out}" >&2
    die "expected failure: ${desc}"
  fi
  sed 's/^/    /' <<< "${out}"
  grep -q "${want}" <<< "${out}" || die "failure message misses '${want}'"
  # The harness expects plain "error:" output; a workflow annotation here
  # would spray the CI run with false error markers.
  if grep -q '::error::' <<< "${out}"; then
    die "expected plain error output, got a workflow annotation"
  fi
}

write_npm_tarball() {
  # $1 = package.json version, $2 = gitHead ("" omits the field),
  # $3 = SHA256SUMS content ("" omits the file)
  local ver="$1" githead="$2" sums="$3"
  local stage="${tmp}/npm-stage"
  rm -rf "${stage}"; mkdir -p "${stage}/package/native/ocx-child" \
                        "${stage}/package/gui/dist" "${stage}/package/src/generated"
  local pkg
  if [ -n "${githead}" ]; then
    pkg="{\"name\":\"@bitkyc08/opencodex\",\"version\":\"${ver}\",\"gitHead\":\"${githead}\"}"
  else
    pkg="{\"name\":\"@bitkyc08/opencodex\",\"version\":\"${ver}\"}"
  fi
  printf '%s\n' "${pkg}" > "${stage}/package/package.json"
  printf 'console.log("ocx");\n' > "${stage}/package/cli.js"
  printf '<html></html>\n' > "${stage}/package/gui/dist/index.html"
  printf '{}\n' > "${stage}/package/src/generated/compatibility-version.json"
  if [ -n "${sums}" ]; then
    printf '%s' "${sums}" > "${stage}/package/native/ocx-child/SHA256SUMS"
  fi
  tar -czf "${NPM_TGZ}" -C "${stage}" package
}

write_tag_tree() {
  # $1 = package.json version in the tag
  local ver="$1"
  local stage="${tmp}/tag-stage"
  rm -rf "${stage}"; mkdir -p "${stage}/opencodex-${VERSION}/native/ocx-child"
  printf '{"name":"@bitkyc08/opencodex","version":"%s"}\n' "${ver}" \
    > "${stage}/opencodex-${VERSION}/package.json"
  printf 'console.log("ocx");\n' > "${stage}/opencodex-${VERSION}/cli.js"
  # The tag tracks the child's Cargo sources but never the publish-time manifest.
  printf '[package]\nname = "ocx-child"\n' > "${stage}/opencodex-${VERSION}/native/ocx-child/Cargo.toml"
  tar -czf "${TAG_TGZ}" -C "${stage}" "opencodex-${VERSION}"
  cp "${stage}/opencodex-${VERSION}/package.json" "${TAG_PKG}"
}

# Shared fixture data: five ocx-child artifacts with known digests, a release
# publishing them plus their .sha256 records, and a tag cut without a bump.
good_sums="${tmp}/good.sums"
: > "${good_sums}"
declare -A DIGEST=()
for n in ${ASSETS}; do
  # The binary itself, served at its real release asset name.
  printf 'bytes-of-%s\n' "${n}" > "${RELEASE_DL}/${n}"
  local_digest="$(sha256sum "${RELEASE_DL}/${n}" | awk '{print $1}')"
  DIGEST["${n}"]="${local_digest}"
  # The release's .sha256 record names the artifact, like upstream's records.
  printf '%s  %s\n' "${local_digest}" "${n}" > "${RELEASE_DL}/${n}.sha256"
  printf '%s  %s\n' "${local_digest}" "${n}" >> "${good_sums}"
done
write_tag_tree "2.100.0"
printf '%s\n' "${COMMIT}" > "${TAG_SHA_FIXTURE}"

# Start the loopback fixture server and point the script at it.
FIXTURE_ROOT="${srv_root}" python3 "${ROOT}/test/fixture-server.py" 2>"${tmp}/server.log" &
server_pid=$!
port=""
for _ in $(seq 1 50); do
  port="$(cat "${srv_root}/port" 2>/dev/null || true)"
  [ -n "${port}" ] && break
  sleep 0.1
done
[ -n "${port}" ] || { cat "${tmp}/server.log" >&2; die "fixture server did not start"; }
export OCX_VERIFY_FIXTURE_URL_BASE="http://127.0.0.1:${port}"
export OCX_VERIFY_FIXTURE_ROOT="${srv_root}"
export OCX_VERIFY_PLAIN_ERRORS=1
echo "fixture server: ${OCX_VERIFY_FIXTURE_URL_BASE}"

# --- 1: v2.100.22 shape passes ----------------------------------------------

write_npm_tarball "${VERSION}" "${COMMIT}" "$(cat "${good_sums}")"
expect_ok "2.100.22 shape: tag without bump + verified child manifest" \
  "${VERSION}" "${COMMIT}"

# --- 2: one tampered manifest digest fails closed ---------------------------

first="$(head -1 "${good_sums}")"
flip16="$(printf '%s' "${first:16:1}" | tr '0123456789abcdef' '1234567890bcdef')"
tampered="$(printf '%s%s%s\n%s' "${first:0:16}" "${flip16}" "${first:17}" "$(tail -n +2 "${good_sums}")")"
write_npm_tarball "${VERSION}" "${COMMIT}" "${tampered}"
expect_fail "tampered manifest digest" "digest mismatch" "${VERSION}" "${COMMIT}"

# --- 3: swapped digests between two artifacts fail closed --------------------

swap="$(
  python3 - "${good_sums}" <<'PY'
import sys
lines = [l for l in open(sys.argv[1]).read().splitlines() if l]
d0, n0 = lines[0].split()[0], lines[0].split()[1]
d1, n1 = lines[1].split()[0], lines[1].split()[1]
rest = lines[2:]
print("\n".join([f"{d1}  {n0}", f"{d0}  {n1}"] + rest))
PY
)"
write_npm_tarball "${VERSION}" "${COMMIT}" "${swap}"
expect_fail "swapped digests" "digest mismatch" "${VERSION}" "${COMMIT}"

# --- 4: extra manifest entry the release does not publish --------------------

extra="$(cat "${good_sums}"; printf '9999999999999999999999999999999999999999999999999999999999999999  ocx-child-extra\n')"
write_npm_tarball "${VERSION}" "${COMMIT}" "${extra}"
expect_fail "extra manifest entry" "release v${VERSION} publishes" "${VERSION}" "${COMMIT}"

# --- 4b: trailing junk on a line the runtime would drop ----------------------

junk="$(sed '1s/$/  trailing/' "${good_sums}")"
write_npm_tarball "${VERSION}" "${COMMIT}" "${junk}"
expect_fail "trailing junk on a manifest line" "malformed or duplicate" "${VERSION}" "${COMMIT}"

# --- 4c: binary bytes differ from manifest and .sha256 record ----------------

victim="${ASSETS%% *}"
cp "${RELEASE_DL}/${victim}" "${tmp}/victim.bak"
printf 'tampered\n' > "${RELEASE_DL}/${victim}"
write_npm_tarball "${VERSION}" "${COMMIT}" "$(cat "${good_sums}")"
expect_fail "binary differs from its digest" "binary digest mismatch" "${VERSION}" "${COMMIT}"
cp "${tmp}/victim.bak" "${RELEASE_DL}/${victim}"

# --- 5: no manifest in tarball while the release ships ocx-child assets ------

write_npm_tarball "${VERSION}" "${COMMIT}" ""
expect_fail "missing manifest with child assets" "ships no native/ocx-child/SHA256SUMS" \
  "${VERSION}" "${COMMIT}"

# --- 6: unrelated tarball-only file still fails (no generic ignore) ----------

write_npm_tarball "${VERSION}" "${COMMIT}" "$(cat "${good_sums}")"
inject="${tmp}/inject"
rm -rf "${inject}"; mkdir -p "${inject}"
tar -xzf "${NPM_TGZ}" -C "${inject}"
printf 'evil\n' > "${inject}/package/sneaky-extra.js"
tar -czf "${NPM_TGZ}" -C "${inject}" package
expect_fail "unrelated tarball-only file" "missing from tag" "${VERSION}" "${COMMIT}"

# --- 7: legacy shape (no ocx-child assets at all, pre-v2.100.19) passes ------

rm -f "${RELEASE_DL}"/ocx-child-*
write_npm_tarball "${VERSION}" "${COMMIT}" ""
expect_ok "legacy shape without ocx-child assets" "${VERSION}" "${COMMIT}"

# --- 8: npm-only artifacts generated by the newer upstream pack job ---------
write_npm_tarball "${VERSION}" "${COMMIT}" ""
rm -rf "${inject}"; mkdir -p "${inject}"
tar -xzf "${NPM_TGZ}" -C "${inject}"
pack="${inject}/package"
repack() { tar -czf "${NPM_TGZ}" -C "${inject}" package; }
printf '\0asm\1\0\0\0' > "${pack}/native/ocx_core.wasm"
wasm_digest="$(sha256sum "${pack}/native/ocx_core.wasm" | awk '{print $1}')"
printf '{"schemaVersion":1,"version":"%s","commit":"%s","artifacts":[{"id":"core-wasm","path":"native/ocx_core.wasm","size":8,"sha256":"%s","abi":1,"need":"required"}]}\n' \
  "${VERSION}" "${COMMIT}" "${wasm_digest}" > "${pack}/native/native-set.json"
contract() {
  printf '{"schema":1,"version":"%s","buildSha":"%s","engines":["ts"],"reads":{"config":[1,2]},"writes":{"config":2},"rollbackFloor":null}\n' \
    "${VERSION}" "$1" > "${pack}/update-contract.json"
}
contract "${COMMIT}"
repack
expect_ok "npm-only native set and update contract" "${VERSION}" "${COMMIT}"
contract 2222222222222222222222222222222222222222
repack
expect_fail "wrong contract commit" "update contract identity" "${VERSION}" "${COMMIT}"
contract "${COMMIT}"
printf 'tampered' >> "${pack}/native/ocx_core.wasm"
repack
expect_fail "tampered core WASM" "core WASM size or digest" "${VERSION}" "${COMMIT}"
rm "${pack}/native/ocx_core.wasm"
repack
expect_fail "incomplete native set" "incomplete generated release artifacts" "${VERSION}" "${COMMIT}"

echo "ALL TESTS PASSED"
