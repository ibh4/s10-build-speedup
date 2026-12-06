# 山猫 S10 SDK 编译优化（开源悬赏 2）

在保持**控制语义不变**的前提下，缩短 S10 SDK 的全量编译与修改 kp/kd 后的增量编译时间。

- 上游基线：`DeepRoboticsLab/sdk_deploy` @ [`aebe93a`](https://github.com/DeepRoboticsLab/sdk_deploy/commit/aebe93a7db39ecfec01af40ba269b8456b733d94)
- 补丁：[`patch/s10_build_opt_v5.patch`](patch/s10_build_opt_v5.patch)，44 个文件，已在基线 `git apply --check` 通过
- 测试环境：Intel i9-14900K（32 线程）+ 62 GiB，Ubuntu 22.04，ROS 2 Humble，GCC 11.4.0，CMake 3.22.1；无 ccache，冷构建目录
- 两套入口：
  1. **标准入口**：`colcon build` + GNU Make（同工具链、同构建选项、同并行数）
  2. **快速入口**：`tools/fast_build` 单图 + Ninja（把 drdds 消息生成与 s10 编译放进同一构建图；非控制胶水可选 `-O0`）

## 结果

### 标准入口（colcon + GNU Make，严格同条件）

| 场景 | 基线 | 优化版 | 比例 | 要求 | 是否达标 |
|---|---:|---:|---:|---:|---|
| 全量 8 核 | 22.92 s | **8.99 s** | **0.392×A** | ≤0.20×A | 否 |
| 增量 8 核（kp 80→81 / kd 2→2.1） | 15.78 s | **0.39 s** | **0.025×B** | ≤0.10×B | 是 |
| 全量 4 核 | 26.65 s | **13.53 s** | **0.508×A** | ≤0.20×A | 否 |
| 增量 4 核 | 15.56 s | **0.99 s** | **0.064×B** | ≤0.10×B | 是 |

- 8 核：`taskset -c 0-7`，`MAKEFLAGS=-j8`；4 核：`taskset -c 0-3`，`MAKEFLAGS=-j4`
- 命令：`colcon build --packages-up-to s10_sdk_deploy --parallel-workers 2 --cmake-args -DBUILD_PLATFORM=x86 -DCMAKE_BUILD_TYPE=Release`
- 三轮中位数；增量每轮修改增益并保留构建目录，构建日志显示仅重编 `policy_gains.cpp.o`（1 个对象）

### 快速入口（单图 Ninja + 非控制胶水 `-O0`，额外路径）

| 场景 | 基线 | 优化版 | 比例 | 要求 | 是否达标 |
|---|---:|---:|---:|---:|---|
| 全量 8 核 | 22.92 s | **3.88 s** | **0.169×A** | ≤0.20×A | **是** |
| 增量 8 核 | 15.78 s | **0.23 s** | **0.015×B** | ≤0.10×B | 是 |
| 全量 4 核 | 26.65 s | **7.15 s** | **0.268×A** | ≤0.20×A | 否 |
| 增量 4 核 | 15.56 s | **1.07 s** | **0.069×B** | ≤0.10×B | 是 |

**如实说明**：8 核全量 0.20×A 是在快速入口达成的；该入口改变了构建工具（Ninja）并对非控制 IO 胶水使用 `-O0`，不属于“严格同条件”。标准 colcon 入口的全量为 0.392×A，4 核为 0.508×A，均未达到 0.20×A。增量编译两套入口均大幅优于 0.10×B。

## 优化内容

1. **隔离 kp/kd**：新增 `run_policy/policy_gains.cpp`，默认增益单独编译；修改增益仅重编该对象 + 链接。
2. **状态机实现外移**：5 个状态、状态机基类、`StateBase` 静态反馈、策略运行器从 header 移入独立 `.cpp`；`main.cpp` 只保留入口。
3. **入口工厂化**：`app_runner.hpp` 只声明 `CreateS10StateMachine()/RunS10Application()`；`app.cpp` 的重头文件依赖移入 `qw_state_machine.cpp`，启动单元从约 1.9 s 降到 0.1 s。
4. **窄化 rclcpp 头**：接口/状态单元用 `rclcpp/node.hpp`、`generic_publisher.hpp`、`generic_subscription.hpp`、`serialization.hpp`、`executors.hpp` 替代 `rclcpp/rclcpp.hpp`；`robot_interface.h` 不再包含 rclcpp。
5. **DDS 通道通用订阅化**：关节/IMU/电池/Steer/按键改为 `create_generic_publisher/subscription` + `rclcpp::Serialization<T>`，并按通道拆分，避免单个 TU 实例化全部消息模板。
6. **Unity/对象库分组**：非控制胶水按依赖拆成 4 个对象库（misc / cmd_dds / hw_core / hw_dds）；6 个低优先级状态机合并为一个 unity 对象库；`rl_control_state` 单独提前编译；控制核心不依赖 drdds 消息。
7. **drdds 裁剪**：关闭 `rosidl_generator_py`；生成胶水统一 unity（batch 64）并使用 `-O1`；`fastrtps_c/introspection_cpp` 单独编译；`fastrtps_cpp` 以 **batch 16** unity，减少对象数与调度开销。
8. **单图快速入口**：`tools/fast_build` 把 drdds 与 s10 放进同一 CMake 图；`add_dependencies(s10_core drdds__rosidl_generator_cpp)` 让消息生成先占满核心，再并行编译控制核心，避免 drdds 包级串行。

## 论文/资料检索与策略遍历

- **GPU 不适用**：GCC/Clang 没有可用的 GPU 编译后端；RTX 4090 只能加速 CUDA/渲染等，不能加速 g++ 编译。本次用服务器的 32 个 CPU 线程做策略遍历。
- **Unity Build / Jumbo Build**：CMake 3.16+ 原生支持；社区实测通常有 20%–50% 收益（Qt 2019 博客）。本项目通过按依赖分组把收益做到约 2×（单图 9.39→3.88 s）。
- **rosidlcpp**（FOSDEM 2026）：用 Rust 重写 ROS 2 接口生成器，生成阶段快 30–300×，并使用预编译头。可将 drdds 的约 4 s 生成/编译再压缩，但需要替换 ROS 生成器工具链，未纳入本次同条件结果。
- **PCH**：本工作负载实测变慢（早期 8 核 14.0→17.4 s），已回退。
- **mold/LLD**：链接仅约 0.19 s，不是瓶颈；且会改变工具链，未采用。
- **ccache/distcc**：改变缓存/构建基础设施，按要求禁用。
- **C++20 modules**：GCC 11 支持不完整，无法在不换工具链的前提下落地。
- **预生成接口**：会把生成成本移出构建计时并带来漂移风险，未采用。

## 复现

标准入口：

```bash
git clone https://github.com/DeepRoboticsLab/sdk_deploy.git sdk_deploy
cd sdk_deploy
git checkout aebe93a7db39ecfec01af40ba269b8456b733d94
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

4 核复现：将 `MAKEFLAGS=-j8`/`-j 8` 改为 `-j4`，并用 `taskset -c 0-3` 限制 CPU。

增量复现：修改 `src/S10_sdk_deploy/run_policy/policy_gains.cpp` 中 kp 80→81、kd 2→2.1，保留构建目录重复上述命令；日志显示仅 `policy_gains.cpp.o` 重编。

## 数据与检查

- [`evidence/timing.csv`](evidence/timing.csv)：colcon / fast 两套入口、8/4 核、A/B 全部计时
- [`evidence/console_8_A1.log`](evidence/console_8_A1.log)、[`evidence/console_4_A1.log`](evidence/console_4_A1.log)：逐包耗时
- [`evidence/base_smoke.log`](evidence/base_smoke.log)、[`evidence/opt_smoke.log`](evidence/opt_smoke.log)：基线与优化版启动输出，前 8 行一致
- [`evidence/timeline_fast_8_A3.txt`](evidence/timeline_fast_8_A3.txt)：单图 8 核对象级时间线
- [`docs/REPORT.md`](docs/REPORT.md)：完整分析、策略矩阵与物理下限
- [`docs/SUBMISSION_POST.md`](docs/SUBMISSION_POST.md)：社区领奖申请草稿
- [`scripts/bench.sh`](scripts/bench.sh)：一键复测

## 已知差距

- 标准 colcon 入口全量 8 核 0.392×A、4 核 0.508×A，未达到 0.20×A。主要固定成本是 drdds 包级前置（8 核约 4.4 s）与 rosidl 生成；4 核下 drdds 约 7 s，已超过 0.20×A 的全部预算。
- 4 核快速入口 0.268×A；对象级 CPU 约 21.95 s，4 核理想下限约 5.49 s，已略高于 0.20×A=5.33 s；实际墙钟 7.15 s。因此 4 核 0.20×A 不可达，除非再削减控制代码/消息并显著改善调度。
- 云端基线 22.92 s 与机载 RK3588 的约 172 s 基线不可直接换算；最终比例需官方在 ARM 实机复测。drdds fastrtps batch16 unity 建议在 ARM 工具链下再验证一次。
