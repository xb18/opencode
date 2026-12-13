#!/usr/bin/env bash
# engine-feed.sh: plans, resolves CEF, and publishes sidecar engine manifests on opencode.ai/update.
#   engine-feed.sh --plan <browser|office>
#   engine-feed.sh --resolve-cef <platform>-cef --cef-version <X.Y.Z> [--download <dest>]
#   engine-feed.sh --publish <browser|office> <artifacts-dir>
. "$(dirname "$0")/lib.sh"

readonly BROWSER_INDEX_URL="${OPENCODE_BROWSER_ENGINE_INDEX_URL:-https://opencode.ai/update/api/latest/browser-engine/opencode}"
readonly OFFICE_INDEX_URL="${OPENCODE_OFFICE_ENGINE_INDEX_URL:-https://opencode.ai/update/api/latest/office-engine/opencode}"
readonly ARCH_TARGETS=(windows-x64 windows-arm64 macos-arm64 macos-x64 linux-x64 linux-arm64)
readonly CEF_TARGETS=(windows-x64-cef windows-arm64-cef macos-arm64-cef macos-x64-cef linux-x64-cef linux-arm64-cef)
readonly ARCH_JSON='["windows-x64","windows-arm64","macos-arm64","macos-x64","linux-x64","linux-arm64"]'
readonly CEF_JSON='["windows-x64-cef","windows-arm64-cef","macos-arm64-cef","macos-x64-cef","linux-x64-cef","linux-arm64-cef"]'
readonly WRAPPER_JSON='["windows-x64-wrapper","windows-arm64-wrapper","macos-arm64-wrapper","macos-x64-wrapper","linux-x64-wrapper","linux-arm64-wrapper"]'

