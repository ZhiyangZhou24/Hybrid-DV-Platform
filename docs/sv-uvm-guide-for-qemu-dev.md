# 写给 QEMU 开发者的 SystemVerilog / UVM 入门与当前 DUT 代码导读

> 目标读者：熟悉 QEMU（C 语言、设备模型、MemoryRegion、事件循环、futex/线程等），
> 但不了解 SystemVerilog（SV）、UVM、RTL 仿真和验证环境。
>
> 目标：先建立“SV/UVM 是什么、和 QEMU 怎么对应”的认知，再按步骤读懂当前
> OpenTitan DMA 协同仿真 DUT（`dma_dut_wrapper` + `dpi_bridge` + 测试台）。

阅读时配合以下两张已有图：
- `docs/figures/dma_arch_compare.svg` —— Verilator harness vs VCS + UVM 的结构与数据流
- `docs/figures/dma_call_graph.svg` —— DPI-C 函数 call 关系

本指南所有路径均相对 `uvm-qemu-cosim-full/`。

---

## 0. 先用 3 分钟跑一遍，建立感性认识

当前环境没有 VCS，但有 Verilator + 已编译好的 QEMU。先跑这两条：

```bash
cd uvm-qemu-cosim-full/sim

# 1) 纯 Verilator 单测：DMA 拷贝/宽度/FIXED/WRAP/SHA-256/错误路径
make dma-verilator

# 2) 真 QEMU + bare-metal guest + OpenTitan DMA（Verilator 非 UVM harness 替代 simv）
make dma-verilator-qemu
```

期望看到 `DMA_TB: PASS`、`DMA VERILATOR QEMU TEST: PASS`。
对应日志在：
- `/tmp/dma_verilator_run.log`
- `/tmp/dma_vr_qemu.log`
- `/tmp/dma_guest_uart.log`

如果跑通了，你已经看到了“QEMU 进程（C）<-> 共享内存 <-> 仿真器进程（SV）<-> DUT”
的闭环。下面解释每个词和文件。

---

## 1. 先建立全局图：QEMU 概念 ↔ SV/UVM 概念

### 1.1 两个进程的分工

```
进程 A：QEMU (C)                                进程 B：仿真器 (simv = VCS+C++ / Vdma_qemu_tb = Verilator)
┌──────────────────────────────┐               ┌──────────────────────────────────────┐
│ guest (Linux / bare-metal)   │               │  测试台 Testbench (SV/UVM)            │
│   │ MMIO load/store          │               │    ├─ DPI 桥 (dpi_bridge.sv 或       │
│   ▼                          │               │    │        dma_qemu_tb.sv)           │
│ vCPU TCG → axi-proxy 设备    │  /dev/shm     │    ├─ AXI driver / axi_if             │
│   （MemoryRegion 回调）       │◄─────────────►│    ├─ DUT = dma_dut_wrapper (RTL)     │
│   futex_wait(rsp_seq)        │  uvm_bridge   │    ├─ DDR/tlul_mem_shared (SV)        │
│ guest RAM (memory-backend-   │               │    └─ 监控/日志/断言 (可选)            │
│  file, share=on)             │◄─────────────►│    DPI RAM accessors → /dev/shm/uvm_ram│
└──────────────────────────────┘  uvm_ram      └──────────────────────────────────────┘
```

### 1.2 概念对照表（QEMU 开发者视角）

| QEMU 里熟悉的东西 | 本平台里的对应物 | 位置 |
|---|---|---|
| 设备寄存器读写回调 `MemoryRegionOps` | AXI slave 桥 `axi2tlul_bridge` + TL-UL slave `dma_reg_top` | `sim/sv/axi2tlul_bridge.sv`、`opentitan/hw/ip/dma/rtl/dma_reg_top.sv` |
| 设备模型（用 C 写的状态机/寄存器） | **DUT RTL**（用 SystemVerilog 写的可综合硬件描述）：`OpenTitan dma` | `opentitan/hw/ip/dma/rtl/dma.sv` |
| `qemu_set_irq()` 往 GIC 拉中断线 | DUT `irq` → `dpi_bridge_set_irq()` → QEMU `qemu_set_irq` | `sim/sv/dma_dut_wrapper.sv`、`dpi_bridge.c` |
| 设备 DMA（设备主动读写 guest RAM） | DUT 的 `host_tl_h` 主口 → `tlul_mem_shared` → DPI 访问 `/dev/shm/uvm_ram` | `sim/sv/tlul_mem_shared.sv` |
| guest memory `memory-backend-file,share=on` | 同一文件 `/dev/shm/uvm_ram` 被 QEMU 和仿真器 mmap | `sim/run_dma_verilator_qemu.sh` |
| futex/条件变量等待/唤醒 | `dpi_bridge_poll()` / `dpi_bridge_rsp()`（写 `req_seq`/`rsp_seq`，`FUTEX_WAKE`） | `sim/bridge/dpi_bridge.c` |
| QEMU 的 device model 测试（HMP/gdbstub） | bare-metal guest `guest/dma_test.c`（真实 CPU 指令发 MMIO）；或 UVM test | `sim/guest/dma_test.c` |
| QEMU 的 trace / printf 调试 | SV `$display` / UVM `uvm_info` / 波形（VCD/FSDB/Verdi） | 测试台代码 |
| 进程内 C 函数调用 | **DPI-C**（SystemVerilog 调 C 函数） | `sim/sv/cosim_dpi.svh`、`sim/bridge/dpi_bridge.c` |

> 核心理解：QEMU 的 `axi-proxy` 和仿真器的 `dpi_bridge` 之间不是函数调用，而是
> **共享内存 + futex**。仿真器侧的 SV 代码通过 `import "DPI-C"` 调 C 函数来读写共享内存；
> C 侧从不回调 SV（方向永远是 SV → C）。

---

## 2. SystemVerilog（SV）30 分钟速成（面向 C 程序员）

SystemVerilog = Verilog（硬件描述语言）+ 面向对象/约束/断言等验证扩展。
在本项目里，你会看到两类 SV：

1. **RTL（可综合）**：如 `dma.sv`、`axi2tlul_bridge.sv`、`tlul_mem_shared.sv`，
   描述硬件：寄存器、组合逻辑、时钟沿触发的状态机。
2. **测试台/验证（不可综合）**：如 `dma_tb_verilator.sv`、`dma_qemu_tb.sv`、
   `dma_smoke_test.sv`，描述“如何激励 DUT、如何检查”。

### 2.1 最小语法对照

| 概念 | C / QEMU 里的类似物 | SV 写法（本项目示例） |
|---|---|---|
| 模块/端口 | C 文件里的 struct + 函数集合、QEMU DeviceState | `module axi2tlul_bridge (input logic aclk, ...);` |
| 信号线 | 内存中的变量 / MMIO 寄存器位 | `logic [31:0] addr;`（4 态：0/1/X/Z） |
| 常量位宽 | `uint32_t` | `logic [31:0]`、`32'h4000_0000` |
| 时序逻辑 | `always` 里 `pthread`/状态机 | `always_ff @(posedge aclk or negedge aresetn)` |
| 组合逻辑 | 纯函数/组合计算 | `always_comb begin ... end` 或 `assign x = ...;` |
| 时序赋值 vs 组合赋值 | — | 时序用非阻塞 `<=`；组合用阻塞 `=`（见 2.2） |
| 接口/总线束 | 一组寄存器/函数指针 | `interface axi_if(...);`（把 AXI 各通道信号打包） |
| 结构体/枚举/包 | `struct`/`enum`/头文件 | `typedef struct packed { ... } ax_t;`、`typedef enum logic ...`、`package tlul_pkg;` |
| 调用 C 函数 | — | `import "DPI-C" function int dpi_bridge_poll(...);` |
| 打印 | `printf`/`fprintf` | `$display("...")` / `$sformatf` |
| 结束仿真 | `exit()` | `$finish` |
| 文件包含/路径 | `#include`、`-I` | `` `include "file.sv" ``、VCS `+incdir+dir` |
| 编译/运行 | `gcc` | VCS：`vcs ...`；Verilator：`verilator --binary --timing ...` |

### 2.2 最重要的规则：`<=` 与 `=`

在 `always_ff @(posedge aclk)` 里，硬件寄存器在**时钟上升沿**更新：

```systemverilog
always_ff @(posedge aclk or negedge aresetn) begin
  if (!aresetn)      state <= S_IDLE;      // 非阻塞：寄存器更新
  else               state <= next_state;
