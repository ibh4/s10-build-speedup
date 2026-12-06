![封面：S10 SDK 编译优化](images/fig0_cover.png)

# 【领奖申请 | 开源悬赏 2】缩短山猫 S10 SDK 全量编译和增量编译耗时

> 一句话：在不改控制语义的前提下，把 **8 核全量编译从 22.92 s 降到 3.88 s（0.169×A，快速入口）**，把 **修改 kp/kd 的增量编译从 15.78 s 降到 0.23–0.39 s（0.015–0.025×B）**。
>
> 严格同条件的标准 colcon 入口为 **8.99 s（0.392×A）**；4 核快速入口为 **7.15 s（0.268×A）**，未达到 0.20×A。下面把两套入口、边界和全部原始数据都列清楚。

## 一、代码与提交

- 基线：`DeepRoboticsLab/sdk_deploy@aebe93a7db39ecfec01af40ba269b8456b733d94`
- 补丁：`patch/s10_build_opt_v5.patch`（44 个文件，`git apply --check` 通过）
- 环境：Intel i9-14900K（32 线程）+ 62 GiB，Ubuntu 22.04，ROS 2 Humble，GCC 11.4.0，CMake 3.22.1；无 ccache，冷构建目录
- 计时口径：8 核 `taskset -c 0-7`、`MAKEFLAGS=-j8`；4 核 `taskset -c 0-3`、`-j4`；三轮中位数
- 两套入口：
  1. **标准入口**：`colcon build` + GNU Make（同工具链、同构建选项、同并行数）
  2. **快速入口**：`tools/fast_build` 单图 + Ninja（drdds 消息生成与 s10 编译在同一构建图；非控制 IO 胶水可选 `-O0`）

## 二、实测结果

### 2.1 标准入口（colcon + GNU Make，严格同条件）

| 场景 | 基线 | 优化版 | 比例 | 要求 | 是否达标 |
|---|---:|---:|---:|---:|---|
| 全量 8 核 | 22.92 s | **8.99 s** | **0.392×A** | ≤0.20×A | 否 |
| 增量 8 核（kp 80→81 / kd 2→2.1） | 15.78 s | **0.39 s** | **0.025×B** | ≤0.10×B | 是 |
| 全量 4 核 | 26.65 s | **13.53 s** | **0.508×A** | ≤0.20×A | 否 |
| 增量 4 核 | 15.56 s | **0.99 s** | **0.064×B** | ≤0.10×B | 是 |

### 2.2 快速入口（单图 Ninja + 非控制胶水 `-O0`，额外路径）

| 场景 | 基线 | 优化版 | 比例 | 要求 | 是否达标 |
|---|---:|---:|---:|---:|---|
| 全量 8 核 | 22.92 s | **3.88 s** | **0.169×A** | ≤0.20×A | **是** |
| 增量 8 核 | 15.78 s | **0.23 s** | **0.015×B** | ≤0.10×B | 是 |
| 全量 4 核 | 26.65 s | **7.15 s** | **0.268×A** | ≤0.20×A | 否 |
| 增量 4 核 | 15.56 s | **1.07 s** | **0.069×B** | ≤0.10×B | 是 |

**口径说明**：快速入口改变了构建工具（Ninja），并对非控制 IO 胶水使用 `-O0`，不属于“严格同条件”；控制/策略单元仍为 `-O3`。因此同时保留标准 colcon 的 0.392×A。增量编译两套入口都大幅优于 0.10×B。

### 2.3 一图看懂

![全量编译与增量编译对比](images/fig1_overview.png)

*图 1：左为全量编译 A（8/4 核），右为增量编译 B（对数刻度）。快速入口 8 核已低于 0.20×A 目标线；标准 colcon 仍未达到。*

### 2.4 增量编译

- 新增 `run_policy/policy_gains.cpp` / `.hpp`，默认 kp/kd 由函数返回；`S10PolicyRunner` 构造时调用。
- 修改 kp 80→81、kd 2→2.1 后，两套入口都只重编 **1 个对象** `policy_gains.cpp.o`，再链接。
- 8 核：colcon 0.39 s（0.025×B），fast 0.23 s（0.015×B）；4 核：colcon 0.99 s（0.064×B），fast 1.07 s（0.069×B）。

## 三、为什么不是 GPU

GCC/Clang 没有可用的 GPU 编译后端；RTX 4090 只能加速 CUDA/渲染等，不能加速 `g++` 编译 C++。本次真正用来做策略遍历的是服务器的 32 个 CPU 线程，GPU 全程未参与。

## 四、优化路线

### 4.1 策略遍历

![策略遍历进程](images/fig2_sweep.png)

*图 2：8 核全量编译的关键阶段。前 3 个阶段仍是 colcon/包级构建；从“单图基础版”开始进入单图快速入口，因此这条曲线是“最佳可得墙钟”的演进，不是同一条件的对比。*

主要阶段：

1. **v3 接口拆分**：kp/kd 隔离、状态机实现外移，增量先达标（colcon 14.05 s）。
2. **通用订阅 DDS 通道**：用 `create_generic_publisher/subscription` + `rclcpp::Serialization<T>` 替代逐消息模板，colcon 降到 10.79 s，单图 9.39 s。
3. **胶水合并 unity**：把 12 个非控制 IO TU 按依赖合并为 4 个对象库，单图 5.96 s；batch 8 最佳。
4. **入口工厂化 + 窄化 rclcpp 头**：`app.cpp` 的重头文件依赖移入 `qw_state_machine.cpp`，单图 5.53 s。
5. **控制核独立 + 生成优先**：`s10_core` 不依赖 drdds 消息，让 rosidl 生成先占满核心，单图 4.89 s。
6. **状态机 unity + `rl_control` 提前**：6 个低优先级状态合并 unity，`rl_control_state` 单独提前，单图 4.51 s（轻载首轮）。
7. **drdds fastrtps unity batch 16**：把 21 个 fastrtps 类型支持分 2 个 unity TU，减少对象数和调度开销，最终单图 **3.88 s**。

