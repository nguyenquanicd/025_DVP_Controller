# DVP Controller: interrupt and frame status, implementation plan

**Version:** 1. **Date:** 2026-12-26. **Status:** approved by the user and implemented on 2026-12-26. **Changes against the plan:** the fields are named `sof`, `done`, `err`, `rd_err` and `stop` instead of `frame_start`, `frame_done`, `frame_err`, `rd_err` and `stopped`, because the generated port names must stay within 30 characters (rule NAM-07). Measured size: 6913 GE at depth 32 (+4.9 %), so nothing was removed. HDS v0.6 is the valid description; the text below is the plan as approved.
**Base:** working tree with HDS v0.5 and CSR v1.2 (not committed, not released). Target: HDS v0.6. The CSR stays v1.2, because v1.2 was never released.
**Limit:** total gate count at most 5 % above the original design: 6923 gate equivalents (GE). The present RTL has 6428, so 495 are left.

## 1. Goal

Software shall learn from **one combined interrupt output**, `o_int_dvp`:

1. when a frame starts, and when all its data has left the FIFO;
2. whether each frame is good, lost pixels, or carried no pixels;
3. whether the controller is receiving, has data waiting, or has stopped;
4. when a FIFO_DATA read failed.

Today the output reports only frame start and overflow. An overflow does not say which frame is damaged, and nothing tells that a frame has been read completely.

## 2. Events

All events are sticky bits in the existing register `dvp_fifo_sts` (0x10). They are set even when their interrupt is disabled, so polling also works. Write 1 to clear; a new event in the same cycle wins over the clear.

| Bit | Field | Type | Set when | Use |
|---|---|---|---|---|
| 0 to 2 | active, empty, full | RO | unchanged | Live receive status |
| 3 | ovf | W1C | unchanged: a pixel was lost | Kept for CSR v1.1 software |
| 4 | frame_start | W1C | VSYNC of a new frame accepted (exists today as `frame`) | Prepare the next buffer |
| 5 | **frame_done** | W1C | Every word of all ended frames was read from the FIFO | Hand the buffer to the application |
| 6 | **frame_err** | W1C | A frame ended and it lost pixels or had no pixels | Drop or repeat the frame; at most one per frame |
| 7 | **rd_err** | W1C | A FIFO_DATA access ended with an APB error (empty timeout, misaligned, write) | Find a DMA that reads too much |
| 8 | **stopped** | W1C | After capture was disabled or a flush was requested: writer idle and FIFO empty | Safe point to change the mode or power down, without polling |
| 9 | **data_rdy** | RO, level | FIFO level is at or above the watermark, and the watermark is not 0 | Reading by CPU without a DMA; leave its interrupt off when a DMA is used |

`o_int_dvp` = registered OR of (`dvp_fifo_sts[9:3]` AND `dvp_irq_en[9:3]`), active high, level.

## 3. Registers

| Offset | Register | Change |
|---|---|---|
| 0x04 | dvp_ctrl | Bits 6 and 7 (the two interrupt enables of the unreleased v1.2) move to `dvp_irq_en` and become reserved |
| 0x10 | dvp_fifo_sts | Bits 5 to 9 added |
| 0x1C | **dvp_irq_en** (RW, reset 0) | One enable per event, at the **same bit position** as in `dvp_fifo_sts` |
| 0x20 | **dvp_frame_sts** (RO) | Status of the last frames, below |

`dvp_frame_sts`:

| Bit | Field | Meaning |
|---|---|---|
| [3:0] | lost_hist | Bit 0: the last ended frame lost pixels. Bits 1 to 3: the three frames before it |
| [4] | no_data | The last ended frame had a VSYNC but no valid pixel (for example wrong HREF polarity) |
| [11:8] | end_count | Number of ended frames, modulo 16. The difference to the previous value tells how many history bits are new |

The history covers a late interrupt handler: status is kept for four frames. No offset of CSR v1.1 moves, and all new enables are 0 after reset.

## 4. Interrupt handler

```
pend = read(dvp_fifo_sts) & read(dvp_irq_en)
write(dvp_fifo_sts, pend)                 // clear first, then handle
if pend.frame_start: prepare the next buffer
if pend.frame_err:   read dvp_frame_sts, mark the damaged frames
if pend.frame_done:  the frame has left the FIFO; check the DMA completion, then release the buffer
if pend.stopped:     change the mode or finish the shutdown
if pend.rd_err:      check the DMA transfer length
```

| Use case | dvp_irq_en |
|---|---|
| Video with DMA (recommended) | 0x060: frame_done, frame_err |
| Video, software changes buffers per frame | 0x070: plus frame_start |
| Bring-up and debug | 0x1F0 |
| CPU reads the FIFO, low pixel rate | 0x260: data_rdy, frame_done, frame_err |