end
```

- `<=`（非阻塞）：等当前时钟沿所有逻辑都读完成旧值后，才一次性更新。
  等价于“寄存器”；**时序逻辑一律用它**。
- `=`（阻塞）：立即更新；用于 `always_comb`/`function`/`initial` 中的临时变量。
- 一个常见的 C 程序员 bug：在时序块里用 `=` 改寄存器，会导致同一拍内其他逻辑
  看到“新值”，和真实硬件不一致（仿真语义不同）。本项目 RTL 基本遵循：
  `always_ff`/`always @(posedge)` 里对模块寄存器用 `<=`，循环/临时计算用 `=`/自动变量。

### 2.3 时钟、复位、初始块

```systemverilog
initial begin
  aresetn = 1'b0;            // 仿真开始时拉低复位
  repeat (20) @(posedge aclk);
  aresetn = 1'b1;            // 20 拍后释放复位
end

initial aclk = 1'b0;
always #2 aclk = ~aclk;      // 250 MHz 时钟（半周期 2ns）
```

- `initial`：仿真开始时执行一次（测试台常用）；RTL 中一般只用于初始化存储器/断言。
- `@(posedge aclk)`：等到下一个时钟上升沿（`#2` 是延时 2ns）。
- `timescale`：由编译命令 `-timescale=1ns/1ps` 统一指定，本平台用 `1ns/1ps`。

### 2.4 结构体 / 包 / interface

**package**（类似头文件 + 命名空间）：OpenTitan 的 `tlul_pkg` 定义了 TL-UL 总线结构体：

```systemverilog
package tlul_pkg;
  typedef struct packed {
    logic a_valid; ...
    logic [31:0] a_address;
    logic [31:0] a_data;
    ...
  } tl_h2d_t;
  ...
endpackage
```

使用前要 `import tlul_pkg::*;`，并且**编译顺序上 package 必须在 module 之前**。

**interface**（把一组信号/协议打包）：见 `sim/sv/axi_if.sv`：

```systemverilog
interface axi_if(input logic aclk, input logic aresetn);
  logic [3:0]  awid;
  logic [31:0] awaddr;
  ...
  logic        awvalid;
  logic        awready;
  ...
endinterface
```

DUT/桥/驱动通过 `axi_if s_axi` 端口相连，避免把几十根信号逐个列在 module 端口上。

### 2.5 任务、函数、循环

- `task` 可以耗时间（含 `@(posedge)`、`#delay`）；`function` 不能耗时间、必须有返回值。
- 测试台里的 BFM（Bus Functional Model）任务一般写成 `task automatic`
  （automatic = 每次调用独立局部变量，类似 C 的栈变量）。

例：`sim/sv/dma_qemu_tb.sv` 里的 `axi_write(input addr, input data)`：
按 AXI 协议把 `awvalid/wvalid` 拉高，等 `awready/wready`，再等 `bvalid`。

### 2.6 DPI-C：SV 怎么调 C

- 在 SV 侧：`import "DPI-C" function int dpi_bridge_poll(input int dev, output int seq, ...);`
  （声明集中在 `sim/sv/cosim_dpi.svh` 和 `ram_dpi.svh`）。
- 在 C 侧：`sim/bridge/dpi_bridge.c` 实现同名 C 函数。
- 编译链接：VCS 用 `-CFLAGS "..." dpi_bridge.c`；Verilator 把 `.c` 文件当 C++ 编进可执行文件。
- **本平台不使用 `export "DPI-C"`**（C 不回调 SV）：vCPU 在 QEMU C 代码里 futex 阻塞，
  SV 每拍轮询共享内存；方向与“仿真器只有一个线程、只有它推进仿真时间”的设计一致。

> 为什么？如果 C 侧（QEMU 的 pthread）主动调进 SV task，等于外部线程重入仿真内核且
> 无法推进仿真时间。QEMU 的 `axi-proxy` 用 `MemoryRegionOps` 阻塞 + futex，SV 侧
> 每次 `@(posedge aclk)` 主动 `dpi_bridge_poll()` 取请求，是唯一可移植的方案。

---

## 3. UVM 20 分钟速成（只讲本项目用到的部分）

### 3.1 UVM 是什么？

UVM（Universal Verification Methodology）是构建在 SystemVerilog 上的**验证环境框架**，
提供：组件化（env/agent/driver/monitor）、事务级建模、测试/序列、配置（config_db）、
报告（uvm_info/error）、覆盖率、寄存器模型等。它的目标是让验证环境**可复用、可回归**。

但是：**它不改变 DUT 的功能**。我们的平台有两个等价入口：

- **Verilator 非 UVM harness**（`sim/sv/dma_qemu_tb.sv`）：一个普通 `module` 里的
  `initial` 循环，直接调 DPI + 内联 AXI BFM——最容易理解。
- **VCS + UVM**（`sim/sv/tb_dma_top.sv` + `dpi_bridge.sv` + `axi_master_agent.sv` +
  `uvm_env.sv` + `dma_smoke_test.sv`）：把同一套逻辑包装成 UVM 组件，便于扩展
  monitor/scoreboard/VIP/回归。

### 3.2 本项目用到的 UVM 核心概念（对照 C）

| UVM 术语 | 类比/含义 | 本项目文件 |
|---|---|---|
| `uvm_component` | 测试环境组件（有层级、有 phase） | `cosim_env`、`axi_master_agent`、`dpi_bridge` |
| `uvm_object` / `uvm_sequence_item` | 事务对象（可随机化/复制/打印） | `axi_item` |
| `uvm_test` | 测试入口（`+UVM_TESTNAME=...` 或 `run_test("...")` 选中的类） | `dma_smoke_test` |
| `build_phase` | 构造子组件、从 `uvm_config_db` 取配置（类似 QEMU 的 realize/init） | `cosim_env::build_phase` 等 |
| `connect_phase` | 连接组件间句柄/端口（类似 QEMU 里把 `drv` 指针赋给 `bridge.drv`） | `cosim_env::connect_phase` |
| `run_phase` | 主运行线程（测试开始后一直跑，直到 objection 全部 drop） | `dpi_bridge::run_phase`、`dma_smoke_test::run_phase` |
| `objection`（`raise/drop_objection`） | 告诉 UVM“还有活没干完，别结束仿真”；类似 QEMU 的引用计数/活跃事件 | `dma_smoke_test` raise 后 `wait(1'b0)` 永不 drop |
| `uvm_config_db` | 全局配置数据库（传 virtual interface、参数） | `tb_dma_top` set；`dpi_bridge` get `s_axi_vif`/`irq_vif` |
| factory：`type_id::create("name", this)` / `uvm_component_utils` | 按类型创建对象（宏注册） | 所有组件/事务类 |
| `uvm_info/uvm_error/uvm_fatal` | 日志（信息/错误/致命）；级别 `UVM_LOW` 等 | `[DPI_BR]` 日志 |
| driver / monitor / sequencer / sequence | 驱动事务到引脚 / 监视总线 / 产生事务 | 我们只有 `axi_master_driver`（直接由 `dpi_bridge` 调用），sequence 留给纯 UVM 测试 |
| `uvm_analysis_port` / TLM FIFO | 组件间事务广播/队列 | 当前尚未使用（后续加 monitor/scoreboard 时用） |
| SVA（SystemVerilog Assertions） | 协议/时序断言（类似 QEMU 里的 g_assert，但按周期检查） | OpenTitan `prim_assert`（VCS 打开，Verilator + `+define+SYNTHESIS` 关闭） |

