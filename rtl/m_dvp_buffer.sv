/*
 * Project      : DVP_Controller
 * Author       : Nguyen Quan and Codex (user)
 * AI Flow      : VLSIT RTL Generator AI Automation Flow
 * AI Flow Page : https://github.com/nguyenquanicd/VLSIT_RTL_Generator_AI_Model
 * Date         : 2026-11-22
 * Description  : Shared pixel FIFO of both PCLK modes. Selects the write clock, switches the modes
 *                only while the FIFO is in reset, and holds the memory and the clock crossings.
 *                Implements REQ-FUNC-003..006, REQ-FUNC-010, DEC-036, DEC-039, DEC-040 and DEC-051.
 */
`timescale 1ns/1ps

module m_dvp_buffer #(
  // Parameter Description: number of pixels in the shared FIFO.
  // Parameter values: 8, 16, 32 or 64; default is 32.
  // Parameter unit: count
  parameter logic [31:0] PARA_FIFO_DEPTH = 32'd32,
  // Parameter Description: pixel width stored in one FIFO entry.
  // Parameter values: 8, 10, or 12; default is 8.
  // Parameter unit: bit
  parameter logic [31:0] PARA_DATA_W = 32'd8,
  // Parameter Description: synchronizer cell selection of every FIFO crossing.
  // Parameter values: 0 to 4; default is 2.
  // Parameter unit: none
  parameter logic [31:0] PARA_AFIFO_CELL_TYPE = 32'd2,
  // Parameter Description: active logic level of the sensor VSYNC pulse.
  // Parameter values: 0 (active-low) or 1 (active-high); default is 1.
  // Parameter unit: none
  parameter logic [31:0] PARA_VSYNC_ACTIVE = 32'd1,
  localparam logic [31:0] LPARA_ADDR_W = $clog2(PARA_FIFO_DEPTH),
  localparam logic [31:0] LPARA_PTR_W = LPARA_ADDR_W + 32'd1,
  localparam logic [31:0] LPARA_LANE_W = (PARA_DATA_W == 32'd8) ? 32'd2 : 32'd1,
  localparam logic [31:0] LPARA_LANE_NUM = 32'd1 << LPARA_LANE_W,
  localparam logic [31:0] LPARA_SEQ_IDLE = 32'd0,
  localparam logic [31:0] LPARA_SEQ_LOAD = 32'd2,
  localparam logic [31:0] LPARA_SEQ_HOLD = 32'd3,
  localparam logic [31:0] LPARA_EVENT_W = 32'd3
) (
  // APB and sensor clocks, and static scan mode
  input  wire                    i_clk_apb,
  input  wire                    i_rst_n_apb,
  input  wire                    i_clk_dvp,
  input  wire                    i_scan_mode,

  // Software configuration
  input  wire                    i_capture_en,
  input  wire                    i_pclk_mode,
  input  wire                    i_pack_en,
  input  wire                    i_pad_en,
  input  wire                    i_drop_en,
  input  wire  [5:0]             i_wmark,
  output logic                   o_capture_go,

  // Continuous-mode capture path in the PCLK domain
  input  wire                    i_cont_frame_active,
  input  wire                    i_cont_frame_start,
  input  wire                    i_cont_wr_en,
  input  wire  [PARA_DATA_W-1:0] i_cont_wr_data,
  input  wire                    i_capture_quiescent,

  // Gated-mode capture path held at the source
  input  wire                    i_dvp_vsync,
  input  wire                    i_pixel_toggle,
  input  wire  [PARA_DATA_W-1:0] i_gated_data,

  // FIFO read port, flush and status
  input  wire                    i_flush_req,
  input  wire                    i_rd_en,
  output logic [31:0]            o_rd_data,
  output logic                   o_empty,
  output logic                   o_full,
  output logic [6:0]             o_occupancy,
  output logic                   o_active,
  output logic                   o_overflow_event,
  output logic                   o_mode_change_safe,
  output logic                   o_frame_start,
  output logic                   o_flush_done,

  // Frame results: the two flags are valid with the frame end event
  output logic                   o_frame_end,
  output logic                   o_frame_lost,
  output logic                   o_frame_empty,
  output logic                   o_frame_done,
  output logic                   o_stopped
);

  // Mode sequencer: hold the reset, change the clock select, then wait for the reset release.
  logic [2:0] reg_seq;
  logic reg_mode;
  logic reg_pack;
  logic reg_fifo_rst_n;
  logic reg_capture_go;
  logic w_rst_n_fifo;
  logic w_clk_sel;
  logic w_mode_differs;
  logic w_clk_wr;
  logic w_rst_n_wr;

  // Selected pixel stream and gated-mode bridge outputs.
  logic w_gate_frame_active;
  logic w_gate_frame_start;
  logic w_gate_wr_en;
  logic [PARA_DATA_W-1:0] w_gate_wr_data;
  logic w_gate_quiescent;
  logic w_pixel_en;
  logic [PARA_DATA_W-1:0] w_pixel_data;
  logic w_frame_start;
  logic w_stopped;

  // FIFO memory, pointers and crossings.
  logic [PARA_DATA_W-1:0] reg_mem [PARA_FIFO_DEPTH-1:0];
  logic w_mem_wr_en;
  logic [LPARA_ADDR_W-1:0] w_mem_wr_addr;
  logic [PARA_DATA_W-1:0] w_mem_wr_data;
  logic [LPARA_ADDR_W-LPARA_LANE_W-1:0] w_mem_rd_addr;
  logic [LPARA_LANE_NUM*PARA_DATA_W-1:0] w_mem_rd_word;
  logic [LPARA_PTR_W-1:0] w_wgray;
  logic [LPARA_PTR_W-1:0] w_wgray_sync;
  logic [LPARA_PTR_W-1:0] w_rgray;
  logic [LPARA_PTR_W-1:0] w_rgray_sync;
  logic w_wr_idle;
  logic w_wr_idle_sync;
  logic w_cont_active_sync;
  logic w_overflow;
  logic w_frame_end;
  logic w_drained;

  // A new clock mode or packing mode restarts the FIFO with both pointers at 0.
  assign w_mode_differs = (reg_mode != i_pclk_mode) | (reg_pack != i_pack_en);

  // Step through the mode change; the counter runs once and returns to idle.
  always_ff @(posedge i_clk_apb, negedge i_rst_n_apb) begin : p_ff_seq
    if (!i_rst_n_apb)
      reg_seq <= LPARA_SEQ_IDLE[2:0];
    else if (w_mode_differs || (reg_seq != LPARA_SEQ_IDLE[2:0]))
      reg_seq <= reg_seq + 3'd1;
  end

  // The active modes, including the clock select, change only while the FIFO reset is asserted.
  always_ff @(posedge i_clk_apb, negedge i_rst_n_apb) begin : p_ff_mode
    if (!i_rst_n_apb) begin
      reg_mode <= 1'b0;
      reg_pack <= 1'b0;
    end else if (reg_seq == LPARA_SEQ_LOAD[2:0]) begin
      reg_mode <= i_pclk_mode;
      reg_pack <= i_pack_en;
    end
  end

  // Registered FIFO reset without a glitch, and capture enable held back until the FIFO is ready.
  always_ff @(posedge i_clk_apb, negedge i_rst_n_apb) begin : p_ff_fifo_ctrl
    if (!i_rst_n_apb) begin
      reg_fifo_rst_n <= 1'b0;
      reg_capture_go <= 1'b0;
    end else begin
      reg_fifo_rst_n <= (reg_seq > LPARA_SEQ_HOLD[2:0]) | ((reg_seq == LPARA_SEQ_IDLE[2:0]) & ~w_mode_differs);
      reg_capture_go <= i_capture_en & (reg_seq == LPARA_SEQ_IDLE[2:0]) & ~w_mode_differs;
    end
  end
  // Capture enable for both capture paths.
  assign o_capture_go = reg_capture_go;

  // FIFO reset: in scan mode the APB reset replaces the flop, so shifting cannot reset the FIFO.
  VLSIT_CELL_MUX2 u_dont_touch_fifo_rst_mux (
    .I0 (reg_fifo_rst_n),
    .I1 (i_rst_n_apb),
    .S  (i_scan_mode),
    .Z  (w_rst_n_fifo)
  );

  // Write clock: PCLK in continuous mode, CLK-APB in gated mode and in scan mode.
  assign w_clk_sel = reg_mode | i_scan_mode;
  VLSIT_CELL_CKMUX2 u_dont_touch_clk_wr_mux (
    .I0 (i_clk_dvp),
    .I1 (i_clk_apb),
    .S  (w_clk_sel),
    .Z  (w_clk_wr)
  );

  // Write-side reset: asserted at once, released on the selected write clock.
  m_vlsit_rst_sync_scan u_rst_sync_wr (
    .i_clk_dst   (w_clk_wr),
    .i_rst_n_src (w_rst_n_fifo),
    .i_scan_mode (i_scan_mode),
    .o_rst_n_dst (w_rst_n_wr)
  );

  // Bridge the gated sensor signals into CLK-APB.
  m_dvp_gate_bridge #(
    .PARA_DATA_W       (PARA_DATA_W),
    .PARA_VSYNC_ACTIVE (PARA_VSYNC_ACTIVE)
  ) u_dvp_gate_bridge (
    .i_clk_apb        (i_clk_apb),
    .i_rst_n_apb      (i_rst_n_apb),
    .i_dvp_vsync      (i_dvp_vsync),
    .i_pixel_data     (i_gated_data),
    .i_pixel_toggle   (i_pixel_toggle),
    .i_capture_en     (reg_capture_go),
    .i_pclk_mode      (i_pclk_mode),
    .o_frame_active   (w_gate_frame_active),
    .o_frame_start    (w_gate_frame_start),
    .o_sfifo_wr_en    (w_gate_wr_en),
    .o_sfifo_wr_data  (w_gate_wr_data),
    .o_path_quiescent (w_gate_quiescent)
  );

  // Select the pixel stream that belongs to the selected write clock.
  assign w_pixel_en = reg_mode ? w_gate_wr_en : i_cont_wr_en;
  assign w_pixel_data = reg_mode ? w_gate_wr_data : i_cont_wr_data;
  assign w_frame_start = reg_mode ? w_gate_frame_start : i_cont_frame_start;
  assign w_stopped = reg_mode ? (w_gate_quiescent & ~reg_capture_go) : i_capture_quiescent;

  // Write side: pointer, padding and frame recovery.
  m_dvp_fifo_wr #(
    .PARA_FIFO_DEPTH (PARA_FIFO_DEPTH),
    .PARA_DATA_W     (PARA_DATA_W)
  ) u_dvp_fifo_wr (
    .i_clk_wr      (w_clk_wr),
    .i_rst_n_wr    (w_rst_n_wr),
    .i_pack_en     (reg_pack),
    .i_pad_en      (i_pad_en),
    .i_drop_en     (i_drop_en),
    .i_wmark       (i_wmark),
    .i_pixel_en    (w_pixel_en),
    .i_pixel_data  (w_pixel_data),
    .i_frame_start (w_frame_start),
    .i_stopped     (w_stopped),
    .i_rgray_sync  (w_rgray_sync),
    .o_wgray       (w_wgray),
    .o_mem_wr_en   (w_mem_wr_en),
    .o_mem_wr_addr (w_mem_wr_addr),
    .o_mem_wr_data (w_mem_wr_data),
    .o_idle        (w_wr_idle),
    .o_overflow    (w_overflow),
    .o_frame_end   (w_frame_end),
    .o_frame_lost  (o_frame_lost),
    .o_frame_empty (o_frame_empty)
  );

  // Pixel memory without reset: the pointers decide which entries are valid.
  always_ff @(posedge w_clk_wr) begin : p_ff_mem
    if (w_mem_wr_en)
      reg_mem[w_mem_wr_addr] <= w_mem_wr_data;
  end

  // Read all lanes of one word; the entries are stable once the write pointer has arrived.
  always_comb begin : p_com_mem_rd
    w_mem_rd_word = '0;
    for (int lane = 0; lane < LPARA_LANE_NUM; lane++) begin
      w_mem_rd_word[lane*PARA_DATA_W +: PARA_DATA_W] = reg_mem[{w_mem_rd_addr, LPARA_LANE_W'(lane)}];
    end
  end

  // Read side: data, occupancy and flush.
  m_dvp_fifo_rd #(
    .PARA_FIFO_DEPTH (PARA_FIFO_DEPTH),
    .PARA_DATA_W     (PARA_DATA_W)
  ) u_dvp_fifo_rd (
    .i_clk_apb     (i_clk_apb),
    .i_rst_n_fifo  (w_rst_n_fifo),
    .i_pack_en     (reg_pack),
    .i_flush_req   (i_flush_req),
    .i_capture_en  (i_capture_en),
    .i_wr_idle     (w_wr_idle_sync),
    .i_frame_end   (o_frame_end),
    .o_flush_done  (o_flush_done),
    .o_frame_done  (o_frame_done),
    .o_stopped     (o_stopped),
    .o_drained     (w_drained),
    .i_wgray_sync  (w_wgray_sync),
    .o_rgray       (w_rgray),
    .o_mem_rd_addr (w_mem_rd_addr),
    .i_mem_rd_word (w_mem_rd_word),
    .i_rd_en       (i_rd_en),
    .o_rd_data     (o_rd_data),
    .o_empty       (o_empty),
    .o_full        (o_full),
    .o_occupancy   (o_occupancy)
  );

  // Pointer crossings between the write clock and CLK-APB.
  m_vlsit_afifo_sync #(
    .PARA_AFIFO_SYNC_W       (LPARA_PTR_W),
    .PARA_AFIFO_SYNC_RST_VAL (32'd0),
    .PARA_AFIFO_CELL_TYPE    (PARA_AFIFO_CELL_TYPE)
  ) u_wgray_sync (
    .i_clk_dst   (i_clk_apb),
    .i_rst_n_dst (w_rst_n_fifo),
    .i_data      (w_wgray),
    .o_data      (w_wgray_sync)
  );

  m_vlsit_afifo_sync #(
    .PARA_AFIFO_SYNC_W       (LPARA_PTR_W),
    .PARA_AFIFO_SYNC_RST_VAL (32'd0),
    .PARA_AFIFO_CELL_TYPE    (PARA_AFIFO_CELL_TYPE)
  ) u_rgray_sync (
    .i_clk_dst   (w_clk_wr),
    .i_rst_n_dst (w_rst_n_wr),
    .i_data      (w_rgray),
    .o_data      (w_rgray_sync)
  );

  // Level crossings: the writer is idle after reset, so its synchronizer resets to 1.
  m_vlsit_afifo_cell_sync #(
    .PARA_AFIFO_CELL_RST_VAL (32'd1),
    .PARA_AFIFO_CELL_TYPE    (PARA_AFIFO_CELL_TYPE)
  ) u_wr_idle_sync (
    .i_clk_dst   (i_clk_apb),
    .i_rst_n_dst (w_rst_n_fifo),
    .i_d         (w_wr_idle),
    .o_q         (w_wr_idle_sync)
  );

  m_vlsit_afifo_cell_sync #(
    .PARA_AFIFO_CELL_RST_VAL (32'd0),
    .PARA_AFIFO_CELL_TYPE    (PARA_AFIFO_CELL_TYPE)
  ) u_cont_active_sync (
    .i_clk_dst   (i_clk_apb),
    .i_rst_n_dst (i_rst_n_apb),
    .i_d         (i_cont_frame_active),
    .o_q         (w_cont_active_sync)
  );

  // Event crossings: frame end, overflow and accepted frame start. The result flags of the frame
  // end stay stable in the write domain while its event crosses.
  m_vlsit_event_sync #(
    .PARA_EVENT_SYNC_W         (LPARA_EVENT_W),
    .PARA_EVENT_SYNC_CELL_TYPE (PARA_AFIFO_CELL_TYPE)
  ) u_event_sync (
    .i_clk_src   (w_clk_wr),
    .i_rst_n_src (w_rst_n_wr),
    .i_clk_dst   (i_clk_apb),
    .i_rst_n_dst (w_rst_n_fifo),
    .i_event_src ({w_frame_end, w_overflow, w_frame_start}),
    .o_event_dst ({o_frame_end, o_overflow_event, o_frame_start})
  );

  // Capture status of the selected path, and permission to change a mode: no sequence is running,
  // the writer is idle and every word was read.
  assign o_active = i_capture_en & (i_pclk_mode ? w_gate_frame_active : w_cont_active_sync);
  assign o_mode_change_safe = w_drained & ~i_flush_req & (reg_seq == LPARA_SEQ_IDLE[2:0]) & ~w_mode_differs;

endmodule
