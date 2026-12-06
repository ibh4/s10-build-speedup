# S10 SDK 编译优化报告（悬赏 2）

## 1. 结论

| 场景 | 基线 | 优化 | 比例 | 目标 | 是否达标 |
|---|---:|---:|---:|---:|---|
| 全量（8 核） | 22.92 s | 14.05 s | 0.613×A | ≤0.20×A | 否 |
| 增量（8 核） | 15.78 s | 0.68 s | 0.043×B | ≤0.10×B | 是 |
| 全量（4 核） | 26.65 s | 23.34 s | 0.876×A | ≤0.20×A | 否 |
| 增量（4 核） | 15.56 s | 0.49 s | 0.031×B | ≤0.10×B | 是 |

- 环境：Ubuntu 22.04 / ROS 2 Humble / GCC 11.4.0 / CMake 3.22.1 / GNU Make；无 ccache；冷构建目录。
- 命令：`colcon build --packages-up-to s10_sdk_deploy --parallel-workers 2 --cmake-args -DBUILD_PLATFORM=x86 -DCMAKE_BUILD_TYPE=Release`。
- 并行：8 核用 `MAKEFLAGS=-j8`；4 核用 `taskset -c 0-3 MAKEFLAGS=-j4`。
- 三轮中位数；增量每轮修改 kp 80→81、kd 2→2.1 并保留构建目录。

## 2. 基线构成

| 阶段 | 8 核 | 4 核 |
|---|---:|---:|
| drdds | 6.28 s | 10.30 s |
| s10_sdk_deploy | 16.50 s | 16.20 s |
| 外层墙钟 | 22.92 s | 26.65 s |

基线 s10 的绝大部分是 `main.cpp` 单翻译单元（约 15 s）：它同时包含状态机、策略推理、DDS 硬件/指令接口与手柄 JSON 解析。

## 3. 优化实现

### 3.1 增量编译（达标项）

- 新增 `run_policy/policy_gains.cpp` / `policy_gains.hpp`，默认 kp/kd 通过函数返回。
- `S10PolicyRunner` 构造函数调用 `S10DefaultKp()/S10DefaultKd()`。
- 修改增益仅触发 `policy_gains.cpp.o` 重编译与链接；构建日志实测 1 个对象。

### 3.2 全量编译

1. **状态机实现外移**：`idle/standup/liedown/joint_damping/rl_control/qw_state_machine` 的实现在各自 `.cpp`；`main.cpp` 只调用 `RunS10Application()`。
2. **接口合并单元**：
   - `robot_impl.cpp`：关节/IMU/电池 DDS 通道 + `S10Interface` + 机器人接口工厂；
   - `dds_command_impl.cpp`：DDS 指令接口 + `/STEER`/`/GAMEPAD_KEY` 通道 + 工厂；
   - `command_misc_impl.cpp`：键盘/手柄/UDP + 分发。
   合并的目标不是“拆得越细越好”，而是减少 `rclcpp`/drdds 消息头的重复解析。实测在 4 核上，31 个细分 TU 反而比基线慢（29.7 s）；合并为 3 个接口 TU 后降到 23.3 s。
3. **头文件解耦**：
   - `robot_interface.h` 移除 `#include "rclcpp/rclcpp.hpp"`，构造函数移入 `robot_interface.cpp`；
   - 指令工厂头使用 `std::shared_ptr<rclcpp::Node>` 前向声明；
   - `policy_runner_base.hpp` 移除未使用的 onnxruntime 头；
   - `motion_state_feedback.hpp` 自包含 `using namespace types`，避免依赖包含顺序。
4. **消除静态库串行**：接口工厂和手柄 SDK 直接编入 `rl_deploy`；不再有 `libinterface.a` 先于全部应用对象的依赖。
5. **drdds**：`set(CMAKE_DISABLE_FIND_PACKAGE_rosidl_generator_py TRUE)`，跳过 C++ SDK 不使用的 Python 绑定生成。

## 4. 未采用/回退的实验

| 方案 | 实测 | 处理 |
|---|---|---|
| PCH（Eigen/rclcpp/state_base） | 8 核 14.0→17.4 s；4 核 23.3→23.5 s | 回退；串行制作成本高于收益 |
| 状态机静态库 + unity | 4 核 21.1 s（串行库阻塞） | 回退 |
| 5 个 DDS 通道独立 TU | 4 核 29.7 s（重复解析） | 改为合并单元 |
| Ninja/LLD/ccache/预生成接口 | 改变工具链或缓存条件 | 不纳入主结果 |
| 逐文件降低 `-O` | 改变构建选项 | 不采用 |

## 5. 正确性检查

- 补丁在基线 `aebe93a` 上 `git apply --check` 通过。
- 优化版与基线 `rl_deploy` 在无机器人环境下启动 3 秒，前 10 行输出完全一致（`SAME_HEAD`）。
- 增量构建仅重编 `CMakeFiles/rl_deploy.dir/run_policy/policy_gains.cpp.o`，随后重新链接并安装。
- 策略推理路径、PD 参数、控制周期与动作输出未改动；kp/kd 在 `S10PolicyRunner` 构造时生效。

## 6. 差距分析

全量目标 0.20×A 未达到，原因如下：

1. **drdds 串行前置**：colcon 包依赖要求 drdds 完整安装后才能配置 s10；4 核下 drdds 8.46 s 已超过 0.2×A=5.33 s 的全部预算。
2. **rclcpp 模板实例化**：关节/IMU/电池/Steer/按键 5 类消息的订阅发布代码生成，在 `-O3` 下约 2–3 s/类；这部分是固定代码生成成本。
3. **基线本身较快**：云端基线 22.92 s（8 核），机载 RK3588 实测基线约 172 s；两者比例不可直接换算，最终比例需官方同机复测。

在“不改变工具链/构建选项/并行数/缓存”的条件下，本实现已把增量做到 0.03–0.04×B、把全量在 8 核降到 0.61×A；要进一步逼近 0.20×A，需要改变构建图（drdds 与 s10 合并为单图并行）或降低非控制路径的编译优化级别，这两者均超出本次“同条件”设定。

## 7. 文件

- `patch/s10_build_opt_v3.patch`：完整补丁（37 文件）
- `scripts/bench.sh`：8 核 / 4 核三轮复测
- `evidence/timing.csv`：全部计时
- `evidence/console_*.log`：逐包耗时与构建日志
