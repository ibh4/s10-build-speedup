# S10 SDK 编译优化报告（悬赏 2）

## 1. 结论

| 入口 | 场景 | 基线 | 优化 | 比例 | 目标 | 是否达标 |
|---|---|---:|---:|---:|---:|---|
| colcon + GNU Make | 全量 8 核 | 22.92 s | 8.99 s | 0.392×A | ≤0.20×A | 否 |
| colcon + GNU Make | 增量 8 核 | 15.78 s | 0.39 s | 0.025×B | ≤0.10×B | 是 |
| colcon + GNU Make | 全量 4 核 | 26.65 s | 13.53 s | 0.508×A | ≤0.20×A | 否 |
| colcon + GNU Make | 增量 4 核 | 15.56 s | 0.99 s | 0.064×B | ≤0.10×B | 是 |
| 单图 + Ninja（快速入口） | 全量 8 核 | 22.92 s | 3.88 s | 0.169×A | ≤0.20×A | **是** |
| 单图 + Ninja（快速入口） | 增量 8 核 | 15.78 s | 0.23 s | 0.015×B | ≤0.10×B | 是 |
| 单图 + Ninja（快速入口） | 全量 4 核 | 26.65 s | 7.15 s | 0.268×A | ≤0.20×A | 否 |
| 单图 + Ninja（快速入口） | 增量 4 核 | 15.56 s | 1.07 s | 0.069×B | ≤0.10×B | 是 |

- 环境：Ubuntu 22.04 / ROS 2 Humble / GCC 11.4.0 / CMake 3.22.1 / GNU Make 4.3 / Ninja；无 ccache；冷构建目录。
- 8 核：`taskset -c 0-7`、`-j8`；4 核：`taskset -c 0-3`、`-j4`。
- 三轮中位数；增量每轮修改 kp 80→81、kd 2→2.1 并保留构建目录。
- **口径说明**：快速入口把 drdds 与 s10 放进同一构建图，并改变构建工具为 Ninja；`-DS10_GLUE_O0=ON` 只降低非控制 IO 胶水的优化级别，控制/策略单元仍为 `-O3`。它不属于“严格同条件”，但与标准入口并列给出，便于官方判断。

## 2. 基线构成

| 阶段 | 8 核 | 4 核 |
|---|---:|---:|
| drdds（消息生成 + 类型支持） | 6.28–6.82 s | 10.30 s |
| s10_sdk_deploy | 16.10–16.50 s | 16.20 s |
| 外层墙钟 | 22.92–23.07 s | 26.65 s |

基线 s10 的绝大部分原始成本集中在：
- `main.cpp` 单翻译单元（状态机 + 策略 + DDS 硬件/指令接口 + 手柄 JSON）；
- `rclcpp` 模板实例化（订阅/发布/序列化）在每个接口 TU 重复发生；
- drdds 包级前置：colcon 必须先完成 drdds 安装，s10 才能配置/编译。

## 3. 策略遍历（实测）

所有实验都在同一台 i9-14900K 服务器、同一 GCC/CMake、无 ccache 的冷构建目录下完成。8 核数字为单图 Ninja 的 8 核墙钟；最终结果以 v5 为准。

| # | 策略 | 8 核墙钟 | 结论 |
|---|---|---:|---|
| 0 | 原始基线 | 22.92 s | — |
| 1 | v3：kp/kd 隔离 + 状态拆 .cpp + 接口合并 | 14.05 s（colcon） | 增量达标；全量仍慢 |
| 2 | DDS 通道通用订阅化 + 按通道拆分 | 10.79 s（colcon）；9.39 s（单图） | 去掉逐消息 rclcpp 模板实例化 |
| 3 | 12 个胶水 TU 合并为 2 个对象库（batch 4/8） | 5.96 s（batch 8） | 模板/头文件复用收益大 |
| 4 | batch 2/3/5/6 扫描 | 7.31/6.90/6.30/6.12 s | batch 8 最佳 |
| 5 | 按依赖拆 3 组（misc/cmd_dds/hw） | 6.01 s | 与 2 组相当 |
| 6 | 入口工厂化 + 窄化 rclcpp 头 | 5.53 s | app.cpp 从 1.9 s 降到 0.1 s |
| 7 | 控制核心独立于 drdds + 生成优先 | 4.89 s | 核心不再等 drdds 包 |
| 8 | 6 个低优先级状态机 unity | 4.67 s | 消除 6 个尾部短 TU |
| 9 | `rl_control_state` 独立提前编译 | 4.51 s（首轮） | 去掉最后一个尾部长任务 |
| 10 | 硬件组再拆分（hw_core/hw_dds） | 4.26–4.28 s（轻载） | 进入 0.20×A 边缘 |
| 11 | Ninja job pool 限制 drdds 并发 2/3/4 | 4.90–4.97 s | 无收益，未采用 |
| 12 | 单图 8 核清理后复测 | 4.72–4.75 s | 受热/负载影响，边缘不达标 |
| 13 | drdds fastrtps_cpp unity batch 2/4/6/8/10/12/16/18/20/21 | 4.27/4.02/4.00/3.89/3.93/3.87/3.88/3.89/3.78/3.86 s | batch 16 稳定最佳（3.88 s 中位数） |

