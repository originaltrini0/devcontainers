#!/usr/bin/env bash
# Keep the release version in lockstep across feature manifests, template
# refs, and the README. Tool pins are NOT touched here — Renovate owns those.
#
# Usage:
#   bump-version.sh X.Y.Z       rewrite all owned refs to X.Y.Z (then commit+tag)
#   bump-version.sh --check     pins + lock digests (CI, and the tag-time gate)
#   bump-version.sh --check-pins  version strings only; no registry access
#   bump-version.sh --check-locks lock digests agree with the registry
#   bump-version.sh --lock-fix    rewrite template locks from each template's
#                                 effective feature refs + published digests
#                                 (release.yml runs this post-publish on main)
#
# Lock model: template lock keys may lag the release line by one publish
# cycle, and that is safe — a devcontainer CLI never matches a lock key to a
# different feature ref, so a stale key just re-resolves. The invariant that
# protects users is that every recorded digest IS the registry manifest
# digest for that exact key, so old bytes can never ride a new ref (the
# common:1.0.10 -> 1.0.0 bytes that shipped the 2026-11 Kilo TLS outage) and
# an unpublished key fails closed. At tag time the new version is NOT yet
# published (features publish is gated by meta), so the tag gate must not
# require lock keys to name that version: it requires pin agreement
# (--check-pins, which ignores lockfiles) and digest truthfulness of the
# committed locks (--check-locks). After publish, --lock-fix re-keys each
# lock to the template's effective refs (via devcontainer read-configuration,
# never via comments-stripping hacks) so the lag is exactly one cycle.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

# Feature names come from the manifests themselves, so a new feature needs no
# edit here. Deriving them from the same glob the manifest loop uses keeps
# the two in lockstep, and the whitelist keeps them safe to splice into the
# alternations below (unescaped metachars silently widen the regex).
FEATURE_NAMES="$(
  find src -mindepth 2 -maxdepth 2 -name devcontainer-feature.json \
    | sed -E 's#^src/([^/]+)/.*#\1#' | LC_ALL=C sort -u
)"
[ -n "$FEATURE_NAMES" ] || { echo "no feature manifests found under src/" >&2; exit 1; }
if printf '%s\n' "$FEATURE_NAMES" | grep -qvE '^[a-z0-9][a-z0-9-]*$'; then
  echo "feature directory names must match [a-z0-9][a-z0-9-]*" >&2; exit 2
fi
FEATURE_RE="$(printf '%s\n' "$FEATURE_NAMES" | paste -sd'|' -)"
# Matches ghcr.io/originaltrini0/devcontainers/<name>:<X.Y.Z> in any file.
REF_RE="(ghcr\.io/originaltrini0/devcontainers/(${FEATURE_RE}|python|go):)[0-9]+\.[0-9]+\.[0-9]+"
# POSIX ERE only: macOS regcomp has no GNU \d, and `=~` uses it on macOS.
VER_RE='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'

VERSION=''

require_buildx() {
  command -v docker >/dev/null 2>&1 \
    && docker buildx version >/dev/null 2>&1 \
    || { echo "$1 needs docker + buildx (registry digest lookup)" >&2; exit 2; }
}

registry_digest() { # <full ref> -> manifest digest, empty when unresolvable
  local d
  for _ in 1 2 3; do # bounded retries: transient network != unpublished
    d="$(docker buildx imagetools inspect "$1" \
      --format '{{.Manifest.Digest}}' 2>/dev/null || true)"
    [ -n "$d" ] && { printf '%s' "$d"; return; }
    sleep 2
  done
}

published_version() { # <full ref> -> version the published manifest declares
  docker buildx imagetools inspect "$1" \
    --raw 2>/dev/null \
    | jq -r '.annotations["dev.containers.metadata"] | fromjson | .version' 2>/dev/null || true
}

