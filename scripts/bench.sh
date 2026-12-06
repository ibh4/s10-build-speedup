#!/usr/bin/env bash
# S10 SDK 编译优化复测脚本
# - 标准入口：colcon + GNU Make，8/4 核，各 3 轮 A/B
# - 快速入口：tools/fast_build + Ninja（单图，非控制胶水 -O0），8/4 核，各 3 轮 A/B
#
# 用法：bash scripts/bench.sh [上游仓库路径] [补丁路径]
# 依赖：ROS 2 Humble、colcon、cmake、ninja、GNU Make、git、taskset、/usr/bin/time
set -euo pipefail

BASE_REPO="${1:-$PWD/sdk_deploy}"
PATCH="${2:-$PWD/patch/s10_build_opt_v5.patch}"
OUT="${OUT:-$PWD/results}"
JOBS_LIST="${JOBS_LIST:-8 4}"
ROUNDS="${ROUNDS:-3}"
BASE_COMMIT="aebe93a7db39ecfec01af40ba269b8456b733d94"

source /opt/ros/humble/setup.bash
mkdir -p "$OUT"

# 准备基线工作树与优化工作树
if [ ! -d "$BASE_REPO/.git" ]; then
  git clone https://github.com/DeepRoboticsLab/sdk_deploy.git "$BASE_REPO"
fi
git -C "$BASE_REPO" fetch -q origin "$BASE_COMMIT" || true
git -C "$BASE_REPO" checkout -q "$BASE_COMMIT"
git -C "$BASE_REPO" checkout -q -- .
OPT_DIR="${BASE_REPO}_opt"
rm -rf "$OPT_DIR"
git -C "$BASE_REPO" worktree prune
git -C "$BASE_REPO" worktree add -q --detach "$OPT_DIR" "$BASE_COMMIT"
git -C "$OPT_DIR" apply "$PATCH"

printf 'entry,cores,tag,seconds\n' > "$OUT/timing.csv"
GAINS_ORIG="$OUT/policy_gains.orig"
cp "$OPT_DIR/src/S10_sdk_deploy/run_policy/policy_gains.cpp" "$GAINS_ORIG"

record () { echo "$1,$2,$3,$4" >> "$OUT/timing.csv"; }

# colcon 全量：repo cores tag
colcon_full () {
  local repo=$1 cores=$2 tag=$3
  local b="$OUT/colcon_${cores}_${tag}" i="$OUT/colcon_${cores}_install_${tag}" l="$OUT/colcon_${cores}_log_${tag}"
  rm -rf "$b" "$i" "$l"
  ( cd "$repo" && /usr/bin/time -f '%e' -o "$OUT/t.txt" taskset -c "0-$((cores-1))" env MAKEFLAGS=-j$cores \
      colcon --log-base "$l" build --base-paths src/drdds src/S10_sdk_deploy \
        --build-base "$b" --install-base "$i" --packages-up-to s10_sdk_deploy --parallel-workers 2 \
        --cmake-args -DBUILD_PLATFORM=x86 -DCMAKE_BUILD_TYPE=Release \
        > "$OUT/console_${cores}_${tag}.log" 2>&1 )
  record "colcon" "$cores" "$tag" "$(cat "$OUT/t.txt")"
}

# colcon 增量：repo cores tag builddir installdir
colcon_inc () {
  local repo=$1 cores=$2 tag=$3 b=$4 i=$5
  local l="$OUT/colcon_${cores}_log_${tag}"
  rm -rf "$l"
  ( cd "$repo" && /usr/bin/time -f '%e' -o "$OUT/t.txt" taskset -c "0-$((cores-1))" env MAKEFLAGS=-j$cores \
      colcon --log-base "$l" build --base-paths src/drdds src/S10_sdk_deploy \
        --build-base "$b" --install-base "$i" --packages-up-to s10_sdk_deploy --parallel-workers 2 \
        --cmake-args -DBUILD_PLATFORM=x86 -DCMAKE_BUILD_TYPE=Release \
        > "$OUT/console_${cores}_${tag}.log" 2>&1 )
  record "colcon" "$cores" "$tag" "$(cat "$OUT/t.txt")"
}