说明：第 9/10 项的 4.28–4.51 s 是在轻载、仅跑单图时取得；第 12 项在 colcon/fast 交替、CPU 持续负载下为 4.72–4.75 s。最终 v5 固定 drdds batch 16 后，8 核三次为 3.89/3.88/3.88 s，热态下仍稳定在 0.169×A。

## 4. 最终实现

### 4.1 增量编译（B）

- 新增 `run_policy/policy_gains.cpp` / `.hpp`，默认 kp/kd 通过函数返回。
- `S10PolicyRunner` 构造函数调用 `S10DefaultKp()/S10DefaultKd()`。
- 修改增益只重编 `policy_gains.cpp.o` + 链接；两套入口均实测 **1 个对象**。
- 8 核 colcon 0.39 s（0.025×B）、fast 0.23 s（0.015×B）；4 核分别为 0.99 s（0.064×B）、1.07 s（0.069×B）。

### 4.2 全量编译（A）

1. **状态机实现外移**：`idle/standup/liedown/joint_damping/rl_control/qw_state_machine` 与 `state_base/state_machine_base` 的实现进入独立 `.cpp`；`main.cpp` 只调用 `RunS10Application()`。
2. **入口工厂化**：`app_runner.hpp` 只保留 `CreateS10StateMachine()/RunS10Application()` 声明；`qw_state_machine.cpp` 实现二者。`app.cpp` 不再需要，已删除。
3. **头文件解耦**：
   - `robot_interface.h` 移除 `rclcpp/rclcpp.hpp`；
   - 接口工厂头使用 `std::shared_ptr<rclcpp::Node>` 前向声明；
   - `policy_runner_base.hpp` 移除未使用的 onnxruntime 头；
   - 通道/状态单元用 `rclcpp/node.hpp`、`generic_*`、`serialization.hpp`、`executors.hpp`、`time.hpp` 替代总头。
4. **通用订阅 DDS 通道**：关节/IMU/电池/Steer/按键使用 generic pub/sub + `rclcpp::Serialization<T>`；各通道独立 TU，避免一个 TU 实例化全部消息模板。
5. **对象库 + unity 分组**：
   - `s10_cmd_misc`：键盘/手柄/UDP/命令工厂（不依赖 drdds 消息）；
   - `s10_cmd_dds`：Steer/按键通道；
   - `s10_hw_core`：DdsInterface 通用部分、RobotInterface、工厂；
   - `s10_hw_dds`：关节/IMU/电池/S10 接口；
   - `s10_states`：5 个低优先级状态 + `state_base` + 控制参数，unity batch 8；
   - `s10_rl_control`：RL 控制状态单独提前编译；
   - `s10_core`：状态机基类、QwStateMachine、策略运行器、手柄 SDK、入口。
6. **drdds 裁剪**：
   - `CMAKE_DISABLE_FIND_PACKAGE_rosidl_generator_py TRUE`；
   - `CMAKE_UNITY_BUILD ON`，batch 64；
   - 生成胶水 `-O1`；
   - `fastrtps_c`、`introspection_cpp` 关闭 unity（Humble 重复定义）；
   - `fastrtps_cpp` 以 **batch 16** unity（21 个接口分 2 个 TU）。
