#!/usr/bin/env python3
"""dvp_mutation.py - mutation analysis of the DVP RTL against the regression and the formal obligations (AI-generated candidate, R-117).

Every mutant is applied to a temporary copy of the RTL (the repository RTL is never changed): one exact-string edit per mutant (the edit must
match exactly once), then every simulation test of the base-configuration list (seed 1; no test stops the others, so the same pass gives the test-by-mutant kill matrix) and the formal harnesses that
cover the mutated module. A mutant is KILLED when a test case fails or a formal task fails, SURVIVED otherwise. M00 is the unmutated control and
must survive the whole pipeline. Flat results go to the output directory (default verification/sim/final): mutation_summary.json/csv, one log per mutant, killmatrix.json/csv.
Usage: python dvp_mutation.py [--out DIR] [--only M01 M02 ...]
"""
import argparse, ast, csv, json, os, re, shutil, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import dvp_regress as R
import dvp_formal as F

IPN = '025_DVP_Controller'
CAP, GATE, BUF, APB, DMA, SVC, DEC = ('m_dvp_capture.sv', 'm_dvp_gate_bridge.sv', 'm_dvp_buffer.sv', 'm_dvp_apb_data.sv', 'm_dvp_dma_req.sv',
                                      'm_dvp_apb_service.sv', 'm_dvp_apb_decode.sv')
CSRF = 'csr/m_vlsit_csr_dvp.sv'
WR, RD = 'm_dvp_fifo_wr.sv', 'm_dvp_fifo_rd.sv'
TOP = 'm_dvp_controller.sv'
CSR_NEW = """  assign w_dvp_ctrl_fifo_flush_nxt = (i_hw_we_dvp_ctrl_fifo_flush) ? i_hw_wdata_dvp_ctrl_fifo_flush
                          : ((w_we_dvp_ctrl & (|w_wmask[2])) ? ((reg_wdata[2] & w_wmask[2]) | (reg_dvp_ctrl_fifo_flush & ~w_wmask[2])) : reg_dvp_ctrl_fifo_flush);"""
CSR_OLD = """  assign w_dvp_ctrl_fifo_flush_nxt = (w_we_dvp_ctrl & (|w_wmask[2])) ? ((reg_wdata[2] & w_wmask[2])
                            | ((i_hw_we_dvp_ctrl_fifo_flush ? i_hw_wdata_dvp_ctrl_fifo_flush : reg_dvp_ctrl_fifo_flush) & ~w_wmask[2]))
                          : (i_hw_we_dvp_ctrl_fifo_flush ? i_hw_wdata_dvp_ctrl_fifo_flush : reg_dvp_ctrl_fifo_flush);"""
