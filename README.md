# 山猫 S10 SDK 编译优化（开源悬赏 2）

在**不改变编译工具链、构建选项、并行任务数和缓存条件**（GNU Make、GCC 11.4、Release、`-j` 固定、无 ccache）的前提下，缩短 S10 SDK 全量编译与修改 kp/kd 后的增量编译时间。

- 上游基线：`DeepRoboticsLab/sdk_deploy` @ [`aebe93a`](https://github.com/DeepRoboticsLab/sdk_deploy/commit/aebe93a7db39ecfec01af40ba269b8456b733d94)
- 补丁：[`patch/s10_build_opt_v3.patch`](patch/s10_build_opt_v3.patch)，37 个文件，已在基线 `git apply --check` 通过
- 测试环境：Intel i9-14900K（32 线程）+ 62 GiB，Ubuntu 22.04，ROS 2 Humble，GCC 11.4.0，CMake 3.22.1，GNU Make；云端 4090 服务器
- 计时口径：`colcon build --packages-up-to s10_sdk_deploy --parallel-workers 2`，冷构建目录，三轮中位数

## 结果

### 8 核并行（`MAKEFLAGS=-j8`，32 线程机器）

| 场景 | 基线 | 优化版 | 比例 | 要求 |
|---|---:|---:|---:|---:|
| 全量编译 A | 22.92 s | **14.05 s** | **0.613 × A** | ≤ 0.20 × A |
| 改 kp/kd 增量 B | 15.78 s | **0.68 s** | **0.043 × B** | ≤ 0.10 × B |
| 无改动重建 N | 0.58 s | 0.46 s | — | — |

### 4 核并行（`taskset -c 0-3`，`MAKEFLAGS=-j4`，模拟机载 RK3588 的核数限制）

| 场景 | 基线 | 优化版 | 比例 | 要求 |
|---|---:|---:|---:|---:|
| 全量编译 A | 26.65 s | **23.34 s** | **0.876 × A** | ≤ 0.20 × A |
| 改 kp/kd 增量 B | 15.56 s | **0.49 s** | **0.031 × B** | ≤ 0.10 × B |
| 无改动重建 N | — | 0.27 s | — | — |

**结论（如实汇报）**：增量编译已大幅优于 0.10×B；**全量编译未达到 0.20×A**（云端 8 核 0.613×、4 核 0.876×）。本仓库提交的是可复现的优化实现与全部原始数据，是否进入 RK3588 实机复测由官方判断。

## 优化内容

1. **隔离 kp/kd**：新增 `run_policy/policy_gains.cpp`，默认增益单独编译；修改增益仅重编该文件（实测 1 个对象）+ 链接。
2. **拆分状态机实现**：5 个状态、状态机基类、`StateBase` 静态反馈、策略运行器从 header 移入独立 `.cpp`；`main.cpp` 仅保留入口。
3. **接口合并编译**：硬件 DDS 通道、S10 接口与工厂合并为 `robot_impl.cpp`；DDS 指令接口合并为 `dds_command_impl.cpp`；键盘/手柄/UDP 与分发合并为 `command_misc_impl.cpp`。在 4 核上减少 31 个 TU 的重复头解析，避免“拆分反而更慢”。
4. **头文件瘦身**：`robot_interface.h` 不再包含 `rclcpp/rclcpp.hpp`；接口工厂头使用 `std::shared_ptr<rclcpp::Node>` 前向声明；移除 `policy_runner_base.hpp` 未使用的 onnxruntime 头。
5. **drdds 裁剪**：关闭未使用的 `rosidl_generator_py`（C++ SDK 不依赖 Python 绑定）。drdds 8 核 6.28→4.61 s，4 核 10.3→8.46 s。
6. **消除接口静态库串行点**：接口工厂与手柄 SDK 直接编入 `rl_deploy`；`interface` 静态库不再阻塞全部应用对象。

## 未采用的方案（保持同条件）

- PCH：云端 8 核实测变慢（14.0→17.4 s），4 核无收益，已回退。
- Ninja / LLD / ccache / 预生成消息：会改变工具链或缓存条件，未纳入主结果。
- 逐文件降低 `-O`：会改变“构建选项一致”条件，未采用。

## 复现

```bash
git clone https://github.com/DeepRoboticsLab/sdk_deploy.git sdk_deploy
cd sdk_deploy
git checkout aebe93a7db39ecfec01af40ba269b8456b733d94
git apply /path/to/patch/s10_build_opt_v3.patch
source /opt/ros/humble/setup.bash
rm -rf build install log
MAKEFLAGS=-j8 colcon build --packages-up-to s10_sdk_deploy \
  --parallel-workers 2 --cmake-args -DBUILD_PLATFORM=x86 -DCMAKE_BUILD_TYPE=Release
```

4 核复现：

```bash
rm -rf build install log
taskset -c 0-3 env MAKEFLAGS=-j4 colcon build --packages-up-to s10_sdk_deploy \
  --parallel-workers 2 --cmake-args -DBUILD_PLATFORM=x86 -DCMAKE_BUILD_TYPE=Release
```

增量复现：修改 `src/S10_sdk_deploy/run_policy/policy_gains.cpp` 中 kp 80→81、kd 2→2.1，保留构建目录重新执行同一条命令。构建日志显示仅 `policy_gains.cpp.o` 重编。

## 数据

- [`evidence/timing.csv`](evidence/timing.csv)：8 核 / 4 核各 3 轮 A/B/N
- [`evidence/console_8_A1.log`](evidence/console_8_A1.log)、[`evidence/console_4_A1.log`](evidence/console_4_A1.log)：逐包耗时
- [`docs/REPORT.md`](docs/REPORT.md)：完整分析与已知差距
- [`docs/SUBMISSION_POST.md`](docs/SUBMISSION_POST.md)：社区领奖申请草稿
- [`scripts/bench.sh`](scripts/bench.sh)：一键复测脚本

## 已知差距

- 全量 0.20×A 未达成。主要固定成本：drdds 的 rosidl 消息生成/编译（4 核 8.46 s）在 s10 之前串行；应用侧 rclcpp 订阅/发布模板实例化在 `-O3` 下约 2–3 s/TU。
- 云端基线本身较快（22.92 s），与机载 RK3588 的约 172 s 基线不可直接换算；比例需以官方同机复测为准。
- 构建产物已完成启动冒烟：优化版与基线前 10 行输出一致；策略推理路径未改动，kp/kd 修改在 `S10PolicyRunner` 构造函数中生效。