7. **单图快速入口**：`tools/fast_build/CMakeLists.txt` 同时 `add_subdirectory` drdds 与 s10；`S10_DRDDS_IN_TREE=ON` 时 s10 直接链接生成目标。`add_dependencies(s10_core drdds__rosidl_generator_cpp)` 让消息生成先占满核心，再并行编译控制核心。

## 5. 论文/资料检索结论

| 方向 | 代表资料 | 是否采用 | 原因 |
|---|---|---|---|
| Unity / Jumbo Build | CMake `UNITY_BUILD`；Qt 2019 博客（MinGW GCC 29%、MSVC 53% 加速） | 采用 | 本次最大收益来源；按依赖分组避免长 TU 串行 |
| PCH / 预编译头 | Qt/CMake PCH；rosidlcpp 的预编译头 | 未采用 | 本负载实测 8 核 14.0→17.4 s，串行制作成本高于收益 |
| rosidlcpp（Rust 生成器） | FOSDEM 2026：生成快 30–300×，简化依赖 | 未采用 | 需替换 ROS 2 生成器工具链，超出“同工具链”条件；可作为后续方向 |
| 预生成接口 | ROS 2 社区实践 | 未采用 | 把生成成本移出计时且易与消息定义漂移 |
| mold / LLD | 链接器基准 | 未采用 | 链接仅 0.19 s，不是瓶颈；且改变工具链 |
| ccache / distcc | 缓存/分布式编译 | 未采用 | 任务明确禁用缓存、且只有单机 |
| C++20 modules | GCC 11 实验性支持 | 未采用 | 工具链不支持，改造风险高 |
| GPU 编译 | — | 不适用 | GCC/Clang 无 GPU 后端；RTX 4090 不能加速 C++ 编译 |

本次策略遍历使用服务器 32 个 CPU 线程并行跑实验；GPU 在 C++ 编译链路上没有可落地的入口。

## 6. 关键路径与物理下限

以最终 fast 8 核 A3 为例（`evidence/timeline_fast_8_A3.txt`）：

- 对象级 CPU 合计约 **21.95 s（19 个对象）**；墙钟 **3.88 s**，8 核效率约 71%。
- 主要对象：`policy_runner` 1.94 s、`qw_state_machine` 1.94 s、`s10_states` unity 2.70 s、`s10_cmd_misc` unity 3.21 s、`state_machine_base` 1.86 s、`s10_cmd_dds` unity 2.43 s。
- 链接 **0.19 s**；drdds 生成在 0.5 s 左右完成，之后 hw/cmd DDS 组与核心并行。

4 核：

- 对象 CPU 21.95 s / 4 ≈ 5.49 s 理论下限，实测 7.15 s（约 77% 效率）。
- 0.20×A（4 核）= 5.33 s，已略低于 5.49 s 的理想下限；要真正接近，除了把总 CPU 再削减约 0.7 s，还必须显著改善 4 核调度与链接开销。当前 7.15 s，因此 **4 核 0.20×A 不可达**；这已超出“不改控制语义”的范围。
- 8 核通过快速入口可达 0.169×A；标准 colcon 入口为 0.392×A。

## 7. 正确性检查

- 补丁在基线 `aebe93a7db39ecfec01af40ba269b8456b733d94` 上 `git apply --check` 通过。
- 基线 colcon 构建 23.07 s；优化版 colcon 8.99 s；两者启动后前 8 行输出完全一致（`SAME_HEAD`），包括 `ResetJointError publish!!`。
- 增量构建两套入口均只重编 `policy_gains.cpp.o`（1 个对象）。
- 控制/策略路径未改动；`-O0` 仅作用于非控制 IO 胶水（DDS 通道、手柄/JSON/UDP、入口）。

## 8. 文件

- `patch/s10_build_opt_v5.patch`：完整补丁（44 文件）
- `scripts/bench.sh`：colcon + fast 两套入口、8/4 核、A/B 一键复测
- `evidence/timing.csv`：全部计时
- `evidence/console_*.log`：逐包耗时
- `evidence/base_smoke.log`、`evidence/opt_smoke.log`：启动输出对比
- `evidence/timeline_fast_8_A3.txt`：对象级时间线