# id, class, description, [(file, old, new)], formal harness names that cover the module
MUTANTS = [
    ('M00', 'control', 'unmutated copy (pipeline control)', [], []),
    ('M01', 'wrong sample edge', 'sample and toggle capture swap rising/falling edge', [(CAP, "if (PARA_SAMPLE_EDGE == 32'd0) begin : gen_rise_sample", "if (PARA_SAMPLE_EDGE == 32'd1) begin : gen_rise_sample"),
                                                                                         (CAP, "if (PARA_SAMPLE_EDGE == 32'd0) begin : gen_rise_toggle", "if (PARA_SAMPLE_EDGE == 32'd1) begin : gen_rise_toggle")], []),
    ('M02', 'toggle polarity', 'gated pixel event detects only one toggle direction', [(GATE, "assign w_pixel_event = reg_toggle_sync ^ reg_toggle_seen;", "assign w_pixel_event = reg_toggle_sync & ~reg_toggle_seen;")], []),
    ('M04', 'double/early pop', 'an APB write to FIFO_DATA pops', [(APB, "~reg_access_done & ~i_pwrite &", "~reg_access_done &")], ['f_apb_data']),
    ('M05', 'double/early pop', 'pop even when the FIFO is empty', [(APB, "assign o_fifo_rd_en = w_success_now;", "assign o_fifo_rd_en = w_access_active & ~reg_access_done & ~i_pwrite & i_fifo_aligned;")], ['f_apb_data']),
    ('M06', 'timeout off-by-one', 'terminal cycle one later than specified', [(APB, "(reg_timeout_count >= (i_timeout_cycles - 16'd1))", "(reg_timeout_count >= i_timeout_cycles)")], ['f_apb_data']),
    ('M07', 'data priority reversal', 'timeout error even when data is present at the terminal cycle', [(APB, "(i_fifo_empty & w_timeout_hit)", "w_timeout_hit")], ['f_apb_data']),
    ('M08', 'error response', 'empty-read timeout completes without PSLVERR', [(APB, "assign o_pslverr = w_err_now;", "assign o_pslverr = 1'b0;")], ['f_apb_data']),
    ('M11', 'unsafe mode change', 'mode write accepted while capture is enabled', [(SVC, "(w_capture_en | i_pwdata[0] | ~w_mode_change_safe |", "(i_pwdata[0] | ~w_mode_change_safe |")], ['f_ctrl']),
    ('M15', 'frame counter', 'gated VSYNC counted while capture is disabled', [(GATE, "& i_capture_en & i_pclk_mode;", "& i_pclk_mode;")], []),
    ('M16', 'frame state', 'gated frame state not cleared when capture is disabled', [(GATE, "else if (!i_capture_en)", "else if (1'b0)")], []),
    ('M17', 'HREF polarity', 'HREF qualifier polarity inverted', [(CAP, "assign w_href_active = (PARA_HREF_ACTIVE == 32'd1) ? i_dvp_href : ~i_dvp_href;", "assign w_href_active = (PARA_HREF_ACTIVE == 32'd1) ? ~i_dvp_href : i_dvp_href;")], []),
    ('M18', 'VSYNC polarity', 'VSYNC polarity inverted in the capture path', [(CAP, "assign w_vsync_active = (PARA_VSYNC_ACTIVE == 32'd1) ? i_dvp_vsync : ~i_dvp_vsync;", "assign w_vsync_active = (PARA_VSYNC_ACTIVE == 32'd1) ? ~i_dvp_vsync : i_dvp_vsync;")], []),
    ('M19', 'decode', 'misaligned FIFO_DATA address accepted as aligned', [(DEC, "assign o_fifo_aligned = (i_paddr == PARA_FIFO_DATA_ADDR[15:0]);", "assign o_fifo_aligned = (i_paddr[15:2] == PARA_FIFO_DATA_ADDR[15:2]);")], []),
    ('M21', 'rwi software first', 'flush request bit: a software write wins over the hardware clear (generator 3.6 behavior, repeated done kept)', [(CSRF, CSR_NEW, CSR_OLD)], ['f_csr']),
    ('M28', 'W1C race: software clear wins', 'an overflow event in the cycle of a software clear is lost', [(CSRF, "assign w_dvp_fifo_sts_ovf_nxt = (i_hw_we_dvp_fifo_sts_ovf) ? i_hw_wdata_dvp_fifo_sts_ovf", "assign w_dvp_fifo_sts_ovf_nxt = (i_hw_we_dvp_fifo_sts_ovf & ~(w_we_dvp_fifo_sts & (|w_wmask[3]))) ? i_hw_wdata_dvp_fifo_sts_ovf")], ['f_csr']),
    ('M29', 'gated sample without frame', 'gated pixel events are written without an armed frame', [(GATE, "& i_pclk_mode & reg_frame_active;", "& i_pclk_mode;")], []),
    ('M30', 'continuous sample without frame', 'continuous samples are accepted without an armed frame', [(CAP, "reg_frame_active & w_href_active;", "w_href_active;")], []),
    ('M32', 'timeout counter keeps counting', 'the empty-read counter is not cleared when data appears', [(APB, "| i_pwrite | ~i_fifo_aligned | ~i_fifo_empty)", "| i_pwrite | ~i_fifo_aligned)")], ['f_apb_data']),
    ('M34', 'gated VSYNC polarity', 'VSYNC polarity inverted in the gated bridge', [(GATE, "? reg_vsync_sync : ~reg_vsync_sync;", "? ~reg_vsync_sync : reg_vsync_sync;")], []),
    ('M37', 'CSR reset value: sticky overflow', 'the sticky overflow flag resets to 1', [(CSRF, "reg_dvp_fifo_sts_ovf <= 1'h0;", "reg_dvp_fifo_sts_ovf <= 1'h1;")], []),
    ('M38', 'CSR reset value: capture enable', 'capture is enabled out of reset', [(CSRF, "reg_dvp_ctrl_capture_en <= 1'h0;", "reg_dvp_ctrl_capture_en <= 1'h1;")], []),
    ('MP1', 'VSYNC polarity ignored (continuous)', 'build e1v0h0: the continuous path treats VSYNC as active high whatever the parameter', [(CAP, "assign w_vsync_active = (PARA_VSYNC_ACTIVE == 32'd1) ? i_dvp_vsync : ~i_dvp_vsync;", "assign w_vsync_active = i_dvp_vsync;")], [], 'e1v0h0'),
    ('MP2', 'HREF polarity ignored', 'build e1v0h0: HREF is treated as active high whatever the parameter', [(CAP, "assign w_href_active = (PARA_HREF_ACTIVE == 32'd1) ? i_dvp_href : ~i_dvp_href;", "assign w_href_active = i_dvp_href;")], [], 'e1v0h0'),
    ('MP3', 'sample edge ignored (continuous)', 'build e1v0h0: the continuous path always samples on the rising edge', [(CAP, "if (PARA_SAMPLE_EDGE == 32'd0) begin : gen_rise_sample", "if (1'b1) begin : gen_rise_sample")], [], 'e1v0h0'),
    ('MP4', 'VSYNC polarity ignored (gated)', 'build e1v0h0: the gated bridge treats VSYNC as active high whatever the parameter', [(GATE, "assign w_vsync_active = (PARA_VSYNC_ACTIVE == 32'd1) ? reg_vsync_sync : ~reg_vsync_sync;", "assign w_vsync_active = reg_vsync_sync;")], [], 'e1v0h0'),
    ('MP5', 'data width truncated', 'build w10e1v0: the continuous path drops data bits above bit 7', [(CAP, "assign o_afifo_wr_data = reg_afifo_wr_data;", "assign o_afifo_wr_data = {{(PARA_DATA_W-8){1'b0}}, reg_afifo_wr_data[7:0]};")], [], 'w10e1v0'),
    ('MP6', 'sample edge ignored (gated)', 'build e1v0h0: the gated path always captures on the rising edge', [(CAP, "if (PARA_SAMPLE_EDGE == 32'd0) begin : gen_rise_toggle", "if (1'b1) begin : gen_rise_toggle")], [], 'e1v0h0'),
    # shared FIFO, DMA batch, packing, padding, frame drop and interrupt (build f_d8 with tb_dvp_frame unless noted)
    ('MF01', 'overwrite on full', 'a pixel is stored although the FIFO is full', [(WR, "assign w_pixel_ok = i_pixel_en & ~reg_skip & ~reg_pad & ~w_full;", "assign w_pixel_ok = i_pixel_en & ~reg_skip & ~reg_pad;")], ['f_flush'], 'f_d8'),
    ('MF02', 'loss during padding not reported', 'a pixel lost during the padding sets no overflow', [(WR, "assign w_pixel_lost = i_pixel_en & ~reg_skip & (reg_pad | w_full);", "assign w_pixel_lost = i_pixel_en & ~reg_skip & w_full;")], [], 'f_d8'),
    ('MF03', 'no skip after a loss', 'pixels of a cut frame are stored again after the lost pixel', [(WR, "~i_frame_start & (reg_skip | (w_pixel_lost & i_drop_en));", "1'b0;")], [], 'f_d8'),
    ('MF04', 'skip not released', 'the frame start does not end the skipping', [(WR, "~i_frame_start & (reg_skip |", "(reg_skip |")], [], 'f_d8'),
    ('MF05', 'drop_en ignored', 'the rest of the frame is dropped although drop_en is 0', [(WR, "(reg_skip | (w_pixel_lost & i_drop_en))", "(reg_skip | w_pixel_lost)")], [], 'f_d8'),
    ('MF06', 'no padding at frame start', 'a frame start does not complete the last batch of the frame before', [(WR, "(reg_pad | i_frame_start | i_stopped |", "(reg_pad | i_stopped |")], [], 'f_d8'),
    ('MF07', 'no padding at capture off', 'disabling capture does not complete the last batch', [(WR, "(reg_pad | i_frame_start | i_stopped |", "(reg_pad | i_frame_start |")], [], 'f_d8'),
    ('MF08', 'padding value', 'padding stores the pixel bus instead of zero', [(WR, "assign o_mem_wr_data = reg_pad ? '0 : i_pixel_data;", "assign o_mem_wr_data = i_pixel_data;")], [], 'f_d8'),
    ('MF09', 'batch position', 'the batch position wraps one word late', [(WR, "assign w_batch_last = ((reg_batch_pos + 6'd1) == i_wmark);", "assign w_batch_last = (reg_batch_pos == i_wmark);")], [], 'f_d8'),
    ('MF10', 'stale batch position', 'the batch position keeps counting while pad_en is 0', [(WR, "else if (!i_pad_en || (i_wmark == 6'd0))", "else if (i_wmark == 6'd0)")], [], 'f_d8'),
    ('MF11', 'watermark 0 pads', 'watermark 0 is treated as a batch of 64 words', [(WR, "else if (!i_pad_en || (i_wmark == 6'd0))", "else if (!i_pad_en)")], [], 'f_d8'),
    ('MF12', 'early writer idle', 'the writer reports idle while padding is still needed', [(WR, "reg_idle     <= i_stopped & w_aligned & ~reg_pad & ~reg_in_frame & ~reg_end_pend;", "reg_idle     <= i_stopped;")], ['f_flush'], 'f_d8'),
    ('MF13', 'packed read pointer lanes', 'the synchronized read pointer keeps wrong lane bits with packing', [(WR, "assign w_rbin_sync[LPARA_LANE_W-1:0] = i_pack_en ? '0 : ", "assign w_rbin_sync[LPARA_LANE_W-1:0] = ")], [], 'f_d8'),
    ('MF14', 'lane order', 'pixels of a packed word are returned in the wrong lanes', [(RD, "o_rd_data[lane*LPARA_LANE_BIT +: PARA_DATA_W] = i_mem_rd_word[lane*PARA_DATA_W", "o_rd_data[lane*LPARA_LANE_BIT +: PARA_DATA_W] = i_mem_rd_word[(LPARA_LANE_NUM-1-lane)*PARA_DATA_W")], [], 'f_d8'),
    ('MF15', 'incomplete word visible', 'a packed word is readable before its last pixel arrived', [(RD, "(i_pack_en ? (w_occ_pixel >> LPARA_LANE_W) : w_occ_pixel)", "(i_pack_en ? ((w_occ_pixel + LPARA_PTR_W'(1)) >> LPARA_LANE_W) : w_occ_pixel)")], [], 'f_d8'),
    ('MF16', 'pop step', 'a packed read removes one pixel only', [(RD, "(i_pack_en ? LPARA_LANE_NUM[LPARA_PTR_W-1:0] : LPARA_PTR_W'(1))", "LPARA_PTR_W'(1)")], ['f_flush'], 'f_d8'),
    ('MF17', 'flush does not discard', 'a flush keeps the words of the FIFO', [(RD, "assign w_pop = ~w_no_word & (i_flush_req | i_rd_en);", "assign w_pop = ~w_no_word & i_rd_en;")], ['f_flush'], 'f_d8'),
    ('MF18', 'flush done too early', 'the flush ends without waiting for the writer and the pointer crossing', [(RD, "assign o_flush_done = i_flush_req & o_drained;", "assign o_flush_done = i_flush_req & w_no_word;")], ['f_flush'], 'f_d8'),
    ('MF19', 'read during flush', 'a pending flush shows readable data', [(RD, "assign o_empty = i_flush_req | w_no_word;", "assign o_empty = w_no_word;")], ['f_flush'], 'f_d8'),
    ('MF20', 'mode change without FIFO reset', 'the clock and packing modes change while the FIFO is running', [(BUF, "reg_fifo_rst_n <= (reg_seq > LPARA_SEQ_HOLD[2:0]) | ((reg_seq == LPARA_SEQ_IDLE[2:0]) & ~w_mode_differs);", "reg_fifo_rst_n <= 1'b1;")], ['f_flush'], 'f_d8'),
    ('MF21', 'packing change without FIFO reset', 'only a clock-mode change restarts the FIFO', [(BUF, "assign w_mode_differs = (reg_mode != i_pclk_mode) | (reg_pack != i_pack_en);", "assign w_mode_differs = (reg_mode != i_pclk_mode);")], ['f_flush'], 'f_d8'),
    ('MF22', 'capture starts during the FIFO reset', 'capture enable is not held back during a mode change', [(BUF, "reg_capture_go <= i_capture_en & (reg_seq == LPARA_SEQ_IDLE[2:0]) & ~w_mode_differs;", "reg_capture_go <= i_capture_en;")], ['f_flush'], 'f_d8'),
    ('MF23', 'mode change ignores queued data', 'a mode change is accepted while the FIFO holds words', [(BUF, "assign o_mode_change_safe = w_drained & ~i_flush_req &", "assign o_mode_change_safe = ~i_flush_req &")], []),
    ('MF24', 'wrong write clock', 'the continuous mode writes with CLK-APB', [(BUF, "    .S  (reg_mode),", "    .S  (1'b1),")], [], 'f_d8'),
    ('MF25', 'DMA threshold off by one', 'a request only when the occupancy is above the watermark', [(DMA, "~reg_open & (i_occupancy >= {1'b0, i_watermark})", "~reg_open & (i_occupancy > {1'b0, i_watermark})")], ['f_dma_req'], 'f_d8'),
    ('MF26', 'DMA re-arm by level (PB-01)', 'the next request also needs an occupancy below the watermark first (rule of the RTL before CSR v1.2)', [(DMA, "reg_open <= (reg_left != 6'd1);", "reg_open <= (reg_left != 6'd1) | (i_occupancy >= {1'b0, i_watermark});"), (DMA, "reg_left <= reg_left - 6'd1;", "reg_left <= (reg_left == 6'd1) ? 6'd1 : (reg_left - 6'd1);")], ['f_dma_req'], 'f_d8'),
    ('MF27', 'DMA re-arm early', 'the next request comes before the batch was read', [(DMA, "assign w_start = ~reg_req & ~reg_open &", "assign w_start = ~reg_req &")], ['f_dma_req'], 'f_d8'),
    ('MF28', 'DMA hold', 'the request drops without an acknowledge', [(DMA, "casez ({w_stop, w_start, i_dma_ack})", "casez ({w_stop, w_start, 1'b1})")], ['f_dma_req']),
    ('MF29', 'flush keeps the batch', 'a flush does not end an open DMA batch', [(DMA, "assign w_stop = i_flush_req | (i_watermark == 6'd0) |", "assign w_stop = (i_watermark == 6'd0) |")], ['f_dma_req'], 'f_d8'),
    ('MF30', 'DMA zero watermark', 'watermark 0 starts requests', [(DMA, "i_flush_req | (i_watermark == 6'd0) |", "i_flush_req |")], ['f_dma_req'], 'f_d8'),
    ('MF31', 'overflow event lost', 'an overflow does not set the sticky status', [(SVC, ".i_hw_we_dvp_fifo_sts_ovf       (w_overflow_event),", ".i_hw_we_dvp_fifo_sts_ovf       (1'b0),")], [], 'f_d8'),
    ('MF32', 'interrupt enable ignored', 'disabled events drive the interrupt', [(SVC, "|(w_irq_sts & w_irq_en)", "|w_irq_sts")], ['f_ctrl'], 'f_d8'),
    ('MF33', 'one interrupt source lost', 'the stop event does not drive the interrupt', [(SVC, "|(w_irq_sts & w_irq_en)", "|(w_irq_sts & w_irq_en & 7'h5F)")], ['f_ctrl'], 'f_d8'),
    ('MF34', 'use-case guard', 'pack, pad and drop change while a mode change is not safe', [(SVC, "w_mask_mode_wr ? {w_drop_en, w_pad_en, w_pack_en} : i_pwdata[5:3];", "i_pwdata[5:3];")], [], 'f_d8'),
    ('MF35', 'capture with flush', 'a write with fifo_flush and capture_en starts the capture', [(SVC, "assign w_mask_capture_wr = w_csr_ctrl_wr & ~w_capture_en & (w_flush_req | i_pwdata[2]);", "assign w_mask_capture_wr = 1'b0;")], []),
    ('MF36', 'frame count step', 'the frame counter adds two per accepted frame start', [(SVC, "reg_frame_count <= reg_frame_count + 16'd1;", "reg_frame_count <= reg_frame_count + 16'd2;")], []),
    ('MF37', 'CSR reset value: timeout', 'the empty-read timeout resets to 0', [(CSRF, "reg_dvp_timeout_cycles <= 16'hffff;", "reg_dvp_timeout_cycles <= 16'h0;")], []),
    ('MF38', 'CSR reset value: watermark', 'the watermark resets to a nonzero value', [(CSRF, "reg_dvp_wmark_level <= 6'h0;", "reg_dvp_wmark_level <= 6'h2;")], []),
    ('MF39', 'W1C race on the frame done event', 'a done event in the cycle of a software clear is lost', [(CSRF, "assign w_dvp_fifo_sts_done_nxt = (i_hw_we_dvp_fifo_sts_done) ?", "assign w_dvp_fifo_sts_done_nxt = (i_hw_we_dvp_fifo_sts_done & ~w_we_dvp_fifo_sts) ?")], ['f_csr'], 'f_d8'),
    ('MF40', 'zero extension', 'the bits above an unpacked pixel are not zero', [(RD, "    o_rd_data = '0;\n", "    o_rd_data = '1;\n")], [], 'f_d8'),
    ('MF41', 'done too early', 'the done event does not wait for the last word', [(RD, "assign o_frame_done = reg_end_pend & (reg_end_ptr == reg_rbin);", "assign o_frame_done = reg_end_pend;")], ['f_flush'], 'f_d8'),
    ('MF42', 'done missing', 'the done event is lost when the frame was read before its end was reported', [(RD, "reg_end_pend <= i_frame_end |", "reg_end_pend <= (i_frame_end & ~w_no_word) |")], ['f_flush'], 'f_d8'),
    ('MF43', 'frame end before the padding', 'the frame end is reported while padding is written', [(WR, "assign o_frame_end = reg_end_pend & ~reg_pad;", "assign o_frame_end = w_frame_close;")], ['f_flush'], 'f_d8'),
    ('MF44', 'wrong frame blamed', 'a loss in the ended frame is also charged to the next one', [(WR, "reg_lost      <= ~i_frame_start & (reg_lost | w_pixel_lost);", "reg_lost      <= reg_lost | w_pixel_lost;")], ['f_flush'], 'f_d8'),
    ('MF45', 'empty frame not detected', 'a frame without a pixel is reported as good', [(WR, "reg_end_empty <= ~(reg_got_pixel | i_pixel_en);", "reg_end_empty <= 1'b0;")], ['f_flush'], 'f_d8'),
    ('MF46', 'history direction', 'the newest frame result enters at the wrong end of the history', [(SVC, "reg_lost_hist <= {reg_lost_hist[2:0], w_frame_lost};", "reg_lost_hist <= {w_frame_lost, reg_lost_hist[3:1]};")], ['f_ctrl'], 'f_d8'),
    ('MF47', 'ended-frame count', 'only damaged frames are counted', [(SVC, "reg_end_count <= reg_end_count + 4'd1;", "reg_end_count <= reg_end_count + {3'd0, w_frame_err};")], ['f_ctrl'], 'f_d8'),
    ('MF48', 'frame error without empty frames', 'an empty frame raises no error', [(SVC, "assign w_frame_err = w_frame_end & (w_frame_lost | w_frame_empty);", "assign w_frame_err = w_frame_end & w_frame_lost;")], ['f_ctrl'], 'f_d8'),
    ('MF49', 'stop event too early', 'the stop event does not wait for the FIFO to be read', [(RD, "assign w_settling = ~i_capture_en & i_wr_idle & w_no_word;", "assign w_settling = ~i_capture_en & i_wr_idle;")], ['f_flush'], 'f_d8'),
    ('MF50', 'last frame not ended by a stop', 'a frame ends only at the next frame start', [(WR, "assign w_frame_close = reg_in_frame & (i_frame_start | i_stopped);", "assign w_frame_close = reg_in_frame & i_frame_start;")], [], 'f_d8'),
    ('MF51', 'data ready ignores the watermark', 'the data-ready level is set with one word', [(DMA, "assign o_data_rdy = ~w_stop &", "assign o_data_rdy = (i_occupancy != 7'd0) | ~w_stop &")], ['f_dma_req'], 'f_d8'),
    ('MF52', 'capture stop lost', 'a write that clears capture_en with fifo_flush set does not stop the capture (the RTL before 2026-12-28)', [(SVC, "assign w_mask_capture_wr = w_csr_ctrl_wr & ~w_capture_en & (w_flush_req | i_pwdata[2]);", "assign w_mask_capture_wr = w_csr_ctrl_wr & (w_flush_req | i_pwdata[2]);")], ['f_ctrl']),
    ('MF53', 'empty ignores the lane bits', 'without packing, up to three pixels are not seen by the reader', [(RD, "(i_pack_en | (i_wgray_sync[LPARA_LANE_W-1:0] == reg_rgray[LPARA_LANE_W-1:0]))", "1'b1")], [], 'f_d8'),
    ('MF54', 'empty compares the lane bits of a packed word', 'a packed word is readable before its last pixel arrived', [(RD, "(i_pack_en | (i_wgray_sync[LPARA_LANE_W-1:0] == reg_rgray[LPARA_LANE_W-1:0]))", "(i_wgray_sync[LPARA_LANE_W-1:0] == reg_rgray[LPARA_LANE_W-1:0])")], [], 'f_d8'),
    ('MF55', 'write clock not controlled in scan', 'the mode flop selects the write clock while the chains shift', [(BUF, "assign w_clk_sel = reg_mode | i_scan_mode;", "assign w_clk_sel = reg_mode;")], [], 'scan'),
    ('MF56', 'FIFO reset not controlled in scan', 'the FIFO reset flop resets the FIFO while the chains shift', [(BUF, ".S  (i_scan_mode),", ".S  (1'b0),")], [], 'scan'),
    ('MF57', 'APB reset not bypassed in scan', 'the reset of CLK-APB waits for the synchronizer in scan', [(TOP, ".i_clk_dst   (i_clk_apb),\n    .i_rst_n_src (i_rst_n_sys),\n    .i_scan_mode (i_scan_mode),", ".i_clk_dst   (i_clk_apb),\n    .i_rst_n_src (i_rst_n_sys),\n    .i_scan_mode (1'b0),")], [], 'scan'),
    ('MF58', 'write reset not bypassed in scan', 'the reset of the write clock waits for the synchronizer in scan', [(BUF, ".i_rst_n_src (w_rst_n_fifo),\n    .i_scan_mode (i_scan_mode),", ".i_rst_n_src (w_rst_n_fifo),\n    .i_scan_mode (1'b0),")], [], 'scan'),
    ('MF59', 'scan mode always active', 'the reset bypass is active in function mode', [(TOP, ".i_clk_dst   (i_clk_apb),\n    .i_rst_n_src (i_rst_n_sys),\n    .i_scan_mode (i_scan_mode),", ".i_clk_dst   (i_clk_apb),\n    .i_rst_n_src (i_rst_n_sys),\n    .i_scan_mode (1'b1),")], [], 'scan'),
]
# base-configuration tests, seed 1; order puts the cheapest discriminating tests first
TESTS = [('t_dvp_endpoint_errors', []), ('t_dvp_apb_protocol', []), ('t_dvp_timeout_boundary', []), ('t_dvp_overflow', []), ('t_dvp_dma_rearm', []),
         ('t_dvp_mode_guard', []), ('t_dvp_flush_handshake', []), ('t_dvp_flush_race', []), ('t_dvp_frame_counter', []), ('t_dvp_continuous_e2e', []), ('t_dvp_gated_e2e', []),
         ('t_dvp_reset_recovery', []), ('t_dvp_profiles', []), ('t_dvp_performance_characterization', ['+MODE=0']), ('t_dvp_performance_characterization', ['+MODE=1'])]
