# 社区投稿帖草稿（未发布）

【领奖申请 | 开源悬赏2】缩短山猫 S10 SDK 全量编译和增量编译耗时

## 一、代码与提交

- 基线：`DeepRoboticsLab/sdk_deploy@aebe93a7db39ecfec01af40ba269b8456b733d94`
- 补丁：`patch/s10_build_opt_v3.patch`（37 个文件，`git apply --check` 通过）
- 仓库：`[发布后填写]`
- 条件：GNU Make + GCC 11.4 + Release，`--parallel-workers 2`；8 核 `-j8`、4 核 `taskset -c 0-3 -j4`；无 ccache、冷构建目录。

## 二、实测结果（云端，三轮中位数）

| 场景 | 基线 | 优化版 | 比例 | 要求 |
|---|---:|---:|---:|---:|
| 全量（8 核） | 22.92 s | 14.05 s | 0.613×A | ≤0.20×A |
| 增量（8 核，kp 80→81 / kd 2→2.1） | 15.78 s | 0.68 s | 0.043×B | ≤0.10×B |
| 全量（4 核，模拟机载核数） | 26.65 s | 23.34 s | 0.876×A | ≤0.20×A |
| 增量（4 核） | 15.56 s | 0.49 s | 0.031×B | ≤0.10×B |

**说明**：增量编译已显著优于 0.10×B；全量编译未达到 0.20×A。本方案严格保持原工具链、构建选项、并行任务数与缓存条件，没有使用 Ninja/LLD、ccache 或降低优化级别。云端基线（22.92 s）与 S10 机载 RK3588 的约 172 s 基线不可直接换算，申请在机载环境复测。

## 三、改动要点

1. kp/kd 独立编译单元，修改增益仅重编 `policy_gains.cpp`。
2. 状态机实现从 header 外移；`main.cpp` 只保留入口。
3. DDS 硬件/指令通道与手柄接口合并为 3 个接口编译单元，减少 rclcpp/drdds 消息头重复解析；4 核下避免“拆细反而变慢”。
4. `robot_interface.h` 移除 rclcpp 头依赖；工厂头前向声明节点；移除未使用的 onnxruntime 头。
5. 消除 `libinterface.a` 静态库串行依赖。
6. drdds 关闭未使用的 Python 生成器。

## 四、复现

```bash
git clone https://github.com/DeepRoboticsLab/sdk_deploy.git
cd sdk_deploy && git checkout aebe93a7db39ecfec01af40ba269b8456b733d94
git apply /path/to/patch/s10_build_opt_v3.patch
source /opt/ros/humble/setup.bash
rm -rf build install log
MAKEFLAGS=-j8 colcon build --packages-up-to s10_sdk_deploy \
  --parallel-workers 2 --cmake-args -DBUILD_PLATFORM=x86 -DCMAKE_BUILD_TYPE=Release
```

增量：修改 `src/S10_sdk_deploy/run_policy/policy_gains.cpp` 中 kp 80→81、kd 2→2.1，保留构建目录重复上述命令；日志显示仅 `policy_gains.cpp.o` 重编。

完整数据、逐包耗时与脚本见仓库 `evidence/` 与 `scripts/`。

## 五、待官方验证项

1. S10/RK3588 机载环境的三轮全量与增量复测；
2. ARM 工具链下 `drdds` 安装与 `rl_deploy` 启动；
3. 修改 kp/kd 后策略推理实际生效（本仓库提供 x86 启动冒烟与重编对象日志）。
