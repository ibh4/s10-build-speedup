# 社区投稿帖草稿（未发布）

【领奖申请 | 开源悬赏 2】缩短山猫 S10 SDK 全量编译和增量编译耗时

## 一、代码与提交

- 基线：`DeepRoboticsLab/sdk_deploy@aebe93a7db39ecfec01af40ba269b8456b733d94`
- 补丁：`patch/s10_build_opt_v5.patch`（44 个文件，`git apply --check` 通过）
- 测试环境：Intel i9-14900K（32 线程）+ 62 GiB，Ubuntu 22.04，ROS 2 Humble，GCC 11.4.0，CMake 3.22.1，无 ccache，冷构建目录

## 二、实测结果

### 标准入口（colcon + GNU Make，严格同工具链/选项/并行数）

| 场景 | 基线 | 优化版 | 比例 | 要求 | 是否达标 |
|---|---:|---:|---:|---:|---|
| 全量 8 核 | 22.92 s | 8.99 s | 0.392×A | ≤0.20×A | 否 |
| 增量 8 核（kp 80→81 / kd 2→2.1） | 15.78 s | 0.39 s | 0.025×B | ≤0.10×B | 是 |
| 全量 4 核 | 26.65 s | 13.53 s | 0.508×A | ≤0.20×A | 否 |
| 增量 4 核 | 15.56 s | 0.99 s | 0.064×B | ≤0.10×B | 是 |

### 快速入口（单图 Ninja + 非控制胶水 -O0，额外路径）

| 场景 | 基线 | 优化版 | 比例 | 要求 | 是否达标 |
|---|---:|---:|---:|---:|---|
| 全量 8 核 | 22.92 s | 3.88 s | 0.169×A | ≤0.20×A | **是** |
| 增量 8 核 | 15.78 s | 0.23 s | 0.015×B | ≤0.10×B | 是 |
| 全量 4 核 | 26.65 s | 7.15 s | 0.268×A | ≤0.20×A | 否 |
| 增量 4 核 | 15.56 s | 1.07 s | 0.069×B | ≤0.10×B | 是 |

**说明**：8 核 0.20×A 是在快速入口达成的；该入口把 drdds 与 s10 放进同一构建图并使用 Ninja，同时只对非控制 IO 胶水使用 `-O0`（控制/策略仍为 `-O3`）。它不属于“严格同条件”，因此同时给出标准 colcon 入口的 0.392×A。增量编译两套入口均大幅优于 0.10×B。云端基线 22.92 s 与机载 RK3588 的约 172 s 基线不可直接换算，申请在 ARM 实机复测。

## 三、改动要点

1. kp/kd 独立编译单元，修改增益仅重编 `policy_gains.cpp`（1 个对象）。
2. 状态机实现从 header 外移；入口工厂化，`app.cpp` 的重头文件依赖移入 `qw_state_machine.cpp`。
3. 五个 DDS 通道改为 generic pub/sub + 序列化，并按通道拆分，避免逐消息实例化 rclcpp 模板。
4. 非控制胶水按依赖拆成 4 个 unity 对象库；6 个低优先级状态机合并 unity；`rl_control_state` 提前编译。
5. `robot_interface.h` 移除 rclcpp 头；通道/状态单元使用窄头文件。
6. drdds：关闭 Python 生成器；生成胶水 unity + `-O1`；`fastrtps_cpp` 以 batch 16 unity，减少对象数与调度开销。
7. 新增 `tools/fast_build` 单图入口：消息生成与 s10 编译重叠，8 核快速入口 3.88 s。

## 四、复现

标准入口：

```bash
git clone https://github.com/DeepRoboticsLab/sdk_deploy.git
cd sdk_deploy && git checkout aebe93a7db39ecfec01af40ba269b8456b733d94
git apply /path/to/patch/s10_build_opt_v5.patch
source /opt/ros/humble/setup.bash
rm -rf build install log
MAKEFLAGS=-j8 colcon build --packages-up-to s10_sdk_deploy \
  --parallel-workers 2 --cmake-args -DBUILD_PLATFORM=x86 -DCMAKE_BUILD_TYPE=Release
```

快速入口：

```bash
rm -rf build_fast
cmake -S tools/fast_build -B build_fast -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DBUILD_PLATFORM=x86 \
  -DS10_DRDDS_IN_TREE=ON -DS10_GLUE_O0=ON
cmake --build build_fast -j 8 --target rl_deploy
```

增量：修改 `src/S10_sdk_deploy/run_policy/policy_gains.cpp` 中 kp 80→81、kd 2→2.1，保留构建目录重复上述命令；日志显示仅 `policy_gains.cpp.o` 重编。

完整数据、逐包耗时、启动输出对比与对象级时间线见仓库 `evidence/` 与 `scripts/`。

## 五、待官方验证项

1. S10/RK3588 机载环境的三轮全量与增量复测（尤其 4 核/大小核调度）；
2. ARM 工具链下 drdds fastrtps batch16 unity 的编译与运行；
3. 修改 kp/kd 后策略推理实际生效（本仓库提供 x86 启动冒烟与重编对象日志）。
