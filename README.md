# DVP Controller

## IP overview and status

Digital Video Port (DVP) camera capture controller with an Advanced Peripheral Bus 4 (APB4) programming/data interface, two selectable pixel-clock capture paths into one shared first-in-first-out (FIFO) buffer, direct-memory-access (DMA) batch request/acknowledge signals, and one combined interrupt output with a status for each frame. Pixel packing, frame padding and overflow recovery are separate software options.

The normative design package is HDS v0.6 and CSR v1.2. See [spec/README.md](spec/README.md) for the key HDS, CSR workbook/JSON, block diagrams, and waveform assets. The consolidated review status is [REVIEW_STATUS_2026-11-23.md](review/REVIEW_STATUS_2026-11-23.md); older reports remain dated evidence for the revisions they reviewed.

## Directory organization

- spec/ contains the HDS, CSR sources, spec README, validation evidence, and spec/figures/.
- rtl/ contains active synthesizable RTL and the sole RTL filelist, rtl/filelist.f.
- lint/, cdc/, rdc/, sdc/, and syn/ hold flow-specific setup and evidence.
- verification/ has exactly five direct directories: docs/, tests/, models/, env/, and sim/. All verification documents and reports are flat in verification/docs/.
- verification/env/ contains the BFMs, the checker with its reference model, the testbenches, the single driver script `scripts/dvp_regress.py` and the resource budget. verification/tests/regression/ holds the test list; verification/docs/ holds the plan, architecture, qualification record, decisions and the verification report.
- verification/sim/final/ is the single retained result set (flat logs, summary, manifest). There is no top-level sim/ directory and no other run history: the verification package was consolidated into one final version on 2026-11-24.
- review/ contains Markdown review reports directly and supporting evidence in review/reference/.

No .log file belongs in rtl/. New lint logs go to lint/, specification checks to spec/validation_logs/, and simulation outputs to verification/sim/<run>/.

## Capture and software behavior

- DVP_CTRL.PCLK_MODE=0 selects continuous PCLK capture; PCLK writes the FIFO.
- DVP_CTRL.PCLK_MODE=1 selects valid-pixel gated PCLK capture through the data/toggle bridge; the APB clock writes the same FIFO. Integration must provide at least four APB cycles between sampled pixels and a VSYNC pulse lasting at least four APB cycles.
- Capture starts at the next active VSYNC after enable. Clearing capture enable stops new samples after control crosses into the sensor-clock domain and preserves queued FIFO pixels.
- One DMA request is one batch of exactly DVP_WMARK reads of FIFO_DATA, before or after the acknowledge. The next request follows as soon as the FIFO holds another batch. Software written for CSR v1.1 that read fewer words than the watermark per request must be changed: the batch stays open until all its words are read, the FIFO is flushed or the watermark is set to zero.
- DVP_CTRL.PACK_EN=1 returns four 8-bit pixels, or two 10/12-bit pixels, per FIFO_DATA read, first pixel in the lowest bits. Watermark and level then count words; the FIFO depth always counts pixels.
- DVP_CTRL.PAD_EN=1 completes each frame with zero pixels to a whole DMA batch, at the next VSYNC or when capture stops. The sensor blanking must be long enough for this padding.
- DVP_CTRL.DROP_EN=1 drops the rest of a frame after an overflow and restarts capture at the next VSYNC, so later frames stay aligned.
- `o_int_dvp` is one combined interrupt. DVP_FIFO_STS holds the events, cleared by writing one: OVF (pixel lost), SOF (frame start), DONE (all words of the ended frames left the FIFO), ERR (a frame lost pixels or had none), RD_ERR (FIFO_DATA error response) and STOP (capture off and FIFO empty). DATA_RDY is a level for software that reads without a DMA. DVP_IRQ_EN has the enables at the same bit positions; 0x060 (DONE and ERR) is the recommended value for video with a DMA.
- DVP_FRAME_STS shows which of the last four ended frames lost pixels, whether the newest one was empty, and a 4-bit count of ended frames, so a late interrupt handler still finds the damaged frame.
- A frame ends at the next VSYNC or when capture stops. DONE means that the FIFO was read, not that the DMA finished its memory writes. HDS section 6.4 lists the limits.
- The two new registers are at 0x1C and 0x20, so the FIFO_DATA address parameter must be above 0x20.
- PCLK_MODE, PACK_EN, PAD_EN and DROP_EN change only while capture is off and the FIFO is drained; read DVP_CTRL back. HDS section 11.2 lists the settings per use case.
- Keep DVP_WMARK constant while capture is on or a batch is open. The choice of watermark, the pixel-rate limit and the gate count per depth are in HDS section 13.
- With these bits at 0 the data format is that of v1.1. FIFO full then drops the new pixel and sets sticky OVERFLOW; software clears it with write-one-to-clear (W1C).
- FIFO flush is accepted only while capture is disabled and DMA reads are stopped. In continuous mode, PCLK must run until the request clears.
- DVP_FRAME_COUNT increments for each accepted active VSYNC frame start and wraps modulo 2^16. FIFO flush does not clear it.
- DVP_TIMEOUT is 16 bits and resets to 0xFFFF APB cycles; software can program a shorter empty-read timeout. Zero requests an immediate empty-read error.
- Pixel width, PCLK sample edge, VSYNC/HREF active levels, FIFO depth, and FIFO_DATA address are elaboration parameters. Defaults are 8-bit, rising-edge, active-high qualifiers, and FIFO depth 32. FIFO depth is 8, 16, 32 or 64 pixels.

## Build, lint, and verification

Run from the repository root with GNU make under MSYS2 or Git Bash:

~~~sh
make -C 025_DVP_Controller help
make -C 025_DVP_Controller lint
make -C 025_DVP_Controller spec-check
make -C 025_DVP_Controller wavejson-check
make -C 025_DVP_Controller regress RUN=<new-name>   # Verilator regression; writes verification/sim/<new-name>/, never overwrites
~~~

`regress` runs checker qualification (synthetic traffic with injected faults), parameter legality, a static scope review and the regression matrix (simulation tests over several widths, edges, polarities, FIFO depths and seeds, with the passive checker and the synchronizer latency models enabled). The scripts take the tools from the folders in the environment variables `VLSIT_OSS_CAD` (OSS CAD Suite) and `VLSIT_MSYS2` (MSYS2), or from `PATH` when they are not set.

Results, their limits and the open findings are in [verification/docs/verification_report.md](verification/docs/verification_report.md). On the present RTL (HDS v0.6 with DEC-051) the regression (276/276 cases) and the third-party camera models (16/16 cases) pass, and code coverage is 88.16% raw and 100% after 620 exclusions, which are proven unreachable and approved by the user. Formal passes 13 of 13 tasks, two of the five harnesses as bounded checks only. Of 79 mutants, 77 are killed and 2 are proven equivalent, most of them measured on an earlier version of the RTL; the mutants of the changed parts were run again and are killed (section 0 of the report); no closure or sign-off is claimed.

The target frequency of both clocks is 600 MHz (user decision, 2026-12-29); for PCLK this holds in continuous mode only. The timing is estimated without a cell library and is at risk on the APB outputs; tie `i_scan_mode` to 0 in function mode (it is the scan-mode input for DFT): see the [timing, crossing and DFT review](cdc/CDC_TIMING_REVIEW_2026-12-29.md) and the constraint template [sdc/dvp_controller.sdc](sdc/dvp_controller.sdc).