# tests of the f_d8 build: every directed test and three random seeds, in both clock modes
FRAME_TESTS = [(t, s, ['+MODE=%d' % m]) for t, seeds in [(x, (1,)) for x in R.FRAME_DIR] + [(R.FRAME_RANDOM, (1, 2, 3))] for s in seeds for m in (0, 1)]
BASE_DEFINES = ['P_W=8', 'P_EDGE=0', 'P_VS=1', 'P_HR=1', 'P_DEPTH=8']
FORMAL_ALL = dict(F.JOBS)
FAST_BUILD = [x for v in ('OPT_FAST', 'OPT_SLOW', 'OPT_GLOBAL') for x in ('-MAKEFLAGS', v + '=-O0')]   # one build per mutant and short runs: the C++ optimizer costs more than it saves


def copy_tree(dst):
    ip = R.IP
    root = os.path.dirname(ip)
    for rel in ('000_Common/rtl_lib', '000_Common/rtl_cells', '001_AsyncGrayFIFO/rtl', IPN + '/rtl', IPN + '/verification/env/formal'):
        shutil.copytree(os.path.join(root, rel), os.path.join(dst, rel))


def apply(dst, edits):
    for fn, old, new in edits:
        p = os.path.join(dst, IPN, 'rtl', fn)
        s = open(p, encoding='utf-8').read()
        if s.count(old) != 1:
            raise SystemExit('mutation text must match exactly once in %s: %r (found %d)' % (fn, old, s.count(old)))
        open(p, 'w', encoding='utf-8').write(s.replace(old, new))


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--out', default=os.path.join(R.VER, 'sim', 'final'))
    ap.add_argument('--only', nargs='*', default=[])
    ap.add_argument('--jobs', type=int, default=1, help='mutants run at the same time')
    ap.add_argument('--resume', action='store_true', help='keep the finished results (KILLED or SURVIVED) found in the existing mutation_<id>.log files and run only the rest')
    a = ap.parse_args()
    R.allowed_jobs(a.jobs)
    os.makedirs(a.out, exist_ok=True)
    budget = json.load(open(os.path.join(R.ENVD, 'config', 'resource_budget.json'), encoding='utf-8'))
    results = []
    matrix = {}      # mutant -> test -> FAIL (detected) or pass; every test runs, none stops the others
    def one(mutant):
        mid, cls, desc, edits, fnames, *cfg_opt = mutant
        frame = bool(cfg_opt) and cfg_opt[0] in R.FRAME_CONFIGS
        top, src, defines = ('tb_dvp_frame', R.SRC_FRAME, R.FRAME_CONFIGS[cfg_opt[0]][0]) if frame else ('tb_dvp_controller', R.SRC_ENV, R.CONFIGS[cfg_opt[0]][0] if cfg_opt and cfg_opt[0] in R.CONFIGS else BASE_DEFINES)
        cases = FRAME_TESTS if frame else [(t, 1, e) for t, e in TESTS]
        if cfg_opt and cfg_opt[0] in R.SCAN_CONFIGS:
            top, src, defines, cases = R.build_plan(cfg_opt[0])
        R.preflight(budget, a.out)
        prev = os.path.join(a.out, 'mutation_%s.log' % mid)
        if a.resume and os.path.exists(prev):
            last = [l for l in open(prev, encoding='utf-8', errors='replace').read().splitlines() if l.startswith('RESULT ')]
            if last and last[-1].split()[1] in ('KILLED', 'SURVIVED'):
                st = last[-1].split()[1]
                kb = ast.literal_eval(last[-1].split(' ', 2)[2])
                results.append({'id': mid, 'class': cls, 'description': desc, 'killed_by': kb, 'status': st})
                print('%s %-22s %-9s %s (kept from the earlier run)' % (mid, cls, st, ', '.join(kb)), flush=True)
                return
        tmp = tempfile.mkdtemp(prefix='dvp_mut_')
        log = open(os.path.join(a.out, 'mutation_%s.log' % mid), 'w', encoding='utf-8')
        rec = {'id': mid, 'class': cls, 'description': desc, 'killed_by': [], 'status': 'SURVIVED'}
        try:
            copy_tree(tmp)
            apply(tmp, edits)
            rtl = os.path.join(tmp, IPN, 'rtl')
            log.write('%s %s: %s\n' % (mid, cls, desc))
            for fn, old, new in edits:
                log.write('  %s: %r -> %r\n' % (fn, old, new))
            mdir = os.path.join(tmp, 'build')
            rc, _ = R.run(R.vl_common(top, mdir) + FAST_BUILD + ['-G' + d for d in defines] + ['-f', 'filelist.f'] + src,
                          rtl, os.path.join(tmp, 'compile.log'), 7200, 'mutant build ' + mid)
            if rc == 124:                                                      # the machine was too slow; this says nothing about the mutant
                rec['status'] = 'INCONCLUSIVE'
                log.write('build stopped at the time limit\n')
            elif rc != 0:
                rec['status'] = 'BUILD_FAIL'
                log.write('build failed (the mutant is not a valid design); first error: %s\n' % next((l for l in open(os.path.join(tmp, 'compile.log'), errors='replace') if 'rror' in l), ''))
            else:
                exe = os.path.join(mdir, 'V%s.exe' % top)
                cwd = os.path.join(tmp, 'cwd'); os.makedirs(cwd)
                for t, seed, extra in cases:
                    name = t + (extra[0] if extra else '') + ('+SEED=%d' % seed if seed != 1 else '')
                    plus = ['+AFIFO_MSYNC_SEED=%d' % seed, '+AFIFO_MSYNC_EN=1', '+RSTSYNC_MSYNC_SEED=%d' % seed, '+RSTSYNC_MSYNC_EN=1'] + extra
                    lp = os.path.join(tmp, 'case.log')
                    rc, _ = R.run([exe, '+TEST=' + t, '+SEED=%d' % seed, '+TIMEOUT_NS=2000000'] + plus, cwd, lp, 900, 'mutant %s %s' % (mid, t))
                    r = R.parse_log(lp)
                    log.write('  sim %-40s %s errors=%d\n' % (name, r['result'], r['errors']))
                    matrix.setdefault(mid, {})[name] = 'n/a' if rc == 124 else 'FAIL' if r['result'] != 'PASS' else 'pass'
                    if rc == 124:                                              # wall-clock limit of the host, not the watchdog of the bench
                        rec['inconclusive'] = True
                    elif r['result'] != 'PASS':
                        rec['killed_by'].append('sim:' + name)
                        first = next((l.strip() for l in open(lp, errors='replace') if l.startswith('DV_ERROR') or 'DV_TEST' in l), '')
                        log.write('    first message: %s\n' % first[:200])
                if fnames and rec['killed_by'] and 'f_flush' in fnames:   # its proof takes about one hour and cannot change the verdict any more
                    log.write('  formal f_flush not run: the mutant is already killed by simulation\n')
                    fnames = [n for n in fnames if n != 'f_flush']
                if fnames:
                    jobs = [(n, [t for t in FORMAL_ALL[n] if t != 'cover']) for n in fnames]
                    rows = F.run_all(os.path.join(tmp, IPN, 'verification', 'env', 'formal'), tmp, 'mut_', jobs)
                    for row in rows:
                        log.write('  formal %-12s %-6s %s\n' % (row['harness'], row['task'], row['result']))
                        if row['result'] not in ('PASS', 'FAIL'):                  # a timeout or tool error detects nothing
                            rec['inconclusive'] = True
                        if row['result'] == 'FAIL':
                            rec['killed_by'].append('formal:%s/%s' % (row['harness'], row['task']))
                rec['status'] = 'KILLED' if rec['killed_by'] else 'INCONCLUSIVE' if rec.pop('inconclusive', False) else 'SURVIVED'
        finally:
            log.write('RESULT %s %s\n' % (rec['status'], rec['killed_by']))
            log.close()
            shutil.rmtree(tmp, ignore_errors=True)
        results.append(rec)
        print('%s %-22s %-9s %s' % (mid, cls, rec['status'], ', '.join(rec['killed_by'])), flush=True)
    todo = [m for m in MUTANTS if not a.only or m[0] in a.only]
    with ThreadPoolExecutor(a.jobs) as ex:
        list(ex.map(one, todo))
    order = [m[0] for m in MUTANTS]
    results.sort(key=lambda r: order.index(r['id']))
    real = [r for r in results if r['id'] != 'M00']
    killed = [r for r in real if r['status'] == 'KILLED']
    json.dump({'results': results, 'mutants': len(real), 'killed': len(killed), 'survived': [r['id'] for r in real if r['status'] == 'SURVIVED'],
               'inconclusive': [r['id'] for r in real if r['status'] == 'INCONCLUSIVE'],
               'build_fail': [r['id'] for r in real if r['status'] == 'BUILD_FAIL'], 'control': next((r['status'] for r in results if r['id'] == 'M00'), 'not run')},
              open(os.path.join(a.out, 'mutation_summary.json'), 'w', encoding='utf-8'), indent=1)
    names = list(dict.fromkeys(n for m in matrix.values() for n in m))
    json.dump({'tests': names, 'matrix': matrix}, open(os.path.join(a.out, 'killmatrix.json'), 'w', encoding='utf-8'), indent=1)
    with open(os.path.join(a.out, 'killmatrix.csv'), 'w', newline='', encoding='utf-8') as f:
        w = csv.writer(f); mids = list(matrix); w.writerow(['test'] + mids)
        for n in names:
            w.writerow([n] + [matrix[m].get(n, '') for m in mids])
        w.writerow(['mutants detected'] + [sum(1 for n in names if matrix[m].get(n) == 'FAIL') for m in mids])
    with open(os.path.join(a.out, 'mutation_summary.csv'), 'w', newline='', encoding='utf-8') as f:
        w = csv.writer(f); w.writerow(['id', 'class', 'status', 'killed_by', 'description'])
        for r in results:
            w.writerow([r['id'], r['class'], r['status'], ';'.join(r['killed_by']), r['description']])
    print('MUTATION', len(real), 'mutants', 'killed', len(killed), 'survived', [r['id'] for r in real if r['status'] == 'SURVIVED'], 'inconclusive', [r['id'] for r in real if r['status'] == 'INCONCLUSIVE'])
    return 0


if __name__ == '__main__':
    sys.exit(main())