### 3.3 我们的 UVM 环境长什么样（先看两个极简图）

**UVM 版的连接关系**：

```
tb_dma_top (module，顶层)
  ├─ aclk/aresetn 发生器
  ├─ axi_if s_axi_if   ── 与 dma_dut_wrapper.s_axi 连接
  ├─ irq_if irq_if_i   ── 与 dma_dut_wrapper.irq 连接
  ├─ dma_dut_wrapper dut
  └─ initial: uvm_config_db::set("s_axi_vif"/"irq_vif") + run_test()
        │
        ▼
   UVM test: dma_smoke_test (raise objection, wait)
        └─ cosim_env
             ├─ axi_master_agent
             │    └─ axi_master_driver (do_transfer → AXI 握手)
             └─ dpi_bridge (uvm_component)
                  ├─ build_phase: config_db 取 s_axi_vif/irq_vif; plusargs
                  ├─ run_phase: attach → set_ram/ram_map → ready → fork poll_loop/irq_loop
                  ├─ poll_loop: @(posedge aclk) dpi_bridge_poll()
                  │      → axi_item → drv.do_transfer() → dpi_bridge_rsp()
                  └─ irq_loop: @(posedge aclk) vif.irq → dpi_bridge_set_irq()
```

**对比 Verilator harness（非 UVM）**：`dma_qemu_tb.sv` 直接把上面
`dpi_bridge.sv` + `axi_master_driver` 里做的那些动作写在 3 个 `initial`/`forever` 循环里：
`poll_loop` 每拍 `dpi_bridge_poll` → `axi_write/axi_read` → `dpi_bridge_rsp`；
`irq_loop` 监测 `irq` → `dpi_bridge_set_irq`；初始化调
`dpi_bridge_attach/set_ram/ram_map/ready`。

> 所以在没有 VCS 的环境里，**看 Verilator harness 最容易理解整个流程**；
> 等看懂后再看 `dpi_bridge.sv`，它只是把同样的代码放进 `uvm_component::run_phase`
> 并用 `uvm_config_db` 取接口、用 `uvm_info` 打日志。

### 3.4 关键文件逐个看（UVM 版）

1. **`sim/sv/axi_item.sv`**（事务对象）
   - 继承 `uvm_sequence_item`；字段 `is_write/addr/size/wdata/rdata/resp`；
     `uvm_object_utils` 宏让 UVM factory 能创建它。
   - 类比：QEMU 里的一次 `MemTxAttrs + addr + data` 请求结构。

2. **`sim/sv/axi_master_agent.sv`**（driver）
   - `axi_master_driver extends uvm_component`；
     `do_transfer(axi_item t)` 按 `is_write` 调 `do_write()/do_read()`；
     里面是 AXI4 通道握手（`awvalid/awready` 等），用 `@(posedge vif.aclk)` 等时钟。
   - `build_phase` 从 `uvm_config_db#(virtual axi_if)::get(this,"","s_axi_vif",vif)`
     取接口（`virtual interface` = 指向接口实例的指针）。
   - `axi_master_agent` 只是包一层并创建 `drv`。

3. **`sim/sv/dpi_bridge.sv`**（我们自己的 UVM 组件，核心桥）
   - 顶部 `import "DPI-C" function ...`（来自 `cosim_dpi.svh`）。
   - `build_phase`：取 `s_axi_vif`/`irq_vif`，解析 plusargs
     `DPI_SHM/DPI_DEV/DPI_RAM/DPI_RAM_BASE/DPI_RAM_SIZE`。
   - `run_phase`：
     ```systemverilog
     dpi_bridge_attach(shm_path, dev_id);
     if (ram_size != 0) begin
       dpi_bridge_set_ram(ram_base, ram_size);
       dpi_bridge_ram_map(ram_path);
     end
     wait (vif.aresetn === 1'b1);
     repeat (2) @(posedge vif.aclk);
     dpi_bridge_ready(dev_id);
     fork poll_loop(); irq_loop(); join
     ```
   - `poll_loop`：每个时钟沿 `dpi_bridge_poll(dev_id, seq, addr, sz, is_write, wdata)`；
     若有请求：创建 `axi_item`，设置字段，调用 `drv.do_transfer(it)`，
     打印 `uvm_info("[DPI_BR]", ...)`，然后 `dpi_bridge_rsp(dev_id, seq, it.rdata, it.resp)`。
   - `irq_loop`：每个时钟沿检查 `irq_vif.irq` 是否变化，变化则 `dpi_bridge_set_irq()`。

4. **`sim/sv/uvm_env.sv`**（env）
   - `cosim_env` 创建 `agent` 和 `bridge`，在 `connect_phase` 中
     `bridge.drv = agent.drv;`（把 driver 句柄交给桥，避免通过 sequencer 绕一圈）。

5. **`sim/sv/dma_smoke_test.sv`**（test）
   - `build_phase` 创建 `env`；`run_phase` 里 `phase.raise_objection(this)` 后
     `wait (1'b0)`（永不 drop，保持仿真直到外部脚本杀掉/停止）。
   - 所有真实激励来自 QEMU/guest，不是 UVM sequence。

6. **`sim/sv/tb_dma_top.sv`**（top）
   - 产生 `aclk`（250MHz）、复位（20 拍后释放）；
   - 实例化 `axi_if s_axi_if(.aclk(aclk), .aresetn(aresetn))` 和 `irq_if`；
   - 实例化 `dma_dut_wrapper dut(... .s_axi(s_axi_if), .irq(irq_if_i.irq))`；
   - `initial`：`uvm_config_db::set(null, "*", "s_axi_vif", s_axi_if)`、
     同样设置 `irq_vif`；调用 `run_test()`（测试名由 `+UVM_TESTNAME=dma_smoke_test` 传入）。

7. **`sim/sv/tb_top.sv` + `regbank_dut.sv` + `m2_smoke_test.sv`**（更简单的 UVM 例子）
   - 如果你觉得 DMA 太复杂，先看这组：DUT 是一个 4 KiB 寄存器 bank，行为简单；
     `tb_top.sv` 与 `tb_dma_top.sv` 结构相同，只是 DUT 换成 `regbank_dut`。
     `make smoke`（需要 VCS；之前环境验证过）就是这组测试。

---

## 4. 当前 DUT 代码导读（OpenTitan DMA + 我们的 wrapper）

### 4.1 分层：哪些是“DUT RTL”，哪些是“桥/测试台”

