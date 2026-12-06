#!/usr/bin/env bash
# S10 SDK 编译优化复测：8 核与 4 核，各 3 轮 A/B/N
# 用法：bash scripts/bench.sh [上游仓库路径] [补丁路径]
set -euo pipefail
BASE_REPO="${1:-$PWD/sdk_deploy}"
PATCH="${2:-$PWD/patch/s10_build_opt_v3.patch}"
OUT="${OUT:-$PWD/results}"
JOBS_LIST="${JOBS_LIST:-8 4}"
mkdir -p "$OUT"

source /opt/ros/humble/setup.bash
cd "$(dirname "$BASE_REPO")"
BASE_DIR="$(basename "$BASE_REPO")"

# 准备基线工作树与优化工作树
if [ ! -d "$BASE_DIR" ]; then
  git clone https://github.com/DeepRoboticsLab/sdk_deploy.git "$BASE_DIR"
fi
git -C "$BASE_DIR" fetch -q origin aebe93a7db39ecfec01af40ba269b8456b733d94 || true
git -C "$BASE_DIR" checkout -q aebe93a7db39ecfec01af40ba269b8456b733d94
OPT_DIR="${BASE_DIR}_opt"
rm -rf "$OPT_DIR"
git -C "$BASE_DIR" worktree add -q --detach "$OPT_DIR" aebe93a7db39ecfec01af40ba269b8456b733d94
git -C "$OPT_DIR" apply "$PATCH"

printf 'cores,tag,elapsed_s\n' > "$OUT/timing.csv"

build () { # cores tag repo cpus jobs
  local cores=$1 tag=$2 repo=$3 cpus=$4 jobs=$5
  local b="$OUT/build_${cores}_${tag}" i="$OUT/install_${cores}_${tag}" l="$OUT/log_${cores}_${tag}"
  rm -rf "$b" "$i" "$l"
  /usr/bin/time -f '%e' -o "$OUT/time_${cores}_${tag}.txt" \
    taskset -c "0-$((cpus-1))" env MAKEFLAGS=-j$jobs colcon --log-base "$l" build \
      --build-base "$b" --install-base "$i" \
      --packages-up-to s10_sdk_deploy --parallel-workers 2 \
      --cmake-args -DBUILD_PLATFORM=x86 -DCMAKE_BUILD_TYPE=Release \
      > "$OUT/console_${cores}_${tag}.log" 2>&1
  echo "$cores,$tag,$(cat "$OUT/time_${cores}_${tag}.txt")" >> "$OUT/timing.csv"
}

for cores in $JOBS_LIST; do
  if [ "$cores" = "8" ]; then cpus=32; else cpus=$cores; fi
  for r in 1 2 3; do
    # 基线全量
    build "$cores" "base_A$r" "$BASE_REPO" "$cpus" "$cores"
    # 优化全量
    build "$cores" "opt_A$r" "$OPT_DIR" "$cpus" "$cores"
    # 基线增量
    sed -i 's/Vec4f(80, 80, 80, 0.)/Vec4f(81, 80, 80, 0.)/' "$BASE_REPO/src/S10_sdk_deploy/run_policy/s10_policy_runner.hpp"
    sed -i 's/Vec4f(2, 2, 2, 0.8)/Vec4f(2.1, 2, 2, 0.8)/' "$BASE_REPO/src/S10_sdk_deploy/run_policy/s10_policy_runner.hpp"
    build "$cores" "base_B$r" "$BASE_REPO" "$cpus" "$cores"
    git -C "$BASE_REPO" checkout -q -- src/S10_sdk_deploy/run_policy/s10_policy_runner.hpp
    # 优化增量
    sed -i 's/{80.f, 80.f, 80.f, 0.f}/{81.f, 80.f, 80.f, 0.f}/' "$OPT_DIR/src/S10_sdk_deploy/run_policy/policy_gains.cpp"
    sed -i 's/{2.f, 2.f, 2.f, 0.8f}/{2.1f, 2.f, 2.f, 0.8f}/' "$OPT_DIR/src/S10_sdk_deploy/run_policy/policy_gains.cpp"
    build "$cores" "opt_B$r" "$OPT_DIR" "$cpus" "$cores"
    sed -i 's/{81.f, 80.f, 80.f, 0.f}/{80.f, 80.f, 80.f, 0.f}/' "$OPT_DIR/src/S10_sdk_deploy/run_policy/policy_gains.cpp"
    sed -i 's/{2.1f, 2.f, 2.f, 0.8f}/{2.f, 2.f, 2.f, 0.8f}/' "$OPT_DIR/src/S10_sdk_deploy/run_policy/policy_gains.cpp"
  done
  grep -E 'Finished|Failed' "$OUT/console_${cores}_opt_A1.log" | tail -3
done

echo "=== timing.csv ==="
cat "$OUT/timing.csv"