# Shared jq library mirroring Rust Version::parse (trim, split '.'/'-', u32 with '+'/leading zeros)
# and collect_revoked_versions fail-closed validation.
readonly JQ_VER_LIB='
  def parse_u32:
    if type != "string" or (test("^\\+?[0-9]+$") | not) then null
    else sub("^\\+"; "") | sub("^0+"; "") | (if . == "" then "0" else . end)
      | if length > 10 then null else tonumber | if . <= 4294967295 then . else null end end end;
  def parse_ver:
    if type != "string" then null
    else gsub("^[ \\t\\r\\n]+|[ \\t\\r\\n]+$"; "") | split("[.-]"; "")
      | if length != 4 then null else map(parse_u32) | if any(. == null) then null else . end end end;
  def norm_ver: parse_ver | if . == null then null else "\(.[0]).\(.[1]).\(.[2])-\(.[3])" end;
  def ver_prefix: parse_ver | if . == null then null else "\(.[0]).\(.[1]).\(.[2])" end;
  def norm_cef:
    if type != "string" then null
    else gsub("^[ \\t\\r\\n]+|[ \\t\\r\\n]+$"; "") | split(".")
      | if length != 3 then null else map(parse_u32) | if any(. == null) then null else "\(.[0]).\(.[1]).\(.[2])" end end end;
  def slot_ok($obj; $k): ($obj | has($k) | not) or (($obj[$k] | type == "array") and ($obj[$k] | all(type == "string")));
  def valid_rev_slots:
    slot_ok(.metadata; "revoked_versions") and slot_ok(.metadata; "revokedVersions")
    and slot_ok(.; "revoked_versions") and slot_ok(.; "revokedVersions");
  def valid_envelope:
    type == "object" and (.version | type == "string") and (.metadata | type == "object")
    and (.metadata.targets | type == "object") and valid_rev_slots;
  def revoked_raw:
    [(.metadata.revoked_versions // []), (.metadata.revokedVersions // []), (.revoked_versions // []), (.revokedVersions // [])] | add;
  def revoked_norm: [revoked_raw[] | norm_ver | select(. != null)] | unique;
  def is_revoked($raw; $rraw; $rnorm):
    ($rraw | index($raw) != null) or (($raw | norm_ver) as $nv | $nv != null and ($rnorm | index($nv) != null));
  def valid_target($targets; $k):
    ($targets | type == "object") and ($targets[$k] | type == "object")
    and ($targets[$k].url | type == "string") and ($targets[$k].url | test("^(https://|http://127\\.0\\.0\\.1:)"))
    and ($targets[$k].size | type == "number") and ($targets[$k].size > 0) and ($targets[$k].size == ($targets[$k].size | floor))
    and ($targets[$k].sha256 | type == "string") and ($targets[$k].sha256 | test("^[0-9a-f]{64}$"));
  def valid_cef_targets($targets; $cef):
    all('"$CEF_JSON"'[]; valid_target($targets; .) and ($targets[.].url | contains("OpenCode-Browser-CEF-\($cef)-")));
  def entries:
    [{version: .version, targets: .metadata.targets}]
    + ((.metadata.history // []) | if type == "array" then map(select(type == "object" and (.version | type == "string") and (.targets | type == "object"))) else [] end);
'

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fetch_index() {
  curl -sS --retry 3 --connect-timeout 15 --max-time 30 -w '%{http_code}' "$1" -o "$2" ||
    die "Could not fetch engine index $1"
}

cmd_plan() {
  local kind=${1:-} repo idx="$work/index.json" status url rev
  repo=$(cd "$release_dir/../.." && pwd)
  case "$kind" in
    browser)
      cef_version=$(tr -d '\r' < "$repo/packages/desktop/apps/browser-engine/Cargo.lock" |
        awk '/^name = "cef-dll-sys"$/{f=1;next} f && /^version = /{sub(/^version = "[^+]*\+/, ""); sub(/"$/, ""); print; exit}')
      rev=$(tr -d '\r' < "$repo/packages/desktop/crates/browser-pane/src/installer.rs" |
        sed -n 's/^pub const ENGINE_REVISION: u32 = \([0-9][0-9]*\);$/\1/p')
      [[ "$cef_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$rev" =~ ^[0-9]+$ ]] || die "Could not parse browser engine version"
      version="$cef_version.$rev" release_version="$cef_version-$rev" url=$BROWSER_INDEX_URL
      ;;
    office)
      bo_version=$(tr -d '\r' < "$repo/packages/desktop/apps/office-engine/Cargo.lock" |
        awk '/^name = "betteroffice-opc"$/{f=1;next} f && /^version = /{sub(/^version = "/, ""); sub(/"$/, ""); print; exit}')
      rev=$(tr -d '\r' < "$repo/packages/desktop/features/office/src/engine/installer.rs" |
        sed -n 's/^pub const OFFICE_ENGINE_REVISION: u32 = \([0-9][0-9]*\);$/\1/p')
      [[ "$bo_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$rev" =~ ^[0-9]+$ ]] || die "Could not parse office engine version"
      version="$bo_version.$rev" release_version="$bo_version-$rev" url=$OFFICE_INDEX_URL
      ;;
    *) die "Usage: engine-feed.sh --plan <browser|office>" ;;
  esac
  status=$(fetch_index "$url" "$idx")
  if [ "$status" = 404 ]; then
    echo "build=true"
    [ "$kind" != browser ] || { echo "build_cef=true"; echo "cef_version=$cef_version"; }
    echo "version=$version"
    echo "release_version=$release_version"
    return
  fi
  [ "$status" = 200 ] || die "Engine index $url returned HTTP $status"
  jq -e "$JQ_VER_LIB valid_envelope" "$idx" > /dev/null || die "Invalid engine index JSON from $url"

  if [ "$kind" = browser ]; then
    jq -r --arg want "$release_version" --arg cef "$cef_version" "$JQ_VER_LIB"'
      revoked_raw as $rraw | revoked_norm as $rnorm | ($want | norm_ver) as $wn | ($cef | norm_cef) as $cn
      | [entries[] | select(is_revoked(.version; $rraw; $rnorm) | not)] as $live
      | ($live | any(.targets as $t | (.version | norm_ver) == $wn and valid_cef_targets($t; $cef)
          and all('"$WRAPPER_JSON"'[]; valid_target($t; .)) and all('"$ARCH_JSON"'[]; valid_target($t; .)))) as $complete
      | ($live | any((.version | ver_prefix) == $cn and valid_cef_targets(.targets; $cef))) as $cef_ok
      | "build=\(if $complete then "false" else "true" end)",
        "build_cef=\(if $complete or $cef_ok then "false" else "true" end)"
    ' "$idx" | tr -d '\r'
    echo "cef_version=$cef_version"
  else
    jq -r --arg want "$release_version" "$JQ_VER_LIB"'
      revoked_raw as $rraw | revoked_norm as $rnorm | ($want | norm_ver) as $wn
      | [entries[] | select(is_revoked(.version; $rraw; $rnorm) | not)] as $live
      | ($live | any(.targets as $t | (.version | norm_ver) == $wn and all('"$ARCH_JSON"'[]; valid_target($t; .)))) as $complete
      | "build=\(if $complete then "false" else "true" end)"
    ' "$idx" | tr -d '\r'
  fi
  echo "version=$version"
  echo "release_version=$release_version"
}

cmd_resolve_cef() {
  local target=${1:-} cef_ver="" download="" idx="$work/index.json" status entry url expected_size expected_sha
  shift || true
  while [ $# -gt 0 ]; do
    case "$1" in
      --cef-version) cef_ver=${2:-}; shift 2 ;;
      --download) download=${2:-}; shift 2 ;;
      *) die "Unknown --resolve-cef option: $1" ;;
    esac
  done
  printf '%s\n' "${CEF_TARGETS[@]}" | grep -Fxq "$target" || die "Invalid CEF target '$target'"
  [[ "$cef_ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Invalid --cef-version '$cef_ver'"

  status=$(fetch_index "$BROWSER_INDEX_URL" "$idx")
  [ "$status" = 200 ] || die "Could not resolve CEF $cef_ver: $BROWSER_INDEX_URL returned HTTP $status"
  entry=$(jq -e --arg t "$target" --arg cef "$cef_ver" "$JQ_VER_LIB"'
    (if valid_envelope then . else error("invalid envelope") end)
    | revoked_raw as $rraw | revoked_norm as $rnorm | ($cef | norm_cef) as $cn
    | ([entries[] | select((is_revoked(.version; $rraw; $rnorm) | not)
        and (.version | ver_prefix) == $cn and valid_cef_targets(.targets; $cef))] | first) as $e
    | if $e == null then error("no non-revoked CEF entry") else $e.targets[$t] end
    | select(.url | test("^(https://opencode\\.ai/files/|http://127\\.0\\.0\\.1:)"))
  ' "$idx") || die "No trusted non-revoked '$target' entry for CEF $cef_ver in $BROWSER_INDEX_URL"

  if [ -n "$download" ]; then
    download=$(posix "$download")
    url=$(jq -er '.url' <<< "$entry" | tr -d '\r')
    expected_size=$(jq -er '.size' <<< "$entry" | tr -d '\r')
    expected_sha=$(jq -er '.sha256' <<< "$entry" | tr -d '\r')
    mkdir -p "$(dirname "$download")"
    curl -fsSL --retry 3 --connect-timeout 15 --max-time 300 -o "$download.part" "$url" ||
      die "Failed to download CEF archive $url"
    [ "$(size "$download.part")" = "$expected_size" ] || die "CEF archive size mismatch for $target"
    [ "$(sha256 "$download.part" | cut -c1-64)" = "$expected_sha" ] || die "CEF archive sha256 mismatch for $target"
    mv -f "$download.part" "$download"
  fi
  printf '%s\n' "$entry"
}

find_archive() {
  local -a matches=()
  while IFS= read -r p; do [ -n "$p" ] && matches+=("$p"); done < <(find "$1" -maxdepth 2 -type f -name "$2" | LC_ALL=C sort)
  [ "${#matches[@]}" = 1 ] || die "Expected exactly 1 file named '$2' under $1 (found ${#matches[@]})"
  printf '%s' "${matches[0]}"
}

cmd_publish() {
  local kind=${1:-} in_dir=${2:-} url artifact_name release_ver idx="$work/index.json" status
  local history='[]' revoked='[]' files targets cef_targets metadata t ext f
  [ -n "$in_dir" ] || die "Usage: engine-feed.sh --publish <browser|office> <artifacts-dir>"
  in_dir=$(posix "$in_dir")

  case "$kind" in
    browser)
      url=$BROWSER_INDEX_URL artifact_name=browser-engine release_ver=${BROWSER_RELEASE_VERSION:-}
      [[ "${CEF_VERSION:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "${BROWSER_VERSION:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ && "$release_ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+$ ]] ||
        die "Invalid browser publish version env vars"
      ;;
    office)
      url=$OFFICE_INDEX_URL artifact_name=office-engine release_ver=${OFFICE_RELEASE_VERSION:-}
      [[ "${OFFICE_VERSION:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ && "$release_ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+$ ]] ||
        die "Invalid office publish version env vars"
      ;;
    *) die "Usage: engine-feed.sh --publish <browser|office> <artifacts-dir>" ;;
  esac

  status=$(fetch_index "$url" "$idx")
  if [ "$status" = 200 ]; then
    jq -e "$JQ_VER_LIB valid_envelope" "$idx" > /dev/null || die "Invalid live index JSON from $url"
    history=$(jq -e --arg cur "$release_ver" "$JQ_VER_LIB"'
      ($cur | norm_ver) as $cn
      | reduce entries[] as $e ({seen: [], out: []};
          ($e.version | norm_ver // $e.version) as $k
          | if $e.version == $cur or ($cn != null and $k == $cn) or (.seen | index($k) != null) then .
            else {seen: (.seen + [$k]), out: (.out + [{version: $e.version, targets: $e.targets}])} end)
      | .out[:16]
    ' "$idx") || die "Failed to extract metadata.history from $url"
    revoked=$(jq -e "$JQ_VER_LIB"'
      (if valid_rev_slots then . else error("invalid revoked_versions") end) | [revoked_raw[] | (norm_ver // .)] | unique
    ' "$idx") || die "Failed to extract revoked_versions from $url"
  elif [ "$status" != 404 ]; then
    die "Live index $url returned HTTP $status"
  fi

  local -a archives=() map_pairs=()
  for t in "${ARCH_TARGETS[@]}"; do
    case "$t" in macos-*) ext=zip ;; *) ext=tar.zst ;; esac
    if [ "$kind" = browser ]; then
      f=$(find_archive "$in_dir" "OpenCode-Browser-Engine-Wrapper-$BROWSER_VERSION-$t.$ext")
      archives+=("$f"); map_pairs+=("$t-wrapper=$(basename "$f")")
      f=$(find_archive "$in_dir" "OpenCode-Browser-Engine-$BROWSER_VERSION-$t.$ext")
      archives+=("$f"); map_pairs+=("$t=$(basename "$f")")
      if [ "${BUILD_CEF:-false}" = true ]; then
        f=$(find_archive "$in_dir" "OpenCode-Browser-CEF-$CEF_VERSION-$t.$ext")
        archives+=("$f"); map_pairs+=("$t-cef=$(basename "$f")")
      fi
    else
      f=$(find_archive "$in_dir" "OpenCode-Office-Engine-$OFFICE_VERSION-$t.$ext")
      archives+=("$f"); map_pairs+=("$t=$(basename "$f")")
    fi
  done

  files=$(OPENCODE_VERSION="$release_ver" upload_files "${archives[@]}")
  targets=$(printf '%s\n' "${map_pairs[@]}" | jq -Rn --argjson files "$files" '
    [inputs | select(length > 0) | split("=") | {(.[0]): ($files[.[1]] // error("missing uploaded file " + .[1]))}] | add
  ')

  if [ "$kind" = browser ] && [ "${BUILD_CEF:-false}" != true ]; then
    [ "$status" = 200 ] || die "BUILD_CEF=false requires a live HTTP 200 browser-engine index"
    cef_targets=$(jq -e --arg cef "$CEF_VERSION" "$JQ_VER_LIB"'
      revoked_raw as $rraw | revoked_norm as $rnorm | ($cef | norm_cef) as $cn
      | ([entries[] | select((is_revoked(.version; $rraw; $rnorm) | not)
          and (.version | ver_prefix) == $cn and valid_cef_targets(.targets; $cef))] | first) as $e
      | if $e == null then error("missing non-revoked CEF") else $e.targets end
      | with_entries(select(.key | endswith("-cef")))
      | select(all(.[]; .url | test("^(https://opencode\\.ai/files/|http://127\\.0\\.0\\.1:)")))
    ' "$idx") || die "Could not reuse non-revoked CEF $CEF_VERSION targets from $url"
    targets=$(jq -n --argjson a "$targets" --argjson b "$cef_targets" '$a + $b')
  fi

  if [ "$kind" = browser ]; then
    jq -e --arg cef "$CEF_VERSION" "$JQ_VER_LIB"'
      . as $t | valid_cef_targets($t; $cef) and all('"$WRAPPER_JSON"'[]; valid_target($t; .)) and all('"$ARCH_JSON"'[]; valid_target($t; .))
    ' <<< "$targets" > /dev/null || die "Assembled browser-engine targets incomplete"
  else
    jq -e "$JQ_VER_LIB"' . as $t | all('"$ARCH_JSON"'[]; valid_target($t; .))' <<< "$targets" > /dev/null ||
      die "Assembled office-engine targets incomplete"
  fi

  metadata=$(jq -n --arg notes_url "https://github.com/anomalyco/opencode" \
    --argjson targets "$targets" --argjson history "$history" --argjson revoked "$revoked" \
    '{notes_url: $notes_url, targets: $targets, history: $history, revoked_versions: $revoked}')
  OPENCODE_CHANNEL=latest OPENCODE_VERSION="$release_ver" publish_update "$artifact_name" opencode "$metadata"
}

case "${1:-}" in
  --plan) shift; cmd_plan "$@" ;;
  --resolve-cef) shift; cmd_resolve_cef "$@" ;;
  --publish) shift; cmd_publish "$@" ;;
  *) die "Usage: engine-feed.sh --plan <browser|office> | --resolve-cef <target> --cef-version <X.Y.Z> [--download <path>] | --publish <browser|office> <dir>" ;;
esac