/*
 * Project      : DVP_Controller
 * Author       : Nguyen Quan (user)
 * AI Flow      : VLSIT RTL Generator AI Automation Flow
 * AI Flow Page : https://github.com/nguyenquanicd/VLSIT_RTL_Generator_AI_Model
 * Date         : 2026-12-26
 * Description  : Write side of the shared pixel FIFO. Stores one pixel per entry, adds zero pixels
 *                up to the end of a word or DMA batch at a frame boundary, and drops the rest of a
 *                frame after an overflow. Implements REQ-FUNC-003, REQ-FUNC-011..013, DEC-036..038.
 */
`timescale 1ns/1ps

module m_dvp_fifo_wr #(
  // Parameter Description: number of pixels in the shared FIFO.
  // Parameter values: 8, 16, 32 or 64; default is 32.
  // Parameter unit: count
  parameter logic [31:0] PARA_FIFO_DEPTH = 32'd32,
  // Parameter Description: pixel width stored in one FIFO entry.
  // Parameter values: 8, 10, or 12; default is 8.
  // Parameter unit: bit
  parameter logic [31:0] PARA_DATA_W = 32'd8,
  localparam logic [31:0] LPARA_ADDR_W = $clog2(PARA_FIFO_DEPTH),
  localparam logic [31:0] LPARA_PTR_W = LPARA_ADDR_W + 32'd1,
  localparam logic [31:0] LPARA_LANE_W = (PARA_DATA_W == 32'd8) ? 32'd2 : 32'd1
) (
  // Selected write clock and its local reset
  input  wire                     i_clk_wr,
  input  wire                     i_rst_n_wr,

  // Static configuration; it changes only while capture is off
  input  wire                     i_pack_en,
  input  wire                     i_pad_en,
  input  wire                     i_drop_en,
  input  wire  [5:0]              i_wmark,

  // Pixel stream of the selected capture path
  input  wire                     i_pixel_en,
  input  wire  [PARA_DATA_W-1:0]  i_pixel_data,
  input  wire                     i_frame_start,
  input  wire                     i_stopped,

  // Synchronized read pointer (Gray) and the write pointer sent to the read side
  input  wire  [LPARA_PTR_W-1:0]  i_rgray_sync,
  output logic [LPARA_PTR_W-1:0]  o_wgray,

  // Memory write port, writer idle level and overflow pulse
  output logic                    o_mem_wr_en,
  output logic [LPARA_ADDR_W-1:0] o_mem_wr_addr,
  output logic [PARA_DATA_W-1:0]  o_mem_wr_data,
  output logic                    o_idle,
  output logic                    o_overflow,

  // Frame end pulse; the result of the ended frame is stable until the next frame end
  output logic                    o_frame_end,
  output logic                    o_frame_lost,
  output logic                    o_frame_empty
);

  // Write pointer, batch position and frame-recovery state.
  logic [LPARA_PTR_W-1:0] reg_wbin;
  logic [LPARA_PTR_W-1:0] reg_wgray;
  logic [5:0] reg_batch_pos;
  logic reg_pad;
  logic reg_skip;
  logic reg_idle;
  logic reg_overflow;
  logic reg_in_frame;
  logic reg_lost;
  logic reg_got_pixel;
  logic reg_end_pend;
  logic reg_end_lost;
  logic reg_end_empty;
  logic [LPARA_PTR_W-1:0] w_rbin_raw;
  logic [LPARA_PTR_W-1:0] w_rbin_sync;
  logic [LPARA_PTR_W-1:0] w_wbin_nxt;
  logic w_full;
  logic w_lane_first;
  logic w_lane_last;
  logic w_aligned;
  logic w_pixel_ok;
  logic w_pixel_lost;
  logic w_wr_en;
  logic w_batch_last;
  logic w_frame_close;

  // Convert the synchronized read pointer to binary.
  always_comb begin : p_com_rbin_raw
    w_rbin_raw = '0;
    for (int idx = 0; idx < LPARA_PTR_W; idx++) begin
      w_rbin_raw[idx] = ^(i_rgray_sync >> idx);
    end
  end

  // A packed read removes a whole word, so the lane bits of the read pointer are 0.
  assign w_rbin_sync[LPARA_PTR_W-1:LPARA_LANE_W] = w_rbin_raw[LPARA_PTR_W-1:LPARA_LANE_W];
  assign w_rbin_sync[LPARA_LANE_W-1:0] = i_pack_en ? '0 : w_rbin_raw[LPARA_LANE_W-1:0];

  // Full: the pointers address the same entry and differ in the wrap bit.
  assign w_full = (reg_wbin[LPARA_PTR_W-1] != w_rbin_sync[LPARA_PTR_W-1]) &
                  (reg_wbin[LPARA_ADDR_W-1:0] == w_rbin_sync[LPARA_ADDR_W-1:0]);

  // Lane position; without packing every pixel is a complete word.
  assign w_lane_first = ~i_pack_en | (reg_wbin[LPARA_LANE_W-1:0] == '0);
  assign w_lane_last = ~i_pack_en | (&reg_wbin[LPARA_LANE_W-1:0]);

  // Aligned: the next pixel would open a new word and, with padding, a new DMA batch.
  assign w_aligned = w_lane_first & (reg_batch_pos == 6'd0);

  // A pixel is stored when there is space and no padding is in progress. Any other pixel of an
  // accepted frame is lost and reported.
  assign w_pixel_ok = i_pixel_en & ~reg_skip & ~reg_pad & ~w_full;
  assign w_pixel_lost = i_pixel_en & ~reg_skip & (reg_pad | w_full);
  assign w_wr_en = w_pixel_ok | (reg_pad & ~w_aligned & ~w_full);
  assign w_wbin_nxt = reg_wbin + LPARA_PTR_W'(w_wr_en);
  assign w_batch_last = ((reg_batch_pos + 6'd1) == i_wmark);

  // Memory write port: padding writes zero pixels.
  assign o_mem_wr_en = w_wr_en;
  assign o_mem_wr_addr = reg_wbin[LPARA_ADDR_W-1:0];
  assign o_mem_wr_data = reg_pad ? '0 : i_pixel_data;
  assign o_wgray = reg_wgray;
  assign o_idle = reg_idle;
  assign o_overflow = reg_overflow;

  // Write pointer in binary and Gray code; the Gray register launches the clock crossing.
  always_ff @(posedge i_clk_wr, negedge i_rst_n_wr) begin : p_ff_wptr
    if (!i_rst_n_wr) begin
      reg_wbin  <= '0;
      reg_wgray <= '0;
    end else begin
      reg_wbin  <= w_wbin_nxt;
      reg_wgray <= w_wbin_nxt ^ (w_wbin_nxt >> 1);
    end
  end

  // Count complete words modulo the batch size. Without padding or a watermark it stays 0.
  always_ff @(posedge i_clk_wr, negedge i_rst_n_wr) begin : p_ff_batch_pos
    if (!i_rst_n_wr)
      reg_batch_pos <= '0;
    else if (!i_pad_en || (i_wmark == 6'd0))
      reg_batch_pos <= '0;
    else if (w_wr_en && w_lane_last)
      reg_batch_pos <= w_batch_last ? 6'd0 : (reg_batch_pos + 6'd1);
  end

  // Pad from a frame start, the end of capture or an overflow until the write pointer is aligned.
  // After an overflow, skip pixels until the next frame start.
  always_ff @(posedge i_clk_wr, negedge i_rst_n_wr) begin : p_ff_frame
    if (!i_rst_n_wr) begin
      reg_pad  <= 1'b0;
      reg_skip <= 1'b0;
    end else begin
      reg_pad  <= (reg_pad | i_frame_start | i_stopped | (w_pixel_lost & i_drop_en)) & ~w_aligned;
      reg_skip <= ~i_frame_start & (reg_skip | (w_pixel_lost & i_drop_en));
    end
  end

  // A frame ends at the next frame start or when capture stops.
  assign w_frame_close = reg_in_frame & (i_frame_start | i_stopped);

  // Collect the result of the open frame: a lost pixel, and any pixel at all.
  always_ff @(posedge i_clk_wr, negedge i_rst_n_wr) begin : p_ff_open_frame
    if (!i_rst_n_wr) begin
      reg_in_frame  <= 1'b0;
      reg_lost      <= 1'b0;
      reg_got_pixel <= 1'b0;
    end else begin
      reg_in_frame  <= i_frame_start | (reg_in_frame & ~i_stopped);
      reg_lost      <= ~i_frame_start & (reg_lost | w_pixel_lost);
      reg_got_pixel <= ~i_frame_start & (reg_got_pixel | i_pixel_en);
    end
  end

  // Hold the result of the ended frame and report the end after its last padding pixel.
  always_ff @(posedge i_clk_wr, negedge i_rst_n_wr) begin : p_ff_frame_end
    if (!i_rst_n_wr) begin
      reg_end_pend  <= 1'b0;
      reg_end_lost  <= 1'b0;
      reg_end_empty <= 1'b0;
    end else begin
      reg_end_pend <= w_frame_close | (reg_end_pend & reg_pad);
      if (w_frame_close) begin
        reg_end_lost  <= reg_lost | w_pixel_lost;
        reg_end_empty <= ~(reg_got_pixel | i_pixel_en);
      end
    end
  end

  // The write pointer of the last word left its register at least one cycle before this pulse.
  assign o_frame_end = reg_end_pend & ~reg_pad;
  assign o_frame_lost = reg_end_lost;
  assign o_frame_empty = reg_end_empty;

  // Writer idle level and registered overflow event for the crossings to CLK-APB. The writer is
  // not idle before the frame end was reported.
  always_ff @(posedge i_clk_wr, negedge i_rst_n_wr) begin : p_ff_sts
    if (!i_rst_n_wr) begin
      reg_idle     <= 1'b1;
      reg_overflow <= 1'b0;
    end else begin
      reg_idle     <= i_stopped & w_aligned & ~reg_pad & ~reg_in_frame & ~reg_end_pend;
      reg_overflow <= w_pixel_lost;
    end
  end

endmodule