check_pins() {
  VERSION=''
  local fail=0 v
  for f in src/*/devcontainer-feature.json; do
    v="$(jq -r '.version' "$f")"
    if [ -z "$VERSION" ]; then VERSION="$v"; elif [ "$VERSION" != "$v" ]; then
      echo "drift: $f version $v != $VERSION" >&2; fail=1
    fi
  done
  [ -n "$VERSION" ] || { echo "no feature manifests found" >&2; return 1; }
  # Template image refs for python/go must match the same release line.
  # Lockfiles are excluded: their keys legitimately lag the release line, and
  # scanning them would put the chicken-and-egg back into the tag gate.
  while IFS= read -r ref; do
    v="${ref##*:}"
    if [ "$v" != "$VERSION" ]; then
      echo "drift: template image ref $ref != feature version $VERSION" >&2; fail=1
    fi
  done < <(grep -rhoE --exclude=devcontainer-lock.json 'ghcr\.io/originaltrini0/devcontainers/(python|go):[0-9]+\.[0-9]+\.[0-9]+' templates/ || true)
  # Feature refs must too.
  while IFS= read -r ref; do
    v="${ref##*:}"
    if [ "$v" != "$VERSION" ]; then
      echo "drift: template feature ref $ref != feature version $VERSION" >&2; fail=1
    fi
  done < <(grep -rhoE --exclude=devcontainer-lock.json "ghcr\.io/originaltrini0/devcontainers/(${FEATURE_RE}):[0-9]+\.[0-9]+\.[0-9]+" templates/ README.md || true)
  # Manifest option defaults must equal the installer's own :- fallbacks.
  # The devcontainer CLI materializes these defaults into OPTIONS, and
  # option_value prefers OPTIONS over the fallback — stale defaults silently
  # reinstall old binaries no matter what install.sh pins (k8s-tools 1.0.11).
  local script
  for f in src/*/devcontainer-feature.json; do
    name="$(basename "$(dirname "$f")")"
    script="scripts/install-${name}.sh"
    [ -e "$script" ] || script="scripts/install-${name}-tools.sh"
    [ -e "$script" ] || continue
    while IFS=$'\t' read -r key default; do
      line="$(grep -m1 -E "option_value \"\\\$opts\" ${key} \"\\\$\{[A-Z_]+:-" "$script" || true)"
      [ -n "$line" ] || continue
      fallback="${line#*:-}"
      fallback="${fallback%%\}*}"
      if [ "$default" != "$fallback" ]; then
        echo "drift: $f option $key default $default != installer fallback $fallback" >&2; fail=1
      fi
      # Same agreement is required in the feature test's hardcoded fallbacks:
      # the test container has no src/ access, so its literals are the only
      # pin when no option env is injected.
      [ -e "test/${name}/test.sh" ] || continue
      ukey="$(printf '%s' "$key" | tr '[:lower:]' '[:upper:]')"
      tline="$(grep -m1 -E "\\$\{${ukey}:-" "test/${name}/test.sh" || true)"
      [ -n "$tline" ] || continue
      tfallback="${tline#*:-}"
      tfallback="${tfallback%%\}*}"
      if [ "$default" != "$tfallback" ]; then
        echo "drift: test/${name}/test.sh ${ukey} fallback $tfallback != manifest default $default" >&2; fail=1
      fi
    done < <(jq -r '.options // {} | to_entries[]
      | select(.value | type == "object") | [.key, .value.default // ""] | @tsv' "$f")
  done
  return "$fail"
}

check_locks() {
  local fail=0 f key version resolved integrity tag digest pv rows
  for f in templates/*/.devcontainer/devcontainer-lock.json; do
    [ -e "$f" ] || continue
    # A jq failure or an empty entry list must read as drift, not as success:
    # process substitution would silently skip the loop, so parse into a var.
    rows="$(jq -r '.features | to_entries[]
      | [.key, .value.version, .value.resolved, .value.integrity] | @tsv' "$f" 2>/dev/null)" \
      || { echo "drift: $f is not parseable JSON/features" >&2; fail=1; continue; }
    [ -n "$rows" ] || { echo "drift: $f has no feature entries" >&2; fail=1; continue; }
    while IFS=$'\t' read -r key version resolved integrity; do
      tag="${key##*:}"
      [ "$version" = "$tag" ] \
        || { echo "drift: $f records version $version for key $key" >&2; fail=1; }
      digest="$(registry_digest "$key")"
      if [ -z "$digest" ]; then
        echo "drift: $key (in $f) is not resolvable in ghcr" >&2; fail=1; continue
      fi
      pv="$(published_version "$key")"
      [ "$pv" = "$tag" ] || { echo "drift: published $key declares version ${pv:-<unparsable>}, not $tag" >&2; fail=1; }
      if [ "$integrity" != "$digest" ] || [ "$resolved" != "${key%:*}@${digest}" ]; then
        echo "drift: $f records $integrity for $key but the published digest is $digest" >&2; fail=1
      fi
    done <<< "$rows"
  done
  return "$fail"
}

lock_fix() {
  command -v devcontainer >/dev/null 2>&1 \
    || { echo "--lock-fix needs @devcontainers/cli to read effective refs" >&2; return 1; }
  local dir cfg f new old key tag digest pv refs tmp
  for dir in templates/*/.devcontainer; do
    [ -e "$dir/devcontainer.json" ] || continue
    cfg="$dir/devcontainer.json"
    # read-configuration is the only parser that agrees with what a user gets:
    # it ignores commented-out example refs and merges inherited config.
    refs="$(devcontainer read-configuration --workspace-folder "${dir%/.devcontainer}" \
      2>/dev/null \
      | jq -r '(.configuration.features // {}) | keys[] | select(test("^ghcr\\.io/originaltrini0/devcontainers/"))' \
      | LC_ALL=C sort -u)" || refs=''
    [ -n "$refs" ] || { echo "--lock-fix: no resolvable org feature refs in $cfg" >&2; return 1; }
    new='{"features":{}}'
    while IFS= read -r key; do
      tag="${key##*:}"
      digest="$(registry_digest "$key")"
      [ -n "$digest" ] \
        || { echo "--lock-fix: cannot resolve $key (unpublished?); leaving ${dir#/} untouched" >&2; return 1; }
      pv="$(published_version "$key")"
      [ "$pv" = "$tag" ] \
        || { echo "--lock-fix: refusing $key: manifest declares ${pv:-<unparsable>}" >&2; return 1; }
      new="$(jq --arg k "$key" --arg d "$digest" --arg v "$tag" --arg r "${key%:*}" \
        '.features[$k] = {version: $v, resolved: ($r + "@" + $d), integrity: $d}' <<<"$new")"
    done <<<"$refs"
    f="$dir/devcontainer-lock.json"
    old=""
    [ -e "$f" ] && old="$(jq -S . "$f" 2>/dev/null | tr -d '[:space:]' || true)"
    if [ "$old" != "$(jq -S . <<<"$new" | tr -d '[:space:]')" ]; then
      tmp="$f.lockfix.tmp"
      jq . <<<"$new" > "$tmp" && mv "$tmp" "$f"
      echo "--lock-fix: refreshed $f"
    fi
  done
}

case "${1:-}" in
  --check)
    fail=0
    check_pins || fail=1
    require_buildx --check
    check_locks || fail=1
    [ "$fail" = 0 ] && echo "bump-version.sh: consistent at $VERSION"
    exit "$fail"
    ;;
  --check-pins)
    if check_pins; then echo "bump-version.sh: pins consistent at $VERSION"; else exit 1; fi
    ;;
  --check-locks)
    require_buildx --check-locks
    if check_locks; then echo "bump-version.sh: lock digests verified against ghcr"; else exit 1; fi
    ;;
  --lock-fix)
    require_buildx --lock-fix
    lock_fix
    echo "bump-version.sh: lockfiles match published digests"
    ;;
  "")
    echo "usage: bump-version.sh X.Y.Z | --check | --check-pins | --check-locks | --lock-fix" >&2
    exit 2
    ;;
  *)
    version="${1:-}"
    [[ "$version" =~ $VER_RE ]] \
      || { echo "usage: bump-version.sh X.Y.Z | --check | --check-pins | --check-locks | --lock-fix" >&2; exit 2; }

    # Never move a release line backwards; tags are the publish trigger.
    if git tag -l 'v*' | grep -qx "v$version"; then
      echo "tag v$version already exists" >&2; exit 1
    fi
    # sort -V is GNU-only; this script is macOS-aware (see REF_RE note).
    latest="$(git tag -l 'v*' | sed 's/^v//' | sort -t. -k1,1n -k2,2n -k3,3n | tail -n1 || true)"
    if [ -n "$latest" ] && [ "$(printf '%s\n%s\n' "$version" "$latest" | sort -t. -k1,1n -k2,2n -k3,3n | head -n1)" = "$version" ]; then
      echo "$version must be greater than the current tag v$latest" >&2; exit 1
    fi

    # Pins only: lock keys legitimately lag the release line (see header), and
    # the registry cannot be consulted for a version that is not published.
    check_pins || echo "bump-version.sh: overwriting an inconsistent state" >&2

    # BSD sed takes -i's suffix positionally; temp+mv is portable to macOS.
    in_place() { # <sed-script> <file>
      sed -E "$1" "$2" > "$2.bump.tmp" && mv "$2.bump.tmp" "$2"
    }
    for f in src/*/devcontainer-feature.json; do
      in_place "s/\"version\": \"[0-9]+\.[0-9]+\.[0-9]+\"/\"version\": \"$version\"/" "$f"
    done
    # Lockfiles are deliberately NOT rewritten here: sed can only fake the
    # key, never the digest, and a half-rewritten lock is exactly the drift
    # that shipped stale feature bytes. release.yml refreshes locks via
    # --lock-fix (re-keyed from effective refs) once the tags are published.
    { grep -rlE "$REF_RE" templates README.md || true; } | { grep -v '/devcontainer-lock\.json$' || true; } | while IFS= read -r f; do
      in_place "s#$REF_RE#\1$version#g" "$f"
    done

    cat <<EOF

Version line is now $version. Release checklist:
  1. git add -A && git commit -m "release: $version" && git tag v$version
  2. git push && git push origin v$version
     CI publishes features/images, then commits refreshed template lockfiles
     to main (chore(release)) via bump-version.sh --lock-fix. No manual
     'devcontainer up' on this repo.
  3. Project repos: after the tags publish, bump exact pins and refresh their
     own lockfiles (devcontainer up / upgrade), then validate-projects.sh.
  4. First release of a NEW package (go, k8s-tools): toggle its GHCR
     visibility to public in the org settings UI — workflow-created packages
     default to private.
  Rollback: revert project refs to the previous exact tag + lockfile.
EOF
    ;;
esac