| 层 | 文件（路径） | 作用 | 需要改吗？ |
|---|---|---|---|
| **DUT RTL**（第三方） | `opentitan/hw/ip/dma/rtl/dma.sv`、`dma_reg_top.sv`、`dma_reg_pkg.sv`、`dma_pkg.sv`（+ 45 个 prim/tlul/top 依赖，列表见 `proto/opentitan_dma/rtl_files.txt`） | 真正的 DMA 硬件：寄存器、FSM、TL-UL 主/从口、SHA2、中断生成 | 一般不改 |
| **DUT 封装（我们写的）** | `sim/sv/dma_dut_wrapper.sv` | 把 OpenTitan `dma` 的端口“适配”成平台统一接口：`S_AXI` + `irq`；tie-off 不用的 `ctn/sys/lsio/alert/racl`；3 个中断 OR 成 1 个 `irq` | 可改（接更多中断/端口） |
| **协议桥（我们写的）** | `sim/sv/axi2tlul_bridge.sv` | 把平台 `axi_if`（AXI4）的单拍寄存器读写翻成 DMA 的 TL-UL CSR 访问（含 `tlul_cmd_intg_gen`） | 可改 |
| **内存响应器（我们写的）** | `sim/sv/tlul_mem_shared.sv` | 接 DMA 的 `host_tl_h` 主口，把 TL-UL 读写转成对 `/dev/shm/uvm_ram` 的 DPI 访问（含 `tlul_rsp_intg_gen`） | 可改 |
| **DPI 桥（C）** | `sim/bridge/dpi_bridge.c/.h`、`sim/sv/cosim_dpi.svh`、`ram_dpi.svh`、`shared/bridge_abi.h` | 共享内存 ABI 与 C 函数（attach/poll/rsp/set_irq/ram_*） | 基本不改 |
| **测试台（Verilator 非 UVM）** | `sim/sv/dma_qemu_tb.sv`、`sim/sv/dma_tb_verilator.sv` | 无 VCS 时可运行的桥接 harness / 单测 | 可改（加测试） |
| **测试台（UVM/VCS）** | `sim/sv/dpi_bridge.sv`、`axi_item.sv`、`axi_master_agent.sv`、`uvm_env.sv`、`dma_smoke_test.sv`、`tb_dma_top.sv` | VCS + UVM 入口（与 Verilator harness 功能对等） | 可改（加 monitor/scoreboard） |
| **软件测试** | `sim/guest/dma_test.c`（bare-metal）；`sim/guest/*.S`、`link.ld` | 在 QEMU guest 里跑的真实软件，配置 DMA、等 IRQ、校验数据 | 可改（扩展测试） |
| **运行脚本** | `sim/Makefile`、`sim/run_dma_verilator*.sh`、`sim/dma_smoke.py` | 编译、启动、判 PASS/FAIL | 可改 |

**重要**：OpenTitan DMA 的寄存器接口不是 AXI，而是 **TL-UL**（TileLink Uncached
Lightweight，一种简单的 req/resp 总线，类似精简版 AXI-Lite）。所以 `axi2tlul_bridge`
是必需的“翻译层”。我们的平台对外仍是统一的 `axi_if` + `irq`，所以
`dpi_bridge`/QEMU 侧不用关心 DUT 内部是 TL-UL 还是 AXI。

### 4.2 OpenTitan DMA 本身：建议的阅读顺序

先读文档（比直接读 66KB 的 `dma.sv` 快得多）：

1. `opentitan/hw/ip/dma/README.md` —— 特性总览。
2. `opentitan/hw/ip/dma/doc/interfaces.md` —— 端口列表：
   - `clk_i` / `rst_ni`
   - `tl_d_i/tl_d_o`：寄存器 CSR 的 TL-UL 从口（32-bit 数据）
   - `host_tl_h_o/host_tl_h_i`：访问 OT 内部内存的 TL-UL 主口
   - `ctn_tl_h2d_o/ctn_tl_d2h_i`：访问 CTN 的 TL-UL 主口
   - `sys_o/sys_i`：访问 SoC 系统总线的自定义口（64-bit 地址/32-bit 数据）
   - `intr_dma_done_o` / `intr_dma_chunk_done_o` / `intr_dma_error_o`
   - `lsio_trigger_i`（硬件握手）
3. `opentitan/hw/ip/dma/doc/registers.md`（或 `data/dma.hjson`）—— CSR 偏移表，
   先记下面这些（与 `sim/guest/dma_test.c` 对应）：

   | Offset | 名称 | 作用 |
   |---|---|---|
   | 0x00 | INTR_STATE | 中断状态（RO；done=bit0, chunk_done=bit1, error=bit2） |
   | 0x04 | INTR_ENABLE | 中断使能（bit0/1/2） |
   | 0x10/14 | SRC_ADDR_LO/HI | 源地址 64-bit |
   | 0x18/1c | DST_ADDR_LO/HI | 目的地址 64-bit |
   | 0x20 | ADDR_SPACE_ID | src_asid[3:0] / dst_asid[7:4]；复位 0x77（OT internal=0x7） |
   | 0x24/28 | ENABLED_MEMORY_RANGE_BASE/LIMIT | DMA 可用地址范围（base/limit，inclusive） |
   | 0x2c | RANGE_VALID | 必须写 1（即使 src/dst 都是系统总线） |
   | 0x38/3c | TOTAL_DATA_SIZE / CHUNK_DATA_SIZE | 字节数（非零） |
   | 0x40 | TRANSFER_WIDTH | 0=1B, 1=2B, 2=4B（复位 2） |
   | 0x44 | CONTROL | bit31=go；bit8=initial_transfer；bit3:0=opcode（0=COPY，1/2/3=SHA256/384/512） |
   | 0x48/4c | SRC_CONFIG / DST_CONFIG | bit0=increment；bit1=wrap |
   | 0x50 | STATUS | bit0=busy(RO)；bit1=done(W1C)；bit3=error(W1C)；bit5=chunk_done(W1C) |
   | 0x54 | ERROR_CODE | bit0..7 各类错误（bit0=src_addr,1=dst_addr,2=opcode,3=size,4=bus,5=base_limit,6=range_valid,7=asid） |
   | 0x58..0x94 | SHA2_DIGEST_0..15 | inline hash 结果 |

4. `opentitan/hw/ip/dma/doc/programmers_guide.md` 和
   `doc/theory_of_operation.md` —— 软件配置顺序：
   设 range base/limit → `RANGE_VALID=1` → 设 SRC/DST/ADDR_SPACE_ID →
   `TOTAL/CHUNK_DATA_SIZE` → `TRANSFER_WIDTH` → `SRC/DST_CONFIG` →
   写 `CONTROL = go | initial_transfer | opcode` → 等 `STATUS.done` 或中断 →
   清 `STATUS` W1C。
5. 再看 RTL（先扫结构，别逐行读）：
   - `rtl/dma_pkg.sv`：类型/枚举（`dma_ctrl_state_e` 状态机编码、
     `sys_req_t`/`sys_rsp_t`、`asid_encoding_e`、`opcode_e`）。
   - `rtl/dma_reg_pkg.sv` + `rtl/dma_reg_top.sv`：自动生成的寄存器块。
     `dma_reg_top` 把 TL-UL 请求（`tl_i`）经 `tlul_adapter_reg` 转成
     `reg2hw`（软件→硬件）和 `hw2reg`（硬件→软件）信号；**你不需要读 100KB
     的每个寄存器，只需要知道：CSR 偏移 → `reg2hw.<name>.q` / `hw2reg.<name>.d`**。
   - `rtl/dma.sv`：核心状态机/引擎。关键搜索点：
     - `module dma` 端口列表（对应 `interfaces.md`）
     - `ctrl_state_q` / `dma_ctrl_state_e`：主 FSM（`DmaIdle` → `DmaAddrSetup`
       → `DmaSendRead` → `DmaWaitReadResponse` → `DmaSendWrite` →
       `DmaWaitWriteResponse` → 完成/`DmaError`；inline hash 时加 `DmaSha*`）
     - `reg2hw.control.go` / `initial_transfer` / `src_addr_lo` 等：CSR 怎么被
       引擎使用；`always_comb` 里的错误检查（`next_error[...]`）
     - `dma_host_read/write`、`dma_ctn_read/write`、`dma_sys_read/write`：
       按 `src_asid`/`dst_asid` 选择走哪个主口（默认 0x7 走 `host_tl_h`）
     - `prim_sha2_32 u_sha2`：inline hash
     - 底部 `prim_intr_hw` ×3：生成 `intr_dma_done_o/chunk_done_o/error_o`
   - 可选：`opentitan/hw/ip/dma/dv/tb/tb.sv` 和 `dv/env/dma_sys_tl_if.sv`
     （OpenTitan 官方 DV 环境，用 `tl_agent`/RAL；我们的 `axi2tlul_bridge`
     和 `tlul_mem_shared` 是轻量自研版本）。

