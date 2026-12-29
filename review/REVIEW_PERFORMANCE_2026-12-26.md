# DVP Controller: performance and overflow review

**Date:** 2026-12-26. **Baseline:** commit `3d80388`, HDS v0.3, CSR v1.1.
**Trigger:** field report that capture overflows when PCLK is above about 10 MHz, that the DMA is too slow, and that memory backpressure is not handled.
**Scope:** pixel path from the DVP pins to the FIFO_DATA read, the DMA request logic, the related HDS sections and tests. This is a focused review, not a scored sign-off review. No RTL or HDS was changed.

## 1. Conclusion

The report is reproduced. There are two separate causes:

1. **RTL/HDS bug (PB-01):** when the FIFO is still at or above the watermark after a DMA batch, `o_dma_req` never rises again. The FIFO fills and the rest of the capture is lost. A deeper FIFO does not help.
2. **Bandwidth limit (PB-02):** one 32-bit APB read carries one pixel. The pixel rate can never exceed `f_APB / cycles per word`.

PB-01 turns a small, temporary shortage into a complete stop. PB-02 sets where the shortage starts. Both need fixing.

**Tóm tắt.** Đã tái hiện được lỗi. (1) Lỗi RTL/HDS: sau một batch, nếu FIFO vẫn >= watermark thì `o_dma_req` không bao giờ lên lại, FIFO đầy và mất toàn bộ phần còn lại; tăng depth không giải quyết được. (2) Giới hạn băng thông: mỗi lần đọc APB 32 bit chỉ mang 1 pixel. Cần sửa cả hai.

## 2. Measurements

Icarus simulation through the public pins, `i_clk_apb` = 100 MHz, 8-bit, continuous mode, 2 lines of 640 pixels (1280 total). "Cycles per word" is the two-cycle APB read plus the time an unbuffered DMA spends writing the word to memory. The DMA model and its costs are assumptions, not the user's SoC.

Pixels lost out of 1280. **H** = REQ stuck low while at least one full batch waits in the FIFO.

| Depth / WM | Cycles per word | DMA behaviour | 5 MHz | 8 | 10 | 12 | 15 | 20 | 24 | 30 | 40 |
|---|---|---|---|---|---|---|---|---|---|---|---|
| 8 / 4 | 2 | fixed batch, ACK first | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 1268 H | 1268 H |
| 8 / 4 | 2 | fixed batch, ACK last | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 1268 H | 1268 H |
| 8 / 4 | 8 | fixed batch, ACK first | 0 | 0 | 0 | 1268 H | 1268 H | 1268 H | 1268 H | 1268 H | 1268 H |
| 8 / 4 | 8 | fixed batch, ACK last | 0 | 0 | 1016 H | 1268 H | 1268 H | 1268 H | 1268 H | 1268 H | 1268 H |
| 64 / 32 | 8 | fixed batch, ACK last | 0 | 0 | 0 | 0 | 1184 H | 1184 H | 1184 H | 1184 H | 1184 H |
| 8 / 4 | 8 | polls level, drains below WM | 0 | 0 | 0 | 58 | 299 | 541 | 662 | 783 | 903 |
| 8 / 4 | 8 | fixed batch, **trial FSM fix** | 0 | 0 | 0 | 208 | 420 | 631 | 736 | 840 | 949 |

With 8 cycles per word the design fails between 10 and 12 MHz, which matches the report. The theoretical ceiling in that case is 100 / 8 = 12.5 MHz.

Memory blocked for 4 us in every 20 us, 2 cycles per word, WM = 16:

| Depth | RTL | 8 MHz | 10 MHz | 20 MHz | 24 MHz |
|---|---|---|---|---|---|
| 64 | current | 1072 H | 1024 H | 1200 H | 1200 H |
| 512 | current | 624 H | 576 H | 752 H | 752 H |
| 64 | trial FSM fix | 0 | 0 | 60 | not run |
| 512 | trial FSM fix | not run | not run | 0 | 0 |

