/*
 * Project      : DVP_Controller
 * Author       : Nguyen Quan (user)
 * AI Flow      : VLSIT RTL Generator AI Automation Flow
 * AI Flow Page : https://github.com/nguyenquanicd/VLSIT_RTL_Generator_AI_Model
 * Date         : 2026-12-26
 * Description  : Read side of the shared pixel FIFO in CLK-APB. Returns one pixel or one packed
 *                word per read, reports the occupancy in words and empties the FIFO during a flush.
 *                Implements REQ-FUNC-008, REQ-FUNC-010, REQ-FUNC-011, DEC-036 and DEC-039.
 */
`timescale 1ns/1ps

module m_dvp_fifo_rd #(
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
  localparam logic [31:0] LPARA_LANE_W = (PARA_DATA_W == 32'd8) ? 32'd2 : 32'd1,
  localparam logic [31:0] LPARA_LANE_NUM = 32'd1 << LPARA_LANE_W,
  localparam logic [31:0] LPARA_LANE_BIT = 32'd32 >> LPARA_LANE_W,
  localparam logic [31:0] LPARA_SETTLE_LAST = 32'd6
) (
  // APB clock and the FIFO reset
  input  wire                                   i_clk_apb,
  input  wire                                   i_rst_n_fifo,

  // Packing mode and flush control
  input  wire                                   i_pack_en,
  input  wire                                   i_flush_req,
  input  wire                                   i_capture_en,
  input  wire                                   i_wr_idle,
  input  wire                                   i_frame_end,
  output logic                                  o_flush_done,
  output logic                                  o_frame_done,
  output logic                                  o_stopped,
  output logic                                  o_drained,

  // Synchronized write pointer (Gray) and the read pointer sent to the write side
  input  wire  [LPARA_PTR_W-1:0]                i_wgray_sync,
  output logic [LPARA_PTR_W-1:0]                o_rgray,

  // Memory word that holds the next pixels
  output logic [LPARA_ADDR_W-LPARA_LANE_W-1:0]  o_mem_rd_addr,
  input  wire  [LPARA_LANE_NUM*PARA_DATA_W-1:0] i_mem_rd_word,

  // Read port and status
  input  wire                                   i_rd_en,
  output logic [31:0]                           o_rd_data,
  output logic                                  o_empty,
  output logic                                  o_full,
  output logic [6:0]                            o_occupancy
);

  // Read pointer, occupancy and flush settling count.
  logic [LPARA_PTR_W-1:0] reg_rbin;
  logic [LPARA_PTR_W-1:0] reg_rgray;
  logic [2:0] reg_settle;
  logic [LPARA_PTR_W-1:0] reg_end_ptr;
  logic reg_end_pend;
  logic [LPARA_PTR_W-1:0] w_wbin_sync;
  logic [LPARA_PTR_W-1:0] w_rbin_nxt;
  logic [LPARA_PTR_W-1:0] w_rgray_nxt;
  logic [LPARA_PTR_W-1:0] w_occ_pixel;
  logic w_no_word;
  logic w_pop;
  logic w_settling;

  // Convert the synchronized write pointer to binary.
  always_comb begin : p_com_wbin_sync
    w_wbin_sync = '0;
    for (int idx = 0; idx < LPARA_PTR_W; idx++) begin
      w_wbin_sync[idx] = ^(i_wgray_sync >> idx);
    end
  end

  // Occupancy in pixels and in FIFO_DATA words; an incomplete packed word is not visible.
  assign w_occ_pixel = w_wbin_sync - reg_rbin;
  assign o_occupancy = 7'(i_pack_en ? (w_occ_pixel >> LPARA_LANE_W) : w_occ_pixel);
  // No word is visible when the Gray pointers match; with packing only the word bits count.
  assign w_no_word = (i_wgray_sync[LPARA_PTR_W-1:LPARA_LANE_W] == reg_rgray[LPARA_PTR_W-1:LPARA_LANE_W]) &
                     (i_pack_en | (i_wgray_sync[LPARA_LANE_W-1:0] == reg_rgray[LPARA_LANE_W-1:0]));

  // A pending flush shows an empty and full FIFO, so neither side of the bus uses it.
  assign o_empty = i_flush_req | w_no_word;
  assign o_full = i_flush_req | w_occ_pixel[LPARA_PTR_W-1];

  // A flush reads one word per cycle and discards it, so the Gray pointer still changes one bit.
  assign w_pop = ~w_no_word & (i_flush_req | i_rd_en);

  // Advanced read pointer: a packed word holds LPARA_LANE_NUM pixels.
  assign w_rbin_nxt = reg_rbin + (i_pack_en ? LPARA_LANE_NUM[LPARA_PTR_W-1:0] : LPARA_PTR_W'(1));

  // Gray code of the advanced pointer. With packing it counts words and the lane bits stay 0.
  always_comb begin : p_com_rgray_nxt
    w_rgray_nxt = w_rbin_nxt ^ (w_rbin_nxt >> 1);
    if (i_pack_en)
      w_rgray_nxt[LPARA_LANE_W-1:0] = '0;
  end

  // Launch register of the pointer crossing.
  assign o_rgray = reg_rgray;

  // Read data: all lanes of the memory word, or the addressed pixel in the low bits.
  assign o_mem_rd_addr = reg_rbin[LPARA_ADDR_W-1:LPARA_LANE_W];

  // Expand the lanes to 32 bits or select one pixel.
  always_comb begin : p_com_rd_data
    o_rd_data = '0;
    for (int lane = 0; lane < LPARA_LANE_NUM; lane++) begin
      if (i_pack_en)
        o_rd_data[lane*LPARA_LANE_BIT +: PARA_DATA_W] = i_mem_rd_word[lane*PARA_DATA_W +: PARA_DATA_W];
      else if (reg_rbin[LPARA_LANE_W-1:0] == LPARA_LANE_W'(lane))
        o_rd_data[PARA_DATA_W-1:0] = i_mem_rd_word[lane*PARA_DATA_W +: PARA_DATA_W];
    end
  end

  // The FIFO is drained when capture is off, the writer is idle and no word is visible for seven
  // cycles, which is longer than the synchronizers.
  assign o_drained = &reg_settle;
  assign o_flush_done = i_flush_req & o_drained;
  assign w_settling = ~i_capture_en & i_wr_idle & w_no_word;

  // Stopped event: the settling count reaches its end, or a flush finishes.
  assign o_stopped = (w_settling & (reg_settle == LPARA_SETTLE_LAST[2:0])) | o_flush_done;

  // Frame done: the read pointer reached the write pointer that was seen at the frame end.
  assign o_frame_done = reg_end_pend & (reg_end_ptr == reg_rbin);

  // Keep the write pointer of the newest frame end; the pointer crossing is shorter than the event
  // crossing, so it holds every word of the ended frame. An incomplete packed word is left out.
  always_ff @(posedge i_clk_apb, negedge i_rst_n_fifo) begin : p_ff_frame_end
    if (!i_rst_n_fifo) begin
      reg_end_pend <= 1'b0;
      reg_end_ptr  <= '0;
    end else begin
      reg_end_pend <= i_frame_end | (reg_end_pend & ~o_frame_done);
      if (i_frame_end) begin
        reg_end_ptr[LPARA_PTR_W-1:LPARA_LANE_W] <= w_wbin_sync[LPARA_PTR_W-1:LPARA_LANE_W];
        reg_end_ptr[LPARA_LANE_W-1:0] <= i_pack_en ? '0 : w_wbin_sync[LPARA_LANE_W-1:0];
      end
    end
  end

  // Read pointer in binary and Gray code; the Gray register is the launch register of the crossing.
  always_ff @(posedge i_clk_apb, negedge i_rst_n_fifo) begin : p_ff_rptr
    if (!i_rst_n_fifo) begin
      reg_rbin  <= '0;
      reg_rgray <= '0;
    end else if (w_pop) begin
      reg_rbin  <= w_rbin_nxt;
      reg_rgray <= w_rgray_nxt;
    end
  end

  // Count idle and empty cycles; saturate at seven and restart on any activity.
  always_ff @(posedge i_clk_apb, negedge i_rst_n_fifo) begin : p_ff_settle
    if (!i_rst_n_fifo)
      reg_settle <= '1;
    else if (!w_settling)
      reg_settle <= '0;
    else if (!o_drained)
      reg_settle <= reg_settle + 3'd1;
  end

endmodule