### 4.3 我们自己的桥/DUT wrapper：建议的阅读顺序

按“从 C 熟悉区向 SV/UVM 陌生区”的顺序：

1. **`shared/bridge_abi.h`**（C 结构）
   - 就是两个进程共享的协议：`BridgeHeader`（432B：magic/version/struct_size/
     n_dev/ready/ram_base/ram_size/dev[8]）和 `BridgeDev`（48B/槽：req_seq/
     is_write/addr/size/wdata/rsp_seq/resp/rdata/irq_level）。
   - 类比：QEMU 设备寄存器 + 共享内存队列。
   - 关注 `req_seq++`（release）/`rsp_seq=seq`（release）+ futex 的握手语义。

2. **`sim/bridge/dpi_bridge.c` / `.h`**
   - 先看 `dpi_bridge_attach`：open/mmap `/dev/shm/uvm_bridge`，校验
     magic/version/size，绑定 `dev[dev_id]` 槽。
   - `dpi_bridge_set_ram`/`ram_map`：把 `/dev/shm/uvm_ram` mmap 到 `g_ram`
     （数据面）。
   - `dpi_bridge_poll`：读 `req_seq` vs `rsp_seq` 判断有没有请求，返回请求字段。
   - `dpi_bridge_rsp`：写 `rdata/resp`，`rsp_seq = seq`，`FUTEX_WAKE` 唤醒 QEMU vCPU。
   - `dpi_bridge_set_irq`：写 `irq_level`。
   - `dpi_bridge_ram_valid/read32/write32/read64/write64`：边界检查后读写 mmap 的
     共享 RAM（供 `tlul_mem_shared` 调用）。
   - 这些都是纯 C，读起来就是 QEMU 风格的代码。

3. **`sim/sv/axi_if.sv`**
   - 接口定义（AW/W/B/AR/R 五通道 + `aclk/aresetn`）。对比 QEMU 的
     `MemoryRegionOps`：AXI 把一次读写拆成地址/数据/响应三个握手通道，
     是一个**异步多拍**协议（单拍也要几拍）。

4. **`sim/sv/axi2tlul_bridge.sv`**（最值得细读的 SV 模块，约 260 行）
   - 对 `axi_if` 是从设备（驱动 `awready/wready/bvalid/...`），对 DMA 是 TL-UL 主机
     （输出 `tl_o`：`tl_h2d_t`，输入 `tl_i`：`tl_d2h_t`）。
   - `wr_map`（`always_comb`）：把 AXI 64-bit 的 `awaddr/wdata/wstrb` 按字节映射到
     最多两个 32-bit TL-UL word 的地址/mask/data（8B 拆两笔 4B，`addr[2:0]` lane）。
   - `rd_assemble`：把从 TL-UL 读回的 32-bit word 放回 AXI 64-bit `rdata` 的正确字节 lane。
   - `tl_req`（`always_comb`）：根据状态输出 TL-UL 请求：
     - 写用 `PutPartialData`，`a_size=2`（4B），word 对齐地址，`a_mask` 来自 wstrb；
     - 读用 `Get`，`a_size=2`，`a_mask=4'hf`；
   - `tlul_cmd_intg_gen u_cmd_intg`：给 TL-UL 请求加 `a_user.cmd_intg/data_intg`
     （OpenTitan `dma_reg_top` 里的 `tlul_cmd_intg_chk` 会检查；缺了会报完整性错误/alert）。
   - FSM（`always_ff`）状态：`S_IDLE → S_WR_ISSUE → S_WR_WAIT → S_BRESP`（写），
     `S_IDLE → S_RD_ISSUE → S_RD_WAIT → S_RRESP`（读）；`tl_i.a_ready` 表示
     TL-UL 接受请求，`tl_i.d_valid` 表示 TL-UL 响应返回；`tl_i.d_error` → AXI `SLVERR`。
   - **读这块时拿 QEMU 的 MMIO 模型对照**：`MemoryRegionOps::write` 一次调用 = 这里
     一笔 AXI + 1~2 笔 TL-UL；`vCPU` 阻塞 = 这里等 `tl_i.a_ready`/`tl_i.d_valid`
     的真实时钟拍（每拍 4ns）。

5. **`sim/sv/tlul_mem_shared.sv`**（约 100 行）
   - TL-UL 从设备（DMA 的 `host_tl_h` 主机口接进来）：接收 `Get/PutFullData/PutPartialData`，
     调 `dpi_bridge_ram_base/size/valid/read32/write32` 访问共享 RAM；`d_error=1`
     表示越界（DMA 会置 `DmaBusErr`）。
   - `tlul_rsp_intg_gen u_rsp_intg_gen`：生成响应完整性位（DMA 的 `tlul_adapter_host`
     默认会检查响应完整性）。
   - 一个简单的 `always @(posedge clk_i)` 状态机：`a_ready = !d_valid_q`；收到请求后在下一拍
     `d_valid=1` 返回 `AccessAckData`（读）/`AccessAck`（写）。

6. **`sim/sv/dma_dut_wrapper.sv`**
   - 把 `axi2tlul_bridge`（CSR）、`tlul_mem_shared`（内存）、OpenTitan `dma`
     连起来；tie-off `ctn`（`TL_D2H_DEFAULT`）、`sys`（`SYS_RSP_DEFAULT`）、
     `lsio_trigger`、`alert_rx`（`ALERT_RX_DEFAULT`）、`racl_policies`（默认）。
   - `assign irq = intr_done | intr_chunk | intr_err;`（3 个中断 OR 成 1 条，
     因为 QEMU `axi-proxy` 当前只有 1 条线，接 GIC SPI 48）。
   - 对外端口只有 `aclk/aresetn`、`axi_if s_axi`、`output logic irq`。
   - 这就是当前完整的“DUT”。

7. **`sim/sv/dma_qemu_tb.sv`**（Verilator 非 UVM harness，最容易读的入口）
   - 实例化 `axi_if` + `dma_dut_wrapper` + `dpi_bridge.c` 的 DPI import。
   - `init`：`dpi_bridge_attach` → `set_ram` → `ram_map` → 复位释放 → `ready`。
   - `axi_write/axi_read`：简单 AXI BFM（把 32-bit 数据移位到 `addr[2:0]` lane，
     跑 AW/W/B 或 AR/R 握手）。
   - `poll_loop`：每拍 `dpi_bridge_poll` → 调 AXI BFM → `dpi_bridge_rsp`。
   - `irq_loop`：`irq` 变化 → `dpi_bridge_set_irq`。
   - **和 `dpi_bridge.sv` 一一对应**：读透这个文件后，`dpi_bridge.sv` 就只是把
     `init`/`poll_loop`/`irq_loop` 挪进 UVM 的 `run_phase`/`fork`/`uvm_component`
     并改用 `axi_master_driver`。

8. **`sim/sv/dma_tb_verilator.sv`**（功能测试台，不接 QEMU）
   - 直接用 AXI BFM 写 DMA CSR，初始化/校验共享 RAM（DPI），覆盖 4B/1B/2B、
     FIXED、WRAP、SHA-256、7 类错误。它是学习“DMA 怎么配置/怎么工作”的最佳实例，
     因为可以一步步读，不涉及 QEMU/shared-memory 握手。

9. **`sim/guest/dma_test.c`**（软件侧验收）
   - bare-metal AArch64 guest：GICv3 初始化 + `dma_wr()`/`dma_rd()` 宏 + 配置序列 +
     `wfi` 等中断 + handler 清 `STATUS` + 数据比对。
   - 对照 `opentitan/sw/device/lib/dif/dif_dma.c` 和
     `opentitan/sw/device/tests/dma_inline_hashing.c` 看真实软件用法。

