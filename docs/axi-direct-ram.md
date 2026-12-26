# AXI-15 显式 DIRECT_RAM_BACKEND（R1 修复版）

日期：2026-12-26
实现：`sim/sv/axi_direct_ram_backend.sv` + DPI `dpi_bridge_ram_read_byte/write_byte`
测试：`sim/tests/axi_direct_ram_tb.sv`（`make axi15-direct-ram-test`，33 checks）+
`sim/tests/test_abi_negative.c`（映射/会话一致性）

## 1. 显式授权与边界

- 仅当 `enable=1`、`owner_valid=1`、`owner∈{1=CPU,2=DMA}` 且 `req_owner==owner`
  时允许访问；地址必须通过生成 guest RAM 策略与**当前有效映射**校验。
- 禁用/owner 不匹配/未授权/未映射/MMIO（含 PL011）/proxy 窗口返回 DECERR；
  非法 size/对齐/溢出/稀疏 WSTRB 返回 SLVERR；零 WSTRB 无副作用 OKAY。
- 默认全事务路径不经此 backend；本模块仅 AXI-15/16 测试与显式 opt-in 性能路径。

## 2. RAM 映射长度与会话一致性（INC-05）

- `dpi_bridge_ram_map()` 绑定当前声明的 `ram_base/ram_size` 到实际 mmap 的
  base/长度；重映射先解除旧映射，失败时旧映射不可再用。
- `dpi_bridge_set_ram(base,size)` 若改变基址/长度立即解除并失效旧映射；
  `dpi_bridge_ram_valid(off,len)` 同时校验实际映射长度与当前声明一致且范围不越界；
  `dpi_bridge_ram_ptr()` 在不一致时返回 NULL；所有 word/byte/backdoor 访问继承该检查。
- `axi_direct_ram_backend` 在写/读前对整笔 `req_size` 做 `ram_valid` 预检，预检失败
  不写任何字节（避免部分写入）；整个请求返回 DECERR+fault。
- 测试覆盖：映射后声明扩大、偏移跨实际映射末端、基址改变使旧映射失效、文件过小
  导致 remap 失败后 valid 拒绝且旧映射不可用、恢复合法声明/重映射后数据保持、
  backend 整笔拒绝无部分写。

## 3. 验证

`make axi15-direct-ram-test`（`AXI15_DIRECT_RAM_TEST: PASS checks=33`）覆盖：
8/1/2/4 字节读写、窄写组合、禁用/错误 owner/MMIO/proxy/未映射/非对齐/稀疏 WSTRB
拒绝、零 WSTRB、barrier 阻塞与 CPU→DMA→CPU 所有权切换、cancel/drain/复用、
声明改变/remap 失败/恢复映射、宿主 RAM 文件字节校验；`make check l0` 覆盖
DPI mapping base/size/session 负例。