At 24 MHz and depth 512 the current RTL issued **one** request and delivered 16 pixels of 1280. The trial fix delivered all 1280.

## 3. Potential bugs

| ID | Severity | Status | Finding | Location |
|---|---|---|---|---|
| PB-01 | Critical | FACT, simulated | Re-arm needs occupancy to fall below the watermark. If pixels arrive as fast as the batch drains, or the FIFO grew past the watermark during a stall, the FSM stays in `ENUM_ST_DRAIN` for ever. | `m_dvp_dma_req.sv:54-58`; HDS REQ-IF-004, DEC-008, INV-005 |
| PB-02 | Major | FACT | One pixel per 32-bit word: 24 of 32 bits are zero for 8-bit data. APB4 has no bursts, so each word costs at least 2 cycles. | `m_dvp_apb_data.sv:93-97`; HDS REQ-IF-001, REQ-FUNC-008 |
| PB-03 | Major | FACT, simulated | Early or stale request. With ACK at the batch start, the first pops drop occupancy below WM, so REQ rises again while that batch is still reading. The next batch then finds too little data and holds the APB bus: 1700 wait cycles in the 10 MHz run. With a polling DMA the stale request ended in 4 PSLVERR timeouts. The default timeout is `0xFFFF_FFFF`, about 43 s at 100 MHz. | `m_dvp_dma_req.sv:45-58`, `m_dvp_apb_data.sv:53-59` |
| PB-04 | Major | FACT, simulated | End-of-frame remainder below the watermark is never requested. A 642-pixel capture with WM = 4 left 2 pixels in the FIFO. They become the first pixels of the next frame's data. | `m_dvp_dma_req.sv:45-49`; HDS 6.3 |
| PB-05 | Major | FACT, by inspection | No recovery after overflow. Pixels are dropped one by one, with no frame marker, interrupt or frame drop, so all later pixels land at the wrong address and following frames stay shifted. Only a sticky bit reports it. | `m_dvp_buffer.sv:386-389`, `m_dvp_capture.sv:79-80`; HDS 6.4 |
| PB-06 | Minor | INFERENCE, by inspection | A flush does not clear a pending request: `ENUM_ST_REQ` leaves only on ACK, so REQ stays high with an empty FIFO. | `m_dvp_dma_req.sv:50-53` |
| PB-07 | Minor | INFERENCE, needs STA | With `PARA_DVP_SAMPLE_EDGE = 1` the capture registers launch on the falling edge, but the AFIFO writes on the rising edge. That path has half a PCLK period. | `m_dvp_capture.sv:136-155`, `m_dvp_buffer.sv:220` |

PB-01 was raised as F-004 on 2026-11-22 and dispositioned as an integration duty ("the DMA must drain below the watermark"). The RTL does follow the approved contract. The contract itself is unsafe: a fixed-length DMA cannot meet it once a stall lets the FIFO grow, so F-004 should be reopened.

## 4. Specification gaps

- **No supported maximum PCLK.** HDS 7.1 and 13 leave it to the integrator, so "the spec allows faster" is only true of the capture side. The usable limit is approximately `f_PIX <= f_APB / (cycles per word + request latency / WM)`.
- **PERF-002 (`f_APB/2`) is an ideal limit.** It ignores the memory write of the DMA and the request latency. In the best simulated case (2 cycles per word) the design passed at 24 MHz and failed at 30 MHz, not 50 MHz.
- **The depth formula in section 13 is not sufficient** with the present re-arm rule: depth 512 still failed.
- **Memory backpressure is not specified.** The IP has no memory port. A memory stall only appears as late APB reads, and the default 8 entries last 0.8 us at 10 MHz.

## 5. Why the regression passed

- `tb_dvp_controller.sv:412` checks "no re-request while still above" as the **expected** result, so the test locks PB-01 in.
- `t_dvp_performance_characterization` (line 556) sends at most 18 pixels per frame, reads by polling the level instead of following REQ, and accepts dropped pixels.
- No test streams lines of pixels through a DMA model that follows REQ/ACK. TEST-010 is therefore not really covered.

## 6. Recommended changes

