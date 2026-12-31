# Clock crossing, timing and DFT review at 600 MHz

**IP:** `m_dvp_controller`, HDS v0.6. **Date:** 2026-12-29. **Targets (user, 2026-12-29):** CLK-APB and CLK-DVP at 600 MHz, period 1.667 ns.

This review works without a cell library, a timing tool or a CDC tool, because none is available. The crossing list comes from the Yosys netlist (8 bits, depth 32, rising edge). The delays are estimates. It is not a sign-off.

Update 2026-12-30: the delays are those of the RTL with DEC-050 (empty FIFO detected from the Gray pointers). Before that change the APB outputs needed 66 FO4 and the longest path 75 FO4 at depth 32.

## 1. Result

| Topic | Result |
|---|---|
| Crossings | Every crossing of the netlist belongs to an entry of HDS 7.2. One group was not described there: paths blocked by a mode bit that does not change (now CDC-011) |
| Clock multiplexer | No functional fault found. It needs the two generated clocks of `sdc/dvp_controller.sdc` |
| 600 MHz on CLK-APB | At risk. The longest path is 70 FO4 at depth 32 and 73 FO4 at depth 64 |
| Falling-edge profile (PB-07) | Not the limiting path. The half-cycle path is 28 FO4 at 8 bits and depth 32, and 31 FO4 at 12 bits and depth 64 |
| 600 MHz on PCLK | Continuous mode only. Gated mode is limited to 150 MHz minus margin by REQ-PERF-001 |
| DFT | Solved on 2026-12-30 with the input `i_scan_mode` (DEC-051, section 5). Scan insertion stays with the SoC |

## 2. Delay estimate

FO4 is the delay of an inverter that drives four copies of itself. Each gate delay follows logical effort, with half an inverter load of wire per fanout, 2.5 FO4 clock-to-output and 1.5 FO4 setup. A synthesis tool with gate sizing can do better; long wires make it worse. Use the numbers to compare paths, not to sign off.

| Path | Depth 32, 8 bits | Depth 64 | Available time | FO4 the process must reach (depth 32) |
|---|---|---|---|---|
| CLK-APB to CLK-APB: synchronized write pointer to the DMA request state | 69.6 | 72.9 | 1.57 ns | 22.5 ps |
| CLK-APB to `o_prdata`, `o_pready` | 49.4 | 52.5 | 0.90 ns with 40 % outside the IP | 18.2 ps |
| APB inputs to CLK-APB | 32.2 | 30.9 | 0.90 ns with 40 % outside the IP | 28.0 ps |
| Write clock to write clock | 45.5 | 49.3 | 1.57 ns | 34.4 ps |
| Falling-edge capture to the write clock (PB-07) | 27.6 | 30.5 | 0.65 ns: half a period, minus 0.10 ns uncertainty and 5 % duty-cycle error | 23.6 ps |

The available time is one period minus 6 % uncertainty. The depth 64 column holds the worse of the two builds (8 bits rising edge, 12 bits falling edge).

The path to the APB outputs is still the hardest one. It now starts at the timeout setting and ends at `o_pready`, through the comparison of the timeout counter.

## 3. Pixel loss at 600 MHz

The loss depends on the ratio of the clocks, not on their absolute values. Simulation with 8-bit packed pixels, watermark 4, a request latency of 4 cycles, two lines of 640 pixels:

| APB cycles per word, memory write included | PCLK 600 MHz | 450 MHz | 300 MHz | 150 MHz |
|---|---|---|---|---|
| 2 | 0 | 0 | 0 | 0 |
| 3 | 1216 / 1008 | 0 | 0 | 0 |
| 4 | 1232 / 1120 | 1152 / 704 | 0 | 0 |
| 6 | 1232 / 1168 | 1232 / 1120 | 0 | 0 |
| 8 | 1232 / 1184 | 1232 / 1168 | 1200 / 1024 | 0 |

Pixels lost out of 1280, depth 32 / depth 64, CLK-APB at 600 MHz. At 600 MHz PCLK the DMA must take one word every two APB cycles, so it has to buffer the memory writes. At 10 or 12 bits a word holds two pixels; the DMA then needs the whole bus even at two cycles per word, and any request latency has to be made up in the line blanking (calculated, not simulated).

## 4. Crossings in the netlist

| Destination | Source | Protection | HDS |
|---|---|---|---|
| Write pointer synchronizer, 6 bits | Gray write pointer, registered | Two flops | CDC-001 |
| Read pointer synchronizer, 6 bits | Gray read pointer, registered | Two flops | CDC-002 |
| Pixel toggle synchronizer | Toggle register | Two flops | CDC-003 |
| Pixel memory data in gated mode | Held pixel register | Bundled with the toggle | CDC-003 |
| VSYNC synchronizer in CLK-APB | Pin | Two flops | CDC-004 |
| Event synchronizer, 3 requests and 3 acknowledges | Toggle registers | Two flops | CDC-007 |
| `reg_lost_hist`, `reg_no_data`, CSR `err` | Frame flags held in the write domain | Sampled with the frame-end event | CDC-007 |
| Writer idle, frame active | Registers | Two flops | CDC-009 |
| Capture enable and mode in PCLK | Registers | Two flops | CDC-010 |
| Write-side control and memory | `reg_mode`, `reg_pack`, `pad_en`, `drop_en`, watermark | Stable while the path is used | CDC-008 |
| Write-side control and memory | Signals of the path that is not selected | Blocked by `reg_mode` and by the mode of the source | CDC-011 (new) |

CDC-011: in continuous mode the gated bridge keeps running, and its toggle input changes with every pixel. The selection by `reg_mode` blocks it. This is safe as long as synthesis does not build a selection that can glitch while its select is stable. A CDC tool will report these paths; check the mapped cells before waiving them.

Clock multiplexer: the select changes in the middle of the eight-cycle FIFO reset. All 53 write-side flops with a reset are held in it. The 256 memory flops have no reset, but their write enable is 0 because capture is off and the padding state is in reset. The release passes two flops on the new clock.

## 5. DFT

The review found two points that reduce the scan coverage:

1. The write clock depends on `reg_mode`, a scan flop. During shift the clock of 309 flops (56 % of 551) would switch between the two pins.
2. The outputs of the three reset synchronizers and `reg_fifo_rst_n` are scan flops that drive asynchronous resets, so shifting would reset the chains.

Both are solved by the input `i_scan_mode`, approved on 2026-12-30: with 1, the write side runs on CLK-APB and every local reset equals `i_rst_n_sys`. The measured cost is 9 gate equivalents at depth 32. The delays in section 2 were estimated before this input. Repeated for depth 32 and 8 bits, the APB outputs need 50.3 FO4 (49.4 before) and the write clock path is unchanged at 45.5 FO4. The reset release paths now pass one more multiplexer and are not part of this estimate. With the falling-edge profile the 22 flops on the falling edge need their own chain segment or a lock-up cell.

## 6. Constraints

`sdc/dvp_controller.sdc` holds the clocks, the two generated write clocks, the limits of the crossings and the I/O budgets. A Tcl run with stub commands finds every port, pin and clock of the file in the netlist, and every port except the clocks is constrained. It has not been loaded into a timing tool. The uncertainty and the I/O shares are assumptions.
