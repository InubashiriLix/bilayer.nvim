#!/usr/bin/env bash
# Runs one benchmark configuration several times, one run after another, and
# keeps a log for each run.
#
# usage: bench/series.sh <bank> <project> <split> <experiment> <context> [reps]
#
# <bank> is a directory under bench/bank, such as stage2 or stage2/babel.
# <context> is on or off. Every other BENCH_* variable is inherited from the
# caller. BENCH_LOG_DIR sets where the logs go; it defaults to /tmp/bilayer-bench.
# BENCH_SERIES_DRY_RUN=1 prints the commands instead of running them.
set -euo pipefail

if [[ $# -lt 5 ]]; then
    echo 'usage: bench/series.sh <bank> <project> <split> <experiment> <context> [reps]' >&2
    exit 2
fi

bank="$1"
project="$2"
split="$3"
experiment="$4"
context="$5"
reps="${6:-3}"

case "$context" in
on | off) ;;
*)
    echo "context must be on or off, got: $context" >&2
    exit 2
    ;;
esac

case "$experiment" in
line | args | block) ;;
*)
    echo "experiment must be line, args or block, got: $experiment" >&2
    exit 2
    ;;
esac

repo_root="$(git rev-parse --show-toplevel)"
log_dir="${BENCH_LOG_DIR:-/tmp/bilayer-bench}"
mkdir -p "$log_dir"

# Two benchmark runs at once share one machine and one provider rate limit; the
# measured timings and the deadline are then no longer comparable. A dry run
# touches nothing, so it skips the check.
if [[ "${BENCH_SERIES_DRY_RUN:-}" != 1 ]] && pgrep -f 'luafile bench/run.lua' >/dev/null 2>&1; then
    echo 'another benchmark run is already active; wait for it to finish' >&2
    exit 1
fi

for rep in $(seq 1 "$reps"); do
    tag="$experiment-$context-r$rep"
    log="$log_dir/$tag.log"
    printf 'BENCH_PROVIDER=fim BENCH_EXPERIMENT=%s BENCH_BANK=%s BENCH_SPLIT=%s BENCH_PROJECT=%s BENCH_CONTEXT=%s BENCH_CONCURRENCY=1 nvim ... luafile bench/run.lua\n' \
        "$experiment" "$repo_root/bench/bank/$bank" "$split" "$project" "$context"
    if [[ "${BENCH_SERIES_DRY_RUN:-}" == 1 ]]; then
        continue
    fi
    (
        cd "$repo_root"
        BENCH_PROVIDER=fim \
            BENCH_EXPERIMENT="$experiment" \
            BENCH_BANK="$repo_root/bench/bank/$bank" \
            BENCH_SPLIT="$split" \
            BENCH_PROJECT="$project" \
            BENCH_CONTEXT="$context" \
            BENCH_CONCURRENCY=1 \
            BENCH_DEADLINE_S="${BENCH_DEADLINE_S:-2400}" \
            nvim --headless --clean -u NONE -c 'luafile bench/run.lua' -c 'qa!'
    ) >"$log" 2>&1
    tail -n 20 "$log"
done

echo "logs in $log_dir"
echo ALLDONE