### 4.4 一次寄存器写 + DMA 拷贝 + 中断的完整走读

以 `guest/dma_test.c` 写 `CONTROL (0x44) = 0x80000100` 为例：

1. guest 执行 `*(volatile u32 *)(0x0e000044) = 0x80000100`（MMIO store）。
2. QEMU TCG → `address_space_rw` → `axi-proxy` 的 `MemoryRegionOps::write`
   → `axi_proxy_xfer()`：
   - `slot->addr=0x44, size=4, is_write=1, wdata=0x80000100`
   - `req_seq++`（release）→ `futex_wait(rsp_seq)`（vCPU 阻塞）。
3. 仿真器 `dma_qemu_tb.sv`（或 `dpi_bridge.sv`）下一拍 `dpi_bridge_poll()` 看到
   `req_seq != rsp_seq`，返回 `seq/addr/size/is_write/wdata`。
4. 构造 `axi_item`（Verilator harness：直接调 `axi_write(0x44, 0x80000100)`）：
   - AXI AW/W 握手 → `axi2tlul_bridge` `wr_map`：`wstrb=0x0f, wdata` 放在正确 lane；
     `wr_waddr0=0x44, wr_mask0=0xf, wr_data0=0x80000100`。
   - `tl_req` 输出 TL-UL `PutPartialData a_address=0x44 a_size=2 a_mask=4'hf
     a_data=0x80000100`；`tlul_cmd_intg_gen` 补 `a_user.cmd_intg/data_intg`。
   - OpenTitan `dma_reg_top` 的 `tlul_adapter_reg` 接受请求，写 `control` 寄存器
     （go/initial_transfer/opcode），返回 `AccessAck`。
   - `axi2tlul_bridge` 收到 `d_valid`，返回 AXI B 响应 `OKAY`；driver 完成。
5. `dpi_bridge_rsp(seq, rdata=0, resp=OKAY)`：写 `rdata/resp`，`rsp_seq=seq`，
   `FUTEX_WAKE` → QEMU vCPU 从 `axi-proxy` 返回，guest 继续执行下一条指令。
6. 同时，OpenTitan `dma.sv` 状态机在 `DmaIdle` 看到 `reg2hw.control.go.q=1`
   → `DmaAddrSetup` → `DmaSendRead`：通过 `host_tl_h_o` 发 TL-UL `Get`
   到源地址（如 `0x40100000`）。
7. `tlul_mem_shared.sv` 收到 `Get`：`dpi_bridge_ram_base()`/`ram_valid()`
   检查地址，`dpi_bridge_ram_read32(off)` 读 `/dev/shm/uvm_ram`（与 guest 写源缓冲区
   是同一份文件），返回 `AccessAckData` + 数据（含响应完整性位）。
8. DMA 再通过 `host_tl_h` 发 `PutPartialData` 写目的地址；`tlul_mem_shared` 调
   `dpi_bridge_ram_write32` 写共享 RAM。
9. 传输完成（`transfer_byte >= total_data_size`）：`dma.sv` 置 `STATUS.done`、
   `INTR_STATE.dma_done=1`，`intr_dma_done_o=1` → wrapper OR → `irq=1`。
10. `dma_qemu_tb.sv` 的 `irq_loop`（或 `dpi_bridge.sv` 的 `irq_loop`）检测到 `irq`
    变化，调 `dpi_bridge_set_irq(dev, 1)` → 写 `BridgeDev.irq_level=1`。
11. QEMU `axi-proxy` 在每笔事务后 + 10µs 虚拟定时器采样 `irq_level` →
    `qemu_set_irq()` → GICv3 SPI 48（INTID 80）→ 唤醒 guest WFI → EL1 IRQ vector
    (`guest/vectors.S` 0x280) → `irq_handler()`。
12. handler 通过 MMIO 读 `INTR_STATE`/`STATUS`/`ERROR_CODE`（同样的 1~5 步），
    然后写 `STATUS=0x2e`（W1C 清 done/error/chunk_done），DMA 清状态 → `irq` 变 0 →
    仿真器 `irq_loop` 调 `dpi_bridge_set_irq(0)` → QEMU 定时器/事务后采样清 GIC →
    handler 写 `ICC_EOIR1_EL1`。
13. guest 校验目标缓冲区数据，打印 `[guest] DMA PASS`。

> 如果只想先理解“一笔寄存器读写”，可忽略 6~12，看 `make dma-verilator-qemu` 里
> QEMU/guest + harness 的日志。若按 QEMU 习惯，可以把这一圈理解为：
> `MMIO → 设备模型（`dma_reg_top`/`dma.sv`）→ DMA 回调/主口 → 内存模型 → IRQ 回调`。

---

## 5. 按步骤动手（建议 1~2 天走完）

### Step 0：环境/构建命令确认

```bash
cd uvm-qemu-cosim-full/sim
make guest/dma_test.elf     # clang + ld.lld 编译 bare-metal guest（不需要 VCS）
make dma-verilator          # 纯 Verilator 单测（不需要 QEMU/VCS）
make dma-verilator-qemu     # QEMU + guest + DMA + Verilator harness（不需要 VCS）
```

看 `sim/Makefile` 里的 `$(SIMV_DMA)`、`dma-verilator`、`dma-verilator-qemu`
三个目标，了解各文件如何被编译/启动。

### Step 1：从最熟的 C 侧入手

读：
- `shared/bridge_abi.h`
- `sim/bridge/dpi_bridge.h`、`dpi_bridge.c`
- `sim/sv/cosim_dpi.svh`、`sim/sv/ram_dpi.svh`

对照 `sim/run_dma_verilator_qemu.sh` 看两个进程如何通过 `/dev/shm/uvm_bridge`
和 `/dev/shm/uvm_ram` 连接。

可以跑一个最小 M1 实验（不涉及 DMA/QEMU guest，只需 C stub + QEMU HMP）：

```bash
cd uvm-qemu-cosim-full/sim
make bridge/test_bridge
rm -f /dev/shm/uvm_bridge
./bridge/test_bridge &                     # 扮演 SV 端，偏移 0 返回 0xdeadbeef
# 另开终端：
printf 'xp /1wx 0x0e000000\nquit\n' | \
  ../../qemu/build/qemu-system-aarch64 -M virt,uvm-proxy=on,gic-version=3 \
  -cpu cortex-a57 -m 256 -S -display none -serial none -monitor stdio
# 期望看到 0xdeadbeef（QEMU axi-proxy → shm → C stub 返回）
```

这一步能让你确认 QEMU `axi-proxy` 的 MMIO 路径与共享内存接口（和 DMA/QEMU guest 无关）。

### Step 2：读最简单的 SV 测试台 + 一个 SV 模块

读：
- `sim/sv/axi_if.sv`（接口）
- `sim/sv/dma_tb_verilator.sv`（最简单的非 UVM 单测，无 QEMU）
- `sim/sv/dma_dut_wrapper.sv`
- `sim/sv/axi2tlul_bridge.sv`（重点看 `wr_map`、`tl_req`、FSM）
- `sim/sv/tlul_mem_shared.sv`

读完后跑 `make dma-verilator`，对照 `/tmp/dma_verilator_run.log` 看
`STATUS.done after 16 polls`、`DMA_TB: PASS` 对应哪些 AXI/DMA 动作。

### Step 3：读 OpenTitan DMA 文档 + RTL 索引

按 4.2 节顺序读 `doc/registers.md` / `interfaces.md` / `programmers_guide.md`；
用命令快速定位 RTL 关键段：