| Step | Change | Effect |
|---|---|---|
| 1 | Re-arm after WM accepted pops counted from the start of the request, not on "occupancy < WM". Clear the request and the count on flush. Update REQ-IF-004, DEC-008, INV-005. | Removes PB-01, PB-03 (fixed-length batches) and PB-06. Trial version simulated. |
| 2 | Pack pixels: 4 per word for 8-bit, 2 per word for 10/12-bit, selected by a CSR bit so old software still works. Watermark and level count words. | Raises the ceiling 4x or 2x: by calculation, 12.5 to 50 MHz at 8 cycles per word and 100 MHz APB. |
| 3 | At frame end, request the remainder and give its size in a CSR. | Removes PB-04, and is required by packing. |
| 4 | On overflow, drop the rest of the frame, restart at the next VSYNC and raise an interrupt. | Removes PB-05. The sensor cannot be paused, so this is the correct last resort. |
| 5 | Size the FIFO for the worst memory stall and raise the default depth. Example: 24 MHz and 4 us is 96 pixels plus margin, so 128 entries, or 32 packed words. | Absorbs memory backpressure once step 1 is in. |
| 6 | Add a streaming test with a REQ/ACK DMA, memory cost and stalls; correct the check at line 412. | Closes the gap in section 5. |

If the target is well above these rates (for example 720p30 YUV422, about 55 Mbyte/s, on a slow or shared APB), an AXI master with bursts is the better path. That is a new architecture, because HDS 1.1 excludes an integrated DMA.

**Workaround without an RTL change:** the DMA or firmware must read `dvp_fifo_level` after each batch and keep reading until it is below the watermark. This avoids the permanent stop but not the bandwidth limit. Also program a short `dvp_timeout`.

## 7. Limits of this evidence

- The real APB clock, DMA type, watermark and memory latency were not supplied, so the match with 10 MHz is a consistent explanation, not a proof for that board.
- Only continuous mode, 8-bit, rising edge was simulated. Gated mode uses the same request FSM and additionally needs `f_APB >= 4 x f_PIX`.
- The trial FSM fix exists only as a scratch copy. It has not been through lint, formal or the regression. Packing was calculated, not simulated.
- Test files: `C:\AIUsage\sessions\2026-12-26_dvp-perf-review` (`scripts\tb_rate.sv`, `scripts\sweep.py`, `output\sweep.csv`, `output\extra.txt`).

## 8. First implementation (2026-12-26, HDS v0.4) - replaced, see section 10

Sections 1 to 7 describe the design before the change. The user approved steps 1 to 6 of section 6. All are implemented in the specification, RTL and tests.

| Finding | Status | What changed |
|---|---|---|
| PB-01 | Fixed | A batch ends after exactly WM reads; the next request no longer needs the level to fall below WM (`rtl/m_dvp_dma_req.sv`, REQ-IF-004, DEC-035) |
| PB-02 | Fixed, by CSR bit | `dvp_ctrl.pack_en`: four 8-bit or two 10/12-bit pixels per word (`rtl/m_dvp_packer.sv`, REQ-FUNC-011) |
| PB-03 | Fixed | Reads before and after ACK both count, so no early request |
| PB-04 | Fixed in frame mode | The remainder is requested and padded; its size is in `dvp_frame_tail` (`rtl/m_dvp_frame_rd.sv`, REQ-FUNC-012) |
| PB-05 | Fixed in frame mode | The frame is cut, marked, and capture restarts at the next VSYNC; overflow interrupt (REQ-FUNC-013, REQ-IF-007) |
| PB-06 | Fixed | A flush withdraws the request and ends the batch |
| PB-07 | Open | Needs static timing analysis with the real PCLK |
| PB-08 | Open, new | Continuous mode: the full flag of the AFIFO writer (PCLK domain) reaches `dvp_fifo_sts.full` without a synchronizer, although the register text calls it synchronized. Present before this change. A CPU read can see a metastable or stale bit; the datapath does not use it |

