set -euo pipefail
stage=$1
case $stage in
  prepare|prepare-base|install|install-base|base|candidate|focused|doctor|exports|ratchet|changed|hook) command=(bash /control/check.sh "$stage") ;;
  package-base|package-candidate) command=(bash /control/browser-lane.sh "${stage#package-}") ;;
  *) exit 2 ;;
esac
stop=$(openssl rand -hex 32)
printf '::stop-commands::%s\n' "$stop"
trap 'printf "::%s::\n" "$stop"' EXIT
docker exec proof "${command[@]}" & runner_pid=$!
while kill -0 "$runner_pid" 2>/dev/null; do
  available=$(df -Pk /var/lib/docker | awk 'NR==2 {print $4}')
  if (( available < 2097152 )); then
    printf 'Stopping the proof container to preserve the last 2 GiB of runner disk.\n' >&2
    docker stop --time 5 proof >/dev/null; wait "$runner_pid" || :; exit 1
  fi
  sleep 5
done
wait "$runner_pid"
