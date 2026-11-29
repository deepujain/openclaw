#!/usr/bin/env bash
set -euo pipefail
umask 022
base=943da73f9b0c4c2191eb466b913883033ea5d381
tree=fa97e9bb8b06fcd25743d57272c9b72fd0c40ea6
repo="$RUNNER_TEMP/upstream-public.git"
seed="$RUNNER_TEMP/public-base-seed"
url=https://github.com/openclaw/openclaw.git
test "$RUNNER_ENVIRONMENT" = github-hosted
test -d "$RUNNER_TEMP/public-git-home" && test ! -L "$RUNNER_TEMP/public-git-home"
test ! -e "$repo" && test ! -e "$seed"
git=(env -i PATH=/usr/bin:/bin HOME="$RUNNER_TEMP/public-git-home" LC_ALL=C
     GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 GIT_ALLOW_PROTOCOL=https
     /usr/bin/git -c credential.helper= -c core.hooksPath=/dev/null -c gc.auto=0
     -c http.followRedirects=false -c http.maxRetries=2)
"${git[@]}" init --bare -q --template= "$repo"
log="$RUNNER_TEMP/public-git-fetch.log"
for attempt in 1 2 3; do
  if "${git[@]}" --git-dir="$repo" fetch --no-tags --no-recurse-submodules --depth=2 "$url" "$base" 2>"$log"; then break; fi
  if ! grep -Eq 'Could not resolve host|Failed to connect to github.com|Connection reset by peer|The requested URL returned error: (429|500|502|503|504)' "$log"; then
    echo 'Anonymous fetch failed outside the transient network retry policy.' >&2
    exit 1
  fi
  if [[ $attempt == 3 ]]; then echo 'Anonymous GitHub fetch exhausted its transient network retries.' >&2; exit 1; fi
  sleep "$((attempt * 2))"
done
test "$("${git[@]}" --git-dir="$repo" rev-parse FETCH_HEAD)" = "$base"
test "$("${git[@]}" --git-dir="$repo" rev-parse 'FETCH_HEAD^{tree}')" = "$tree"
test "$("${git[@]}" --git-dir="$repo" rev-parse --is-shallow-repository)" = true
test -s "$repo/shallow"
test -d "$repo/objects/pack"
test ! -e "$repo/objects/info/alternates" && test ! -e "$repo/objects/info/http-alternates"
test -z "$(find "$repo/objects" -type l -print -quit)"
# Only object content and the shallow boundaries enter the untrusted container.
# Git configuration, credentials, hooks, refs, and runner files stay on the host.
mkdir -m 0755 "$seed"
mv "$repo/objects" "$seed/objects"
install -m 0444 "$repo/shallow" "$seed/shallow"
printf 'Anonymous public base pinned: commit=%s tree=%s\n' "$base" "$tree"