Lost pixels of a 1280-pixel frame, 8-bit, 100 MHz APB, WM 4, 8 APB cycles per word including the memory write:

| Configuration | 10 MHz | 12 MHz | 24 MHz | 48 MHz |
|---|---|---|---|---|
| Before, depth 8 | 0 | 1268, stopped | 1268, stopped | 1268, stopped |
| After, packed, depth 32 | 0 | 0 | 0 | 0 |
| After, packed, depth 32, 4 us memory stall every 20 us | 0 | 0 | 0 | 1144, frame truncated |

With packing off the bandwidth limit is unchanged; the DMA is only no longer abandoned. Verification results are in `verification/docs/verification_report.md`, section 0.

## 9. Correction after the SoC report (2026-12-26)

PB-01 is a real defect, but it is **not** the cause of the failure in `dvp_soc_dma_ring_vseq`. That failure is a throughput limit: one 5-pixel batch takes about 500 ns, while 5 pixels arrive in 140 ns at a 28 ns pixel clock. The first overflow comes from latency: 3 free entries last 84 ns and the first DMA clear comes after 195 ns.

The v0.4 RTL reads all 6400 pixels in a replay with packing on, but it is much larger than the original: 13328 against 6593 gate equivalents at depth 8 (+102%), and 31060 at the default depth 32. This breaks the later limit of +5%. The user then approved the smaller architecture of section 10.

## 10. Compact architecture (2026-12-26, HDS v0.5, CSR v1.2)

One pixel FIFO serves both PCLK modes. Packing is done on the read side. Three independent bits in `dvp_ctrl` select the use case: `pack_en`, `pad_en`, `drop_en`.

| Finding | Status | What changed |
|---|---|---|
| PB-01 | Fixed | A batch ends after exactly WM reads; the next request does not need the level to fall below WM (`rtl/m_dvp_dma_req.sv`) |
| PB-02 | Fixed, by CSR bit | `pack_en`: four 8-bit or two 10/12-bit pixels per word (`rtl/m_dvp_fifo_rd.sv`) |
| PB-03 | Fixed | Reads before and after ACK both count |
| PB-04 | Fixed, by CSR bit | `pad_en`: a frame is completed with zero pixels to a whole DMA batch (`rtl/m_dvp_fifo_wr.sv`); needs enough blanking (REQ-IF-008) |
| PB-05 | Fixed, by CSR bit | `drop_en`: the rest of a damaged frame is dropped and capture restarts at the next VSYNC; overflow interrupt |
| PB-06 | Fixed | A flush withdraws the request and ends the batch |
| PB-07 | Estimated | At 600 MHz the half-cycle path needs 28 to 31 FO4 in about 0.65 ns and is not the limiting path ([review](../cdc/CDC_TIMING_REVIEW_2026-12-29.md)); STA with a library is still needed |
| PB-08 | Fixed | The full status comes from the synchronized read side |

Gate count (generic gates): 6428 at the default depth 32, 2.5 % below the original 6593 at depth 8. Depth 64 costs 9330 (+41.5 %).

HDS v0.6 added one combined interrupt with events and results per frame ([plan](PLAN_INTERRUPT_2026-12-26.md)). The design then has 6913 at depth 32, +4.9 % against the original and inside the limit of 5 %.

Replay of the SoC case (28 ns pixels, 6400 pixels, packing on, watermark 5):

| Depth | Request latency 190 ns, 6 cycles per word | Latency 200 ns, 2 cycles per word | Latency 250 ns | Latency 400 ns | Latency 500 ns |
|---|---|---|---|---|---|
| 32 | 0 lost | 0 lost | lost | lost | lost |
| 64 | 0 lost | 0 lost | 0 lost | 0 lost | lost |

So depth 32 solves the reported case with a small latency margin. An SoC whose DMA answers later than about 200 ns at this pixel rate needs depth 64 or a faster DMA start, for example one descriptor for many batches. Without packing no depth helps, because the bandwidth is too low. The DMA timing is a model derived from the report, not the SoC itself.

Verification results are in `verification/docs/verification_report.md`, section 0.