```bash
cd $UVM_ROOT/opentitan
# 看模块端口/状态机/关键寄存器信号
rg -n "module dma|ctrl_state_q|DmaIdle|DmaAddrSetup|DmaSendRead|DmaSendWrite|prim_intr_hw" hw/ip/dma/rtl/dma.sv | head -40
rg -n "tlul_cmd_intg_chk|tlul_adapter_reg|intr_state" hw/ip/dma/rtl/dma_reg_top.sv | head -20
# 参考软件用法
sed -n '1,120p' sw/device/lib/testing/dma_testutils.c
```

重点理解：`reg2hw.control.go` 如何启动状态机、`dma_host_read/write` 怎么按
`src_asid`/`dst_asid` 选择 `host_tl_h`、`prim_intr_hw` 怎么产生中断。

### Step 4：读 QEMU ↔ 仿真器桥（对比两个版本）

读：
- `sim/sv/dma_qemu_tb.sv`（Verilator harness，先读）
- `sim/sv/dpi_bridge.sv` + `sim/sv/axi_item.sv` + `sim/sv/axi_master_agent.sv`
- `sim/sv/uvm_env.sv` + `sim/sv/dma_smoke_test.sv` + `sim/sv/tb_dma_top.sv`
- `sim/guest/dma_test.c`
- 对照图 `docs/figures/dma_call_graph.svg`：

**读法建议**：每读一个函数，在 QEMU 侧找对应物：
- `dpi_bridge_poll` ↔ QEMU `axi_proxy_xfer` 的 `req_seq++`/`futex_wait`
- `dpi_bridge_rsp` ↔ `rsp_seq=seq`/`FUTEX_WAKE`
- `dpi_bridge_ram_read32/write32` ↔ QEMU 对 guest RAM 的 `memory-backend-file` mmap
- `irq_loop`/`dpi_bridge_set_irq` ↔ QEMU `qemu_set_irq`/GIC

### Step 5：跑 QEMU + guest 全链路并读日志

```bash
cd uvm-qemu-cosim-full/sim
make dma-verilator-qemu
```

打开/查看：
- `/tmp/dma_guest_uart.log` —— guest 侧：`DMA test start`、`IRQ count=... intid=0x50`、`DMA PASS`
- `/tmp/dma_vr_qemu.log` —— 桥/IRQ：`[VR] ram mapped`、`[VR] bridge ready`、`[VR] irq -> 1/0`
- `/tmp/dma_qemu.log` —— QEMU stderr/stdout

然后看 `sim/sv/dma_qemu_tb.sv` 和 `sim/guest/dma_test.c`，把日志里的数字与代码对应：
- `0x40100000`/`0x40200000` 来自 `dma_test.c` 的 `SRC_BASE`/`DST_BASE`；
- `intid=0x50` = 80 = GIC SPI 48（`dma_dut_wrapper` 的 `irq` 接在 QEMU `virt` 的
  `create_uvm_proxy()` 的 `VIRT_UVM_PROXY_IRQ=48`）；
- `status=0x2` = `STATUS.done`，`intr_state=0x1` = `INTR_STATE.dma_done`。

### Step 6：如果有 VCS（或在有 VCS 的机器上）

```bash
cd uvm-qemu-cosim-full/sim
make dma-smoke      # 编译 simv_dma（UVM）+ QEMU + guest
```

第一次跑关注：
- `simv_dma` 编译是否通过（OpenTitan 48 个 RTL 文件 + UVM 文件 + `dpi_bridge.c`）；
- `+DPI_RAM_SIZE=10000000` 是否被 `dpi_bridge.sv` 正确解析（日志应有
  `ram mapped: /dev/shm/uvm_ram base=0x40000000 size=0x10000000`）；
- `uvm_info "[DPI_BR]"` 日志是否按预期出现；
- OpenTitan `prim_assert` 是否报错（这是 Verilator `+define+SYNTHESIS` 关掉的部分）。

### Step 7：几个安全的动手练习

这些改动都不会碰 OpenTitan RTL，适合练手：

1. **在 `dma_qemu_tb.sv` 的 `axi_write` 里加 `$display`**，打印 `addr/data`；
   重新 `make dma-verilator-qemu`，观察 CSR 配置的写入顺序。
2. **改 `guest/dma_test.c` 的 `XFER_BYTES`**（256→64 或 1024），重编 guest 并跑
   `make dma-verilator-qemu`，确认拷贝大小变化/数据校验逻辑。
3. **`dma_tb_verilator.sv` 里加一个错误测试**：例如把 `RANGE_VALID` 写 0，观察
   `STATUS.error` 和 `ERROR_CODE.range_valid_error`（bit6）。
4. **在 `tlul_mem_shared.sv` 的读/写路径加 `$display`**，观察 DMA 访问的 TL-UL 地址
   （对应 `host_tl_h_o` 的 `a_address`）与 guest 的 `SRC_BASE`/`DST_BASE` 地址关系；
5. **尝试修改 `axi2tlul_bridge` 的 `wr_map`**：故意按 4B 对齐改一下，观察 8B/非对齐
   访问会发生什么错误（改前先 `git`? 当前工作区不是 git；先备份文件）。
6. **用 Verilator 波形**（可选）：在 `run_dma_verilator.sh` 的 Verilator 命令里加
   `--trace --trace-structs`，测试台加 `$dumpfile("dma.vcd"); $dumpvars;`，用
   GTKWave/Verdi 看 AXI/TL-UL 握手（本项目默认不加波形以保持快速）。

---

## 6. 常见坑（C/QEMU 开发者最容易踩的）

1. **`always_ff` 里用 `=`**：寄存器必须用 `<=`；组合逻辑/临时变量在
   `always_comb`/`always` 里用 `=`。
2. **信号在同一拍读写**：时序块里读到的值是本拍上升沿**之前**的值；新值在 NBA
   阶段更新，下一拍才可见。写 testbench 时用 `@(negedge)` 驱动、`@(posedge)` 采样
   可避免竞态（本项目 Verilator harness/testbench 就是这个风格）。
3. **4 态 X/Z**：未初始化/未连接的信号是 X；仿真中若看到 X 传出，优先检查复位、
   端口连接和 tie-off（例如 `dma_dut_wrapper` 的 `ctn/sys/alert/racl`）。
4. **TL-UL 完整性位**：`dma_reg_top` 有 `tlul_cmd_intg_chk`，主机必须产生合法
   `a_user.cmd_intg/data_intg`；DMA 主口 `tlul_adapter_host` 检查响应完整性，从设备
   必须用 `tlul_rsp_intg_gen` 生成 `d_user`。忘了会报 intg_err/alert，而不是普通功能错误。
5. **DMA 的“状态型”中断不能写 INTR_STATE 清**：DMA 的 `INTR_STATE` 是 RO
   （Status 型），要写 `STATUS (0x50)` 的 W1C 位（done=bit1, error=bit3,
   chunk_done=bit5）让根因消失，中断线才会撤销。
6. **DMA 配置约束**：`RANGE_VALID=1`、base≤limit、TOTAL/CHUNK 非零、4B 宽度要求
   src/dst 4B 对齐、OT/CTN ASID 高 32 位地址必须为 0；否则 DMA 根本不启动并置
   `ERROR_CODE` 对应位。
7. **`+define+SYNTHESIS` vs `-assert svaext`**：Verilator 构建用
   `+define+SYNTHESIS` 让 OpenTitan `prim_assert` 宏变空（不检查 SVA）；VCS 构建用
   `-assert svaext` 打开断言。两边功能一致，但 VCS 可能报你在 Verilator 看不到的断言。
8. **包/文件编译顺序**：`package` 必须先于使用它的 module；OpenTitan 文件清单
   （`proto/opentitan_dma/rtl_files.txt`）已经把 package 排在前面，别随意重排。
9. **仿真时间 vs 墙钟**：SV 里 `#2` 是仿真 2ns，不是 2 毫秒；QEMU 与仿真器只有
   通过共享内存的阻塞/唤醒同步，没有全局时钟（没有 `-icount` 时 QEMU 虚拟时钟也
   不是逐指令对齐的）。