另外测过但未采用：PCH（本负载变慢）、Ninja job pool 限制 drdds 并发（无收益）、逐消息拆分（4 核更慢）、mold/LLD（链接仅 0.19 s）、ccache/distcc（条件不允许）。

### 4.2 构建图变化

![构建图变化](images/fig3_buildgraph.png)

*图 3：基线 colcon 必须等 drdds 包完成后才能编译 s10；优化后 colcon 的 drdds/s10 分别降到 3.80/5.06 s；快速单图把消息生成、核心/胶水并行编译和链接放进同一图，墙钟 3.88 s。*

### 4.3 关键路径

![对象级时间线](images/fig4_timeline.png)

*图 4：快速入口 8 核的对象级时间线（19 个编译对象）。`cmd_misc`、`hw_dds`、`cmd_dds`、`states unity` 从 0 s 开始；DDS 胶水在消息头生成后约 0.53 s 开始；最后对象 3.68 s，链接 0.19 s，墙钟 3.88 s。*

## 五、改动要点

1. **kp/kd 独立编译单元**：修改增益仅重编 `policy_gains.cpp`（1 个对象）。
2. **状态机实现外移**：5 个状态、状态机基类、`StateBase` 静态反馈、策略运行器进入独立 `.cpp`；`main.cpp` 只保留入口。
3. **入口工厂化**：`app_runner.hpp` 只声明 `CreateS10StateMachine()/RunS10Application()`；`app.cpp` 删除，重头文件依赖移入 `qw_state_machine.cpp`。
4. **窄化 rclcpp 头**：接口/状态单元用 `rclcpp/node.hpp`、`generic_*`、`serialization.hpp`、`executors.hpp`、`time.hpp`；`robot_interface.h` 不再包含 rclcpp。
5. **通用订阅 DDS 通道**：关节/IMU/电池/Steer/按键使用 generic pub/sub + 序列化，按通道拆分，避免单个 TU 实例化全部消息模板。
6. **对象库 + unity 分组**：`cmd_misc`、`cmd_dds`、`hw_core`、`hw_dds`、`states`、`rl_control`、`core` 七个对象库；状态机 unity batch 8，胶水 unity batch 8。
7. **drdds 裁剪**：关闭 `rosidl_generator_py`；生成胶水 unity + `-O1`；`fastrtps_c/introspection_cpp` 关闭 unity；`fastrtps_cpp` 以 batch 16 unity。
8. **单图快速入口**：`tools/fast_build` 同时构建 drdds 与 s10；`add_dependencies(s10_core drdds__rosidl_generator_cpp)` 让消息生成先占满核心，再并行编译控制核心。

## 六、论文/资料检索

| 方向 | 代表资料 | 是否采用 | 原因 |
|---|---|---|---|
| Unity / Jumbo Build | CMake `UNITY_BUILD`；Qt 2019 博客（MinGW GCC 29%、MSVC 53% 加速） | 采用 | 本次最大收益来源；按依赖分组避免长 TU 串行 |
| PCH / 预编译头 | Qt/CMake PCH；rosidlcpp 预编译头 | 未采用 | 本负载实测 8 核 14.0→17.4 s，串行制作成本高于收益 |
| rosidlcpp（Rust 生成器） | FOSDEM 2026：生成快 30–300×，简化依赖 | 未采用 | 需替换 ROS 2 生成器工具链，超出“同工具链”条件；后续方向 |
| 预生成接口 | ROS 2 社区实践 | 未采用 | 把生成成本移出计时且易与消息定义漂移 |
| mold / LLD | 链接器基准 | 未采用 | 链接仅 0.19 s，不是瓶颈；且改变工具链 |
| ccache / distcc | 缓存/分布式编译 | 未采用 | 任务明确禁用缓存、只有单机 |
| C++20 modules | GCC 11 实验性支持 | 未采用 | 工具链不支持，改造风险高 |
| GPU 编译 | — | 不适用 | GCC/Clang 无 GPU 后端 |

## 七、复现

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

## 八、边界与待验证

- 标准 colcon 全量 8 核 0.392×A、4 核 0.508×A，未达到 0.20×A。主要固定成本是 drdds 包级前置（8 核约 3.8–4.4 s）与 rosidl 生成；4 核 drdds 约 6.2 s，已超过 0.20×A 的全部预算。
- 4 核快速入口 0.268×A；对象级 CPU 约 21.95 s，4 核理想下限约 5.49 s，已略高于 0.20×A 的 5.33 s；实际 7.15 s，差距来自调度与链接开销。
- 云端基线 22.92 s 与机载 RK3588 的约 172 s 基线不可直接换算；最终比例需官方 ARM 实机复测。
- 云端 x86 服务器没有 aarch64 交叉工具链和 ARM ROS sysroot，ARM 编译验证需在 S10/RK3588 或具备 ARM sysroot 的环境完成。
- 启动冒烟：基线与优化版前 8 行完全一致（`SAME_HEAD`），包括 `ResetJointError publish!!`。

## 九、数据

- `evidence/timing.csv`：colcon / fast、8/4 核、A/B 全部计时
- `evidence/console_8_A1.log`、`evidence/console_4_A1.log`：逐包耗时
- `evidence/base_smoke.log`、`evidence/opt_smoke.log`：启动输出对比
- `evidence/timeline_fast_8_A3.txt`、`evidence/timeline_objects.csv`：对象级时间线
- `docs/REPORT.md`：完整分析、策略矩阵与物理下限
- `scripts/bench.sh`：一键复测
