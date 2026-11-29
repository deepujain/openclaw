#!/usr/bin/env bash
source "$(dirname -- "$0")/common.sh"
init focused
verify_tree "${SOURCE:?}" "$candidate_tree"
[[ ${BASE:?} == /* && $("${clean[@]}" git -C "$BASE" rev-parse HEAD) == "$published_parent" ]] || fail 'wrong published parent'
base_tree=$("${clean[@]}" git -C "$BASE" rev-parse 'HEAD^{tree}')
verify_tree "$BASE" "$base_tree"

cd -- "$SOURCE"
private_step candidate-install deps "$SOURCE"
verify_tree "$SOURCE" "$candidate_tree"
private_step candidate-regression "${clean[@]}" node --import ./scripts/tsx.mjs "$sdk/regression.mjs" "$run/candidate.receipt"
[[ $(<"$run/candidate.receipt") == 'public-code: invalid-path' ]] || fail 'missing candidate witness'

cd -- "$BASE"
private_step parent-install deps "$BASE"
verify_tree "$BASE" "$base_tree"
status=0
"${clean[@]}" node --import ./scripts/tsx.mjs "$sdk/regression.mjs" "$run/parent.receipt" >"$run/parent-regression.log" 2>&1 || status=$?
if [[ $status != 42 || ! -f $run/parent.receipt ]]; then
  if (( status != 0 )); then diagnose parent-regression "$status"; fi
  fail 'published parent did not fail for the required reason'
fi
[[ $(<"$run/parent.receipt") == 'public-code: expected invalid-path; got hardlink' ]] || fail 'unexpected parent witness'
printf 'PASS differential: parent=hardlink, candidate=invalid-path; both refuse and read the neighbor\n'

cd -- "$SOURCE"
tests=(src/media/web-media.test.ts src/media/store.test.ts src/auto-reply/reply-payload.test.ts
  src/auto-reply/reply/reply-media-paths.test.ts src/gateway/chat-display-projection.test.ts
  src/tui/tui-formatters.test.ts src/tui/tui-images.test.ts)
for file in "${tests[@]}"; do
  [[ -f $file ]] || fail 'missing focused test file'
  private_step "${file##*/}" "${clean[@]}" node scripts/run-vitest.mjs run "$file" --maxWorkers=1 \
    --reporter=json --outputFile="$run/result.json"
  private_step verify-suite "${clean[@]}" node "$sdk/check-suite.mjs" "$run/result.json" "$SOURCE/$file"
  rm -- "$run/result.json"
done
ui_tests=(src/lib/chat/message-normalizer.test.ts src/pages/chat/components/chat-message-attachments.test.tsx)
private_step ui-unit "${clean[@]}" pnpm --dir "$SOURCE/ui" test --project unit --maxWorkers=1 \
  --reporter=json --outputFile="$run/ui.json" "${ui_tests[@]}"
private_step verify-ui "${clean[@]}" node "$sdk/check-suite.mjs" "$run/ui.json" "$SOURCE/ui/${ui_tests[0]}" "$SOURCE/ui/${ui_tests[1]}"
verify_tree "$SOURCE" "$candidate_tree"
printf 'PASS focused: seven core suites and two Control UI suites\n'