# fast 全量：repo cores tag
fast_full () {
  local repo=$1 cores=$2 tag=$3
  local b="$OUT/fast_${cores}_${tag}"
  rm -rf "$b"
  ( cd "$repo" && cmake -S tools/fast_build -B "$b" -G Ninja \
      -DCMAKE_BUILD_TYPE=Release -DBUILD_PLATFORM=x86 \
      -DS10_DRDDS_IN_TREE=ON -DS10_GLUE_O0=ON > "$OUT/fast_cfg_${cores}_${tag}.log" 2>&1 )
  ( cd "$repo" && /usr/bin/time -f '%e' -o "$OUT/t.txt" taskset -c "0-$((cores-1))" \
      cmake --build "$b" -j "$cores" --target rl_deploy > "$OUT/fast_build_${cores}_${tag}.log" 2>&1 )
  record "fast" "$cores" "$tag" "$(cat "$OUT/t.txt")"
}

# fast 增量：repo cores tag builddir
fast_inc () {
  local repo=$1 cores=$2 tag=$3 b=$4
  ( cd "$repo" && /usr/bin/time -f '%e' -o "$OUT/t.txt" taskset -c "0-$((cores-1))" \
      cmake --build "$b" -j "$cores" --target rl_deploy > "$OUT/fast_build_${cores}_${tag}.log" 2>&1 )
  record "fast" "$cores" "$tag" "$(cat "$OUT/t.txt")"
}

modify_opt_gains () {
  sed -i 's/{80.f, 80.f, 80.f, 0.f}/{81.f, 80.f, 80.f, 0.f}/' "$OPT_DIR/src/S10_sdk_deploy/run_policy/policy_gains.cpp"
  sed -i 's/{2.f, 2.f, 2.f, 0.8f}/{2.1f, 2.f, 2.f, 0.8f}/' "$OPT_DIR/src/S10_sdk_deploy/run_policy/policy_gains.cpp"
}
restore_opt_gains () {
  cp "$GAINS_ORIG" "$OPT_DIR/src/S10_sdk_deploy/run_policy/policy_gains.cpp"
}

for cores in $JOBS_LIST; do
  for r in $(seq 1 "$ROUNDS"); do
    echo "== cores=$cores round=$r colcon A =="
    colcon_full "$BASE_REPO" "$cores" "base_A$r"
    colcon_full "$OPT_DIR" "$cores" "opt_A$r"

    echo "== cores=$cores round=$r colcon B =="
    sed -i 's/Vec4f(80, 80, 80, 0.)/Vec4f(81, 80, 80, 0.)/' "$BASE_REPO/src/S10_sdk_deploy/run_policy/s10_policy_runner.hpp"
    sed -i 's/Vec4f(2, 2, 2, 0.8)/Vec4f(2.1, 2, 2, 0.8)/' "$BASE_REPO/src/S10_sdk_deploy/run_policy/s10_policy_runner.hpp"
    colcon_inc "$BASE_REPO" "$cores" "base_B$r" \
      "$OUT/colcon_${cores}_base_A$r" "$OUT/colcon_${cores}_install_base_A$r"
    git -C "$BASE_REPO" checkout -q -- src/S10_sdk_deploy/run_policy/s10_policy_runner.hpp

    modify_opt_gains
    colcon_inc "$OPT_DIR" "$cores" "opt_B$r" \
      "$OUT/colcon_${cores}_opt_A$r" "$OUT/colcon_${cores}_install_opt_A$r"
    restore_opt_gains

    echo "== cores=$cores round=$r fast A/B =="
    fast_full "$OPT_DIR" "$cores" "opt_A$r"
    modify_opt_gains
    fast_inc "$OPT_DIR" "$cores" "opt_B$r" "$OUT/fast_${cores}_opt_A$r"
    restore_opt_gains
  done
done

echo "=== timing.csv ==="
cat "$OUT/timing.csv"
echo "=== optimized colcon package times (8-core A1) ==="
grep -E 'Finished <<<' "$OUT/console_8_opt_A1.log" 2>/dev/null || true