## 5. Behaviour that software must know

- **A frame ends at the next VSYNC or when capture is disabled.** The controller does not know the image size, so `frame_done` comes shortly after the next VSYNC, not directly after the last line. For a single picture, disable capture after the last line to get the event at once.
- **`frame_done` means read from the FIFO, not written to memory.** The controller cannot see the memory side of the DMA.
- **Use `pad_en`=1 with `frame_done`.** Without padding the last words can stay below the watermark, and the event waits until they are read.
- If a new frame ends before the previous one was read, one `frame_done` covers both.
- Pixels lost during padding belong to the new frame.
- A flush discards words, so `frame_done` is set but the data did not reach memory. Software that flushes ignores this event.
- `ovf` can be set again at every lost pixel when `drop_en`=0. Use `frame_err` as the interrupt source; it comes at most once per frame.
- In continuous mode a stopped PCLK produces no event at all. Detect a dead sensor with a software timer on `frame_start`.

## 6. RTL changes

| File | Change | Estimate, GE |
|---|---|---|
| `m_dvp_fifo_wr.sv` | Frame-end pulse after padding is complete; per-frame `lost` and `no_data` flags, held until the next frame end | 60 |
| `m_dvp_buffer.sv` | One more bit in the existing event synchronizer; the held flags are read in CLK-APB only after the event arrived | 45 |
| `m_dvp_fifo_rd.sv` | On the frame-end event, copy the synchronized write pointer; report done when the read pointer reaches it | 105 |
| `m_dvp_apb_service.sv` | History, end count, `stopped`, `rd_err`, `data_rdy`, interrupt OR | 130 |
| `csr/m_vlsit_csr_dvp.sv` | Generated from the workbook, not edited by hand | 175 |
| **Total** | Estimate from the size of similar logic, not synthesized; expected range 400 to 520 | **515** |

No new module, port, clock or latch. The frame end is launched after the last pointer change and passes a longer synchronizer than the pointer, so `frame_done` cannot come early; this is a proof target in section 7.

**Gate budget rule.** The estimate is close to the 495 GE that are left. The first step is therefore to write the RTL and measure it. If the total is above 6923 GE, remove in this order until it fits: `data_rdy`; history from four frames to two; `no_data`. The core events `frame_start`, `frame_done`, `frame_err`, `rd_err` and `stopped` stay. The result is reported before the long regression starts.

## 7. Verification

| Test | Content |
|---|---|
| Extend `t_dvp_irq` | Every event: set, mask, clear, set and clear in the same cycle, level output, reset value |
| New `t_dvp_frame_status` | Good, lost, empty and stopped frames in random order; history and end count against the list of sent frames; late handler of 1 to 5 frames |
| New `t_dvp_frame_done` | Event never before the last word is read, and always after it; DMA stalled across a frame end; with and without padding and packing; both clock modes |
| Extend random and camera tests | An interrupt-driven software model replaces polling; both downloaded camera models |
| Formal | `frame_done` never early; no event lost when set and clear meet; interrupt equals the masked OR one cycle later |
| Mutation | New faults: early done, swapped history bits, missing mask, clear wins over set, wrong frame blamed |
| Regression | All existing tests, lint, rule check, coverage (raw and after proven exclusions), one job at a time |

## 8. Steps

1. CSR workbook and JSON, generated CSR RTL.
2. RTL of section 6; rule check, lint, gate count against the budget.
3. Tests and formal properties; short run of the new tests.
4. HDS v0.6 (requirements, registers, events, one new waveform of `frame_done`), README, verification plan.
5. Full regression, camera models, coverage, mutation on the final RTL.
6. Report.

The regression that is running now checks the RTL before this change. Its results stay useful for finding bugs in the shared FIFO, but the final numbers must be measured again after step 3. On approval the running queue is stopped, so that the computer does not spend hours on an RTL that will be replaced.

## 9. Considered and not included

| Idea | Reason |
|---|---|
| Interrupt at the last line, without waiting for VSYNC | Needs a programmed frame size and a pixel counter, roughly 450 GE; breaks the budget |
| Received pixel or line count per frame | Roughly 350 GE for a counter and its copy; line ends are not visible in gated mode |
| Hardware watchdog for a dead sensor | Roughly 220 GE; a software timer does the same |
| Interrupt per line, or at a nearly full FIFO | Too many interrupts, and software cannot react within nanoseconds |
| Separate interrupt outputs per event | The request is one combined interrupt |

The GE numbers of this table are estimates.

## 10. Approval

Approval covers the files of section 6, the CSR workbook, the specification, the tests and the removal order of the gate budget rule. It does not cover a commit or a push.
