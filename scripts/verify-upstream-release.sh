#!/usr/bin/env bash
# Fail-closed verification that git tag v<VERSION> @ <COMMIT> is the exact
# source of npm release <VERSION> of @bitkyc08/opencodex.
#
# Usage: verify-upstream-release.sh <version> <commit> [source-dir] [--patch-version]
#
# Normal upstream releases: the tag's package.json declares <version>; the
# check passes on that alone (the guarantee the previous inline checks had).
#
# Upstream sometimes cuts a tag without committing the version bump (v2.100.1,
# v2.100.2: tag package.json said 2.100.0 while npm published 2.100.1/2.100.2).
# For such tags this passes ONLY when the npm tarball of <VERSION> is
# byte-identical to the tag tree for every file except package.json, and
# package.json differs in the version field alone (the tarball's package.json
# must declare <VERSION>). That proves the tag is the code npm published
# without trusting the version string inside the tag.
#
# Since v2.100.19 upstream also packs native/ocx-child/SHA256SUMS into the npm
# tarball at publish time (it is never committed to the tag). That file is the
# runtime's trust anchor for ocx-child cache-fill (CHILD_RELEASE_DIGESTS_PATH):
# the digests of the five per-platform ocx-child builds fetched from the GitHub
# release. It is verified independently against the same release's per-asset
# digests (verify_child_manifest below) instead of being trusted or skipped:
# fewer, more, or mismatching digest lines fail-closed.
#
# [source-dir] reads the tag tree from a local checkout instead of downloading
# it from codeload. --patch-version additionally rewrites <version> into
# [source-dir]/package.json after a successful tarball-equivalence check, so
# the built artifact reports the version npm actually published.
set -euo pipefail

VERSION="${1:?usage: verify-upstream-release.sh <version> <commit> [source-dir] [--patch-version]}"
COMMIT="${2:?missing commit sha}"
SRC=""
PATCH=0
for arg in "${@:3}"; do
  case "${arg}" in
    --patch-version) PATCH=1 ;;
    *) SRC="${arg}" ;;
  esac
done
if [ "${PATCH}" = "1" ] && [ -z "${SRC}" ]; then
  echo "--patch-version requires a source-dir" >&2
  exit 2
fi

UPSTREAM_GIT="https://github.com/lidge-jun/opencodex.git"
NPM_TARBALL="https://registry.npmjs.org/@bitkyc08/opencodex/-/opencodex-${VERSION}.tgz"

die() {
  # The test harness sets OCX_VERIFY_PLAIN_ERRORS=1 so expected-failure
  # scenarios do not spray ::error:: annotations onto the CI run.
  if [ "${OCX_VERIFY_PLAIN_ERRORS:-0}" = "1" ]; then
    echo "error: $*" >&2
  else
    echo "::error::$*" >&2
  fi
  exit 1
}