10. **DPI 参数格式**：`dpi_bridge.sv` 的 `$value$plusargs("DPI_RAM_SIZE=%h", ram_size)`
    是从 `+DPI_RAM_SIZE=10000000` 解析十六进制；如果日志没有 `ram mapped`，先查
    plusarg 格式/位置。

---

## 7. 术语速查（Cheat Sheet）

| 术语 | 一句话解释 |
|---|---|
| **SV (SystemVerilog)** | Verilog 的超集：硬件描述 + 验证语言（类、随机、断言、DPI、接口） |
| **RTL** | 寄存器传输级，可综合成门级电路的硬件描述（`dma.sv` 等） |
| **TB (Testbench)** | 测试台，不可综合，产生激励/检查响应（`dma_qemu_tb.sv`/`tb_dma_top.sv`） |
| **DUT (Design Under Test)** | 被验证的设计（本项目：`dma_dut_wrapper` 包含 OpenTitan `dma`） |
| **UVM** | 基于 SV 的验证方法学/类库（component、phase、config_db、factory、报告等） |
| **DPI-C** | SystemVerilog 与 C 的接口；`import "DPI-C"` 让 SV 调 C，`export "DPI-C"` 让 C 调 SV（本项目不用 export） |
| **BFM (Bus Functional Model)** | 引脚级总线驱动模型，如 `axi_write()/axi_read()`、AXI driver |
| **TL-UL** | TileLink Uncached Lightweight，OpenTitan 的简单 req/resp 总线（寄存器/内存访问） |
| **AXI4** | ARM 总线的读写通道协议（AW/W/B/AR/R 通道握手）；`axi_if.sv` 定义其信号 |
| **interface** | SV 的信号打包体，如 `axi_if`、`irq_if` |
| **virtual interface** | 指向某个 interface 实例的“句柄”（UVM 组件通过 config_db 获取，用来驱动硬件信号） |
| **uvm_component** | 有层级/phase 的验证组件（env/agent/driver/bridge） |
| **uvm_sequence_item** | 事务对象（如 `axi_item`：一次寄存器读写） |
| **uvm_test** | 测试入口类，`run_test()`/`+UVM_TESTNAME` 选择 |
| **phase** | UVM 生命周期（build_phase/connect_phase/run_phase...） |
| **objection** | 阻止 UVM 提前结束仿真的计数 |
| **uvm_config_db** | 全局配置存储，用来传 virtual interface/参数 |
| **factory** | UVM 对象/组件创建机制（`type_id::create`/`uvm_component_utils`） |
| **SVA** | SystemVerilog Assertions，按周期检查协议/时序的断言 |
| **VIP** | Verification IP，第三方提供的标准协议模型/检查器（如 USB3 VIP） |
| **scoreboard** | 比对预期结果与实际结果的组件（后续给 DMA 加） |
| **coverage** | 功能/代码覆盖率 |
| **Verdi / DVE / GTKWave** | 波形查看/调试工具；Verdi 调试 FSDB/VCD |
| **VCS** | Synopsys 商用仿真器（支持 UVM、SVA、DPI）；本机当前无 VCS，用 Verilator 替代 |
| **Verilator** | 开源 SV 仿真器（高速，UVM 支持有限；本项目只用于非 UVM harness/单测） |

---

## 8. 文件地图（从哪看起）

```
uvm-qemu-cosim-full/
├── shared/bridge_abi.h                 ← Step 1：共享内存 ABI（C）
├── sim/bridge/dpi_bridge.c/.h          ← Step 1：DPI-C 函数实现（C）
├── sim/sv/cosim_dpi.svh, ram_dpi.svh   ← Step 1/2：DPI import 声明
├── sim/sv/axi_if.sv, axi_item.sv       ← Step 2：AXI 接口与事务
├── sim/sv/axi2tlul_bridge.sv           ← Step 2：AXI→TL-UL CSR 桥（重点读）
├── sim/sv/tlul_mem_shared.sv           ← Step 2：TL-UL 内存响应器（DPI RAM）
├── sim/sv/dma_dut_wrapper.sv           ← Step 2：当前 DUT（wrapper）
├── sim/sv/dma_tb_verilator.sv          ← Step 2：功能/错误路径单测
├── sim/sv/dma_qemu_tb.sv               ← Step 4：Verilator QEMU harness（先读）
├── sim/sv/dma_qemu_tb.sv vs dpi_bridge.sv  ← Step 4：非 UVM vs UVM 对照
├── sim/sv/dpi_bridge.sv, axi_master_agent.sv, uvm_env.sv,
│       dma_smoke_test.sv, tb_dma_top.sv ← Step 4：UVM 环境
├── sim/guest/dma_test.c                 ← Step 4/5：bare-metal guest 测试
├── sim/run_dma_verilator.sh             ← Step 0/2：Verilator 单测脚本
├── sim/run_dma_verilator_qemu.sh        ← Step 0/5：QEMU + harness 全链路脚本
├── sim/Makefile                         ← 目标：guest/dma_test.elf、dma-verilator、
│                                          dma-verilator-qemu、dma-smoke（需 VCS）
├── proto/opentitan_dma/rtl_files.txt    ← OpenTitan DMA 编译文件清单
├── docs/figures/dma_arch_compare.svg    ← 结构/数据流对比图
├── docs/figures/dma_call_graph.svg      ← DPI-C 函数 call 关系图
├── docs/opentitan-dma-eval.md           ← DMA 评估/实现进展
└── docs/dma-verilator-vs-vcs.md         ← 两份流程图说明
外部依赖：
  $UVM_ROOT/opentitan/hw/ip/dma/  ← OpenTitan DMA 文档与 RTL
  $UVM_ROOT/qemu/                 ← QEMU v10.2.4 + axi-proxy 补丁
```

---

## 9. 一页速记

- **SV**：用时钟沿 + 非阻塞赋值写硬件；`module`/`interface`/`package`/`always_ff`/
  `always_comb` 是 RTL；`initial`/BFM task/`$display` 是测试台。
- **UVM**：把测试台组件化成 `uvm_component`/`uvm_test`/`uvm_env`，用
  `config_db` 取接口、用 `phase`/`objection` 控制生命周期；本项目只用了最小子集，
  且 `dma_qemu_tb.sv` 是它的非 UVM 等价物。
- **DPI**：所有跨语言调用都是 SV→C 的 `import "DPI-C"`，C 侧是
  `sim/bridge/dpi_bridge.c`；共享内存是 `uvm_bridge`（控制面）和 `uvm_ram`（数据面）。
- **当前 DUT**：`dma_dut_wrapper` = OpenTitan `dma`（TL-UL CSR `tl_d` +
  `host_tl_h` 内存主口 + 3 个中断）+ `axi2tlul_bridge`（平台 S_AXI → TL-UL）
  + `tlul_mem_shared`（TL-UL → DPI 共享 RAM）。
- **验证路径**：QEMU guest MMIO → `axi-proxy` → 共享内存 → `dpi_bridge`（Verilator
  harness 或 UVM 组件）→ AXI → TL-UL → DMA CSR；DMA 主口 → TL-UL → 共享 RAM；
  DMA irq → `dpi_bridge_set_irq` → QEMU `qemu_set_irq` → GICv3 → guest handler。
- **读代码顺序**：C 侧（`bridge_abi.h`/`dpi_bridge.c`）→ 简单 SV（`axi_if`/
  `dma_dut_wrapper`/`axi2tlul_bridge`/`tlul_mem_shared`）→ `dma_qemu_tb.sv` →
  OpenTitan 文档/`dma.sv` → UVM 文件（`dpi_bridge.sv`/`axi_master_agent.sv`/
  `uvm_env.sv`/`tb_dma_top.sv`）→ `guest/dma_test.c`。