# Test harness (test/verify-upstream-release.sh): redirect every https URL to
# a loopback fixture server that maps "<host>/<rest>" onto
# "<fixture-root>/<rest>". Production invocation never sets the variable and
# every call site below keeps its real URL unchanged.
if [ -n "${OCX_VERIFY_FIXTURE_URL_BASE:-}" ]; then
  curl() {
    local args=() a
    for a in "$@"; do
      args+=("$(sed -E "s#^https://[^/]+/#${OCX_VERIFY_FIXTURE_URL_BASE}/#" <<< "${a}")")
    done
    command curl "${args[@]}"
  }
  # ls-remote against the upstream repo is answered from the fixture file
  # (OCX_VERIFY_FIXTURE_ROOT): the pinned commit comes back for the peeled
  # pattern, like a lightweight tag.
  git() {
    if [ "${1:-}" = "ls-remote" ] && [ "${2:-}" = "${UPSTREAM_GIT}" ]; then
      local sha
      sha="$(cat "${OCX_VERIFY_FIXTURE_ROOT}/fixture/tag-sha.txt")" || return 1
      printf '%s\trefs/tags/v%s^{}\n' "${sha}" "${VERSION}"
      return 0
    fi
    command git "$@"
  }
fi

# Verify the tarball's native/ocx-child/SHA256SUMS against the GitHub release
# of the same version. The manifest is publish-time (never in the tag) and is
# the runtime trust anchor for ocx-child cache-fill, so it is cross-checked,
# not skipped: the manifest must name exactly the ocx-child builds the runtime
# fills, and every listed digest must equal the release's own
# ocx-child-*.sha256 asset and the SHA-256 of the downloaded binary (fetched
# like upstream's cache-fill fetches them). Anything else fail-closes.
# The ocx-child builds upstream's runtime fills from (CHILD_CACHE_ARTIFACT_FILES
# in src/link/child-binary-cache-fill.mjs). Fixed here instead of listed via
# api.github.com: unauthenticated API calls from shared runners hit 403 rate
# limits, and a new platform must fail closed until reviewed anyway.
CHILD_ARTIFACTS="ocx-child-darwin-arm64 ocx-child-darwin-x64 ocx-child-linux-arm64 ocx-child-linux-x64 ocx-child-windows-x64.exe"

verify_child_manifest() {
  # $1 = tarball manifest path, $2 = scratch dir
  local manifest="$1" scratch="$2"
  [ -s "${manifest}" ] || die "npm tarball native/ocx-child/SHA256SUMS is empty"

  # Names listed in the manifest: exactly "<sha256>  <name>" per line, like the
  # runtime parser (trailing junk would make the runtime drop the entry) ...
  total_lines="$(grep -c . "${manifest}" || true)"
  awk 'NF == 2 && $1 ~ /^[0-9a-f]{64}$/ && $2 ~ /^[^[:space:]\/\\]+$/ { print $2 }' "${manifest}" | LC_ALL=C sort > "${scratch}/manifest-names.txt"
  if [ ! -s "${scratch}/manifest-names.txt" ]; then
    die "npm tarball native/ocx-child/SHA256SUMS has no valid '<sha256>  <name>' lines"
  fi
  # ... with no junk: every non-empty line must parse exactly once (same
  # strictness as the runtime parser, which throws on malformed or duplicate
  # lines).
  if [ "${total_lines}" -ne "$(wc -l < "${scratch}/manifest-names.txt")" ] \
    || [ -n "$(sort "${scratch}/manifest-names.txt" | uniq -d)" ]; then
    die "npm tarball native/ocx-child/SHA256SUMS has malformed or duplicate lines"
  fi
  # ... must be exactly the ocx-child builds the runtime fills.
  printf '%s\n' ${CHILD_ARTIFACTS} | LC_ALL=C sort > "${scratch}/release-names.txt"
  if ! cmp -s "${scratch}/manifest-names.txt" "${scratch}/release-names.txt"; then
    die "native/ocx-child/SHA256SUMS names $(tr '\n' ' ' < "${scratch}/manifest-names.txt"); release v${VERSION} publishes $(tr '\n' ' ' < "${scratch}/release-names.txt")"
  fi
  # Every listed digest must equal both the release's .sha256 record and the
  # SHA-256 of the binary bytes the runtime will download.
  local bad="" base="https://github.com/lidge-jun/opencodex/releases/download/v${VERSION}"
  while IFS= read -r name; do
    digest="$(awk -v n="${name}" '$2 == n { print $1 }' "${manifest}")"
    rel_sum="$(curl -fsSL "${base}/${name}.sha256" | awk 'NR==1 { print $1 }')" \
      || { bad="${bad} ${name}(sha256 asset unreadable)"; continue; }
    if ! printf '%s' "${rel_sum}" | grep -Eq '^[0-9a-f]{64}$'; then
      bad="${bad} ${name}(sha256 asset malformed)"
      continue
    fi
    [ "${rel_sum}" = "${digest}" ] || { bad="${bad} ${name}(digest mismatch)"; continue; }
    curl -fsSL -o "${scratch}/child.bin" "${base}/${name}" \
      || { bad="${bad} ${name}(binary unreadable)"; continue; }
    [ "$(sha256sum "${scratch}/child.bin" | awk '{print $1}')" = "${digest}" ] \
      || bad="${bad} ${name}(binary digest mismatch)"
  done < "${scratch}/manifest-names.txt"
  rm -f "${scratch}/child.bin"
  [ -z "${bad}" ] || die "native/ocx-child/SHA256SUMS does not match release v${VERSION}:${bad}"
  echo "ocx-child manifest verified against $(wc -l < "${scratch}/manifest-names.txt") release binaries"
}

# The tag must exist and resolve to exactly the pinned commit.
tag_sha="$(git ls-remote "${UPSTREAM_GIT}" "refs/tags/v${VERSION}^{}" | awk '{print $1}')"
if [ -z "${tag_sha}" ]; then
  # lightweight tag: ls-remote does not emit a ^{} entry
  tag_sha="$(git ls-remote "${UPSTREAM_GIT}" "refs/tags/v${VERSION}" | awk '{print $1}')"
fi
[ -n "${tag_sha}" ] || die "upstream tag v${VERSION} not found"
[ "${tag_sha}" = "${COMMIT}" ] || die "tag v${VERSION} is ${tag_sha}, expected ${COMMIT}"

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
tag_pkg_tmp="${tmp}/tag-package.json"
# NB: no `curl | node -e 'stdin…'` here — the oven/bun image's node shim does
# not implement flowing stdin into -e, so the JSON is read from a file.
curl -fsSL -o "${tag_pkg_tmp}" "https://raw.githubusercontent.com/lidge-jun/opencodex/v${VERSION}/package.json" \
  || die "cannot read package.json from tag v${VERSION}"
tag_version="$(node -p "require('${tag_pkg_tmp}').version")"

if [ "${tag_version}" = "${VERSION}" ]; then
  echo "verified upstream: v${VERSION} @ ${COMMIT} (tag package.json matches)"
  exit 0
fi

# The tag was cut without committing the version bump: prove the tag tree IS
# the npm release before accepting it.

if [ -n "${SRC}" ]; then
  tree="${SRC}"
else
  curl -fsSL -o "${tmp}/tag.tgz" \
    "https://codeload.github.com/lidge-jun/opencodex/tar.gz/refs/tags/v${VERSION}" \
    || die "cannot download tag v${VERSION} from codeload"
  mkdir -p "${tmp}/tag"
  tar xzf "${tmp}/tag.tgz" -C "${tmp}/tag" --strip-components=1
  tree="${tmp}/tag"
fi
[ -f "${tree}/package.json" ] || die "no package.json in the v${VERSION} tag tree"

curl -fsSL -o "${tmp}/npm.tgz" "${NPM_TARBALL}" || die "npm tarball for ${VERSION} not found"
mkdir -p "${tmp}/npm"
tar xzf "${tmp}/npm.tgz" -C "${tmp}/npm"

npm_version="$(node -p "require('${tmp}/npm/package/package.json').version")"
[ "${npm_version}" = "${VERSION}" ] || die "npm tarball declares ${npm_version}, expected ${VERSION}"

# Every entry the npm tarball ships that the git tag also tracks must be
# byte-identical (package.json is compared structurally below). Entries the
# tarball ships but the tag does not track must be build artifacts — npm
# packages gui/dist and src/generated are generated at publish time, and this
# packaging Dockerfile regenerates both itself, so their absence from the tag
# is expected; native/ocx-child/SHA256SUMS is verified against the GitHub release.
# Validate the npm-only native set and update contract separately. They do not
# enter the source-build image. Any unexpected tarball-only entry still fails.
bad=""
child_manifest=""
if ! tar -tzf "${tmp}/npm.tgz" > "${tmp}/npm-entries"; then
  die "cannot list npm tarball for ${VERSION}"
fi
while IFS= read -r rel; do
  [ -n "${rel}" ] || continue
  [ "${rel}" = "package.json" ] && continue
  if [ ! -e "${tree}/${rel}" ]; then
    case "${rel}" in
      gui/dist/*|src/generated/*) continue ;;
      # Publish-time ocx-child digest manifest: verified against the GitHub
      # release below instead of failing here (see header).
      native/ocx-child/SHA256SUMS) child_manifest="${tmp}/npm/package/${rel}"; continue ;;
      native/native-set.json|native/ocx_core.wasm|update-contract.json) continue ;;
      *) bad="${bad} ${rel}(missing from tag)" ;;
    esac
  elif ! cmp -s "${tmp}/npm/package/${rel}" "${tree}/${rel}"; then
    bad="${bad} ${rel}(differs)"
  fi
done < <(awk '$0 !~ /\/$/ {sub(/^package\//, ""); print}' "${tmp}/npm-entries")

[ -z "${bad}" ] || die "npm tarball ${VERSION} is not the tag v${VERSION}:${bad}"

cat > "${tmp}/verify-generated.cjs" <<'JS'
const fs = require('node:fs');
const { createHash } = require('node:crypto');
const { join } = require('node:path');
const [root, entriesFile, tagPkg, version, commit] = process.argv.slice(2);
const paths = ['native/native-set.json', 'native/ocx_core.wasm', 'update-contract.json'];
const read = (file) => JSON.parse(fs.readFileSync(file, 'utf8'));
const files = read(tagPkg).files || [];
const entries = fs.readFileSync(entriesFile, 'utf8').split('\n');
const counts = paths.map(p => entries.filter(e => e === `package/${p}`).length);
if (!paths.some(p => files.includes(p)) && counts.every(n => n === 0)) process.exit(0);
const check = (ok, message) => { if (!ok) throw new Error(message); };
check(counts.every((n, i) => n === 1 && fs.lstatSync(join(root, paths[i])).isFile()),
  'incomplete generated release artifacts, duplicate entries or non-regular file');
check(read(join(root, 'package.json')).gitHead === commit, 'generated release artifacts require matching npm gitHead');
const [manifestPath, wasmPath, contractPath] = paths.map(p => join(root, p));
const manifest = read(manifestPath);
check(manifest.schemaVersion === 1 && manifest.version === version && manifest.commit === commit &&
  Array.isArray(manifest.artifacts) && manifest.artifacts.length === 1, 'invalid native set identity or artifact count');
const [core] = manifest.artifacts;
check(core.id === 'core-wasm' && core.path === paths[1] && core.abi === 1 && core.need === 'required' &&
  /^[0-9a-f]{64}$/.test(core.sha256), 'invalid core WASM manifest entry');
const wasm = fs.readFileSync(wasmPath);
check(wasm.length === core.size && createHash('sha256').update(wasm).digest('hex') === core.sha256,
  'core WASM size or digest does not match the manifest');
check(wasm.subarray(0, 8).toString('hex') === '0061736d01000000', 'invalid core WASM header');
const contract = read(contractPath);
check(contract.schema === 1 && contract.version === version && contract.buildSha === commit,
  'invalid update contract identity');
const record = value => value !== null && typeof value === 'object' && !Array.isArray(value);
const seq = value => Number.isSafeInteger(value) && value > 0;
check(Array.isArray(contract.engines) && contract.engines.length === 1 && contract.engines[0] === 'ts' &&
  contract.rollbackFloor === null && record(contract.reads) && record(contract.writes), 'invalid update contract format');
const fmt = Object.entries(contract.reads);
check(fmt.length > 0 && fmt.length === Object.keys(contract.writes).length &&
  fmt.every(([key, range]) => Array.isArray(range) && range.length === 2 && range.every(seq) &&
    Object.hasOwn(contract.writes, key) && seq(contract.writes[key]) &&
    range[0] <= contract.writes[key] && contract.writes[key] <= range[1]), 'invalid update contract format ranges');
console.log('verified npm-only native set and update contract');
JS
node "${tmp}/verify-generated.cjs" "${tmp}/npm/package" "${tmp}/npm-entries" "${tree}/package.json" "${VERSION}" "${COMMIT}" \
  || die "invalid generated npm release artifacts for ${VERSION}"

# The publish-time ocx-child manifest is checked against the release it came
# from: presence in the tarball, exact build set, and per-binary digests.
if [ -n "${child_manifest}" ]; then
  verify_child_manifest "${child_manifest}" "${tmp}"
else
  # The release publishes ocx-child builds but the tarball ships no manifest:
  # the runtime would refuse every cache-fill, so fail-closed.
  first_child="${CHILD_ARTIFACTS%% *}"
  if curl -fsSL -o /dev/null "https://github.com/lidge-jun/opencodex/releases/download/v${VERSION}/${first_child}.sha256" 2>/dev/null; then
    die "release v${VERSION} publishes ocx-child assets but the npm tarball ships no native/ocx-child/SHA256SUMS"
  fi
fi

# npm stamps package.json with gitHead at publish time; when present it MUST
# equal the pinned commit — independent proof the tarball came from this tag.
githead="$(node -p "require('${tmp}/npm/package/package.json').gitHead || ''")"
[ -z "${githead}" ] || [ "${githead}" = "${COMMIT}" ] \
  || die "npm tarball gitHead is ${githead}, expected ${COMMIT}"

# NB: the JS lives in a file — the oven/bun node shim does not run scripts
# from stdin (`node -`).
cmp_js="${tmp}/compare-package-json.js"
cat > "${cmp_js}" <<'JS'
const fs = require("fs");
const read = (p) => JSON.parse(fs.readFileSync(p, "utf8"));
// canonical form: recursively key-sorted, version and npm's gitHead stamp removed
const canon = (v) => {
  if (Array.isArray(v)) return v.map(canon);
  if (v && typeof v === "object") {
    const o = {};
    for (const k of Object.keys(v).sort()) {
      if (k === "version" || k === "gitHead") continue;
      o[k] = canon(v[k]);
    }
    return o;
  }
  return v;
};
const [tagPkg, npmPkg, version] = process.argv.slice(2);
if (JSON.stringify(canon(read(tagPkg))) !== JSON.stringify(canon(read(npmPkg)))) {
  console.error("::error::package.json differs from the npm tarball beyond the version/gitHead fields");
  process.exit(1);
}
if (process.env.PATCH === "1") {
  const pkg = read(tagPkg);
  pkg.version = version;
  fs.writeFileSync(tagPkg, JSON.stringify(pkg, null, 2) + "\n");
  console.log(`patched ${tagPkg} version to ${version} (verified against the npm tarball)`);
}
JS
PATCH="${PATCH}" node "${cmp_js}" "${tree}/package.json" "${tmp}/npm/package/package.json" "${VERSION}"

echo "verified upstream: v${VERSION} @ ${COMMIT} (tag package.json says ${tag_version}; npm ${VERSION} tarball is otherwise byte-identical)"
