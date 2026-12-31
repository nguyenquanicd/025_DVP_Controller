/*
 * Project      : DVP_Controller
 * Author       : Nguyen Quan and Codex (user)
 * AI Flow      : VLSIT RTL Generator AI Automation Flow
 * AI Flow Page : https://github.com/nguyenquanicd/VLSIT_RTL_Generator_AI_Model
 * Date         : 2026-11-22
 * Description  : Integrates APB decode, generated CSR, FIFO_DATA timeout, the shared pixel FIFO,
 *                DMA request and interrupt. Implements REQ-IF-001..007, DEC-028, DEC-031..032 and
 *                DEC-041.
 */
`timescale 1ns/1ps

module m_dvp_apb_service #(
  // Parameter Description: number of pixels in the shared FIFO.
  // Parameter values: 8, 16, 32 or 64; default is 32.
  // Parameter unit: count
  parameter logic [31:0] PARA_FIFO_DEPTH = 32'd32,
  // Parameter Description: sample width used by the capture and FIFO paths.
  // Parameter values: 8, 10, or 12; default is 8.
  // Parameter unit: bit
  parameter logic [31:0] PARA_DATA_W = 32'd8,
  // Parameter Description: active logic level of the sensor VSYNC pulse.
  // Parameter values: 0 (active-low) or 1 (active-high); default is 1.
  // Parameter unit: none
  parameter logic [31:0] PARA_VSYNC_ACTIVE = 32'd1,
  // Parameter Description: AFIFO synchronizer cell selection.
  // Parameter values: 0 to 4; default is 2.
  // Parameter unit: none
  parameter logic [31:0] PARA_AFIFO_CELL_TYPE = 32'd2,
  // Parameter Description: byte address of the read-only FIFO_DATA endpoint.
  // Parameter values: aligned 16-bit address outside CSR space; default is 16'h0100.
  // Parameter unit: byte
  parameter logic [31:0] PARA_FIFO_DATA_ADDR = 32'h0000_0100,
  localparam logic [31:0] LPARA_VERSION_MAJOR = 32'd1,
  localparam logic [31:0] LPARA_VERSION_MINOR = 32'd2,
  localparam logic [31:0] LPARA_CSR_CTRL_ADDR = 32'h0000_0004,
  localparam logic [31:0] LPARA_IRQ_W = 32'd7,
  localparam logic [31:0] LPARA_BUS_W = 32'd32
) (
  // APB clock and local reset
  input  wire                    i_clk_apb,
  input  wire                    i_rst_n_apb,

  // Sensor clock and static scan mode
  input  wire                    i_clk_dvp,
  input  wire                    i_scan_mode,

  // Sensor and capture-path status/data
  input  wire                    i_dvp_vsync,
  input  wire                    i_afifo_wr_en,
  input  wire  [PARA_DATA_W-1:0] i_afifo_wr_data,
  input  wire                    i_pixel_toggle,
  input  wire  [PARA_DATA_W-1:0] i_gated_data,
  input  wire                    i_cont_frame_active,
  input  wire                    i_cont_frame_start,
  input  wire                    i_capture_quiescent,

  // APB4 and DMA handshake
  input  wire  [15:0]            i_paddr,
  input  wire                    i_psel,
  input  wire                    i_penable,
  input  wire                    i_pwrite,
  input  wire  [31:0]            i_pwdata,
  input  wire  [3:0]             i_pstrb,
  input  wire  [2:0]             i_pprot,
  input  wire                    i_dma_ack,
  output logic                   o_pready,
  output logic [31:0]            o_prdata,
  output logic                   o_pslverr,

  // Interrupt request, active high and level, in CLK-APB
  output logic                   o_int_dvp,

  // Capture controls and DMA request
  output logic                   o_capture_en,
  output logic                   o_pclk_mode,
  output logic                   o_dma_req
);

  // APB routing, CSR, FIFO endpoint and buffer interconnects.
  logic w_csr_sel;
  logic w_fifo_sel;
  logic w_fifo_aligned;
  logic w_csr_pready;
  logic w_csr_pslverr;
  logic [31:0] w_csr_prdata;
  logic w_fifo_pready;
  logic w_fifo_pslverr;
  logic [31:0] w_fifo_prdata;
  logic w_data_rd;
  logic w_capture_en;
  logic w_pack_en;
  logic w_pad_en;
  logic w_drop_en;
  logic w_flush_req;
  logic w_flush_done;
  logic w_frame_start;
  logic w_frame_end;
  logic w_frame_lost;
  logic w_frame_empty;
  logic w_frame_done;
  logic w_frame_err;
  logic w_stopped;
  logic w_data_rdy;
  logic [LPARA_IRQ_W-1:0] w_irq_sts;
  logic [LPARA_IRQ_W-1:0] w_irq_en;
  logic [3:0] reg_lost_hist;
  logic reg_no_data;
  logic [3:0] reg_end_count;
  logic reg_int_dvp;
  logic [15:0] reg_frame_count;
  logic [31:0] w_fifo_data;
  logic w_fifo_empty;
  logic w_fifo_full;
  logic [6:0] w_fifo_occupancy;
  logic w_capture_active;
  logic w_overflow_event;
  logic w_mode_change_safe;
  logic [5:0] w_wmark_level;
  logic [15:0] w_timeout_cycles;
  logic w_csr_ctrl_wr;
  logic w_mask_mode_wr;
  logic w_mask_capture_wr;
  logic w_mask_flush_wr;
  logic [31:0] w_csr_pwdata;
  logic w_protect_en;
  logic w_slverr_en;

  // Decode every non-FIFO address to CSR; reserve the FIFO_DATA word for the custom endpoint.
  m_dvp_apb_decode #(
    .PARA_FIFO_DATA_ADDR (PARA_FIFO_DATA_ADDR)
  ) u_apb_decode (
    .i_psel         (i_psel),
    .i_paddr        (i_paddr),
    .o_csr_sel      (w_csr_sel),
    .o_fifo_sel     (w_fifo_sel),
    .o_fifo_aligned (w_fifo_aligned)
  );

  // Identify a dvp_ctrl write in the APB setup phase.
  assign w_csr_ctrl_wr = w_csr_sel & ~i_penable & i_pwrite &
                         (i_paddr == LPARA_CSR_CTRL_ADDR[15:0]) & i_pstrb[0];
  // Block a capture start with or during a flush; a write that stops capture takes effect.
  assign w_mask_capture_wr = w_csr_ctrl_wr & ~w_capture_en & (w_flush_req | i_pwdata[2]);
  // Ignore flush requests while capture is active or another flush is pending.
  assign w_mask_flush_wr = w_csr_ctrl_wr & (w_capture_en | i_pwdata[0] | w_flush_req);
  // Preserve the use-case modes while capture, flush, FIFO or source safety blocks the update.
  assign w_mask_mode_wr = w_csr_ctrl_wr &
                          (w_capture_en | i_pwdata[0] | ~w_mode_change_safe | w_flush_req | i_pwdata[2]);
  // Build the write payload presented to the generated CSR block; a blocked field keeps its value.
  assign w_csr_pwdata[31:6] = i_pwdata[31:6];
  assign w_csr_pwdata[5:3] = w_mask_mode_wr ? {w_drop_en, w_pad_en, w_pack_en} : i_pwdata[5:3];
  assign w_csr_pwdata[2] = w_mask_flush_wr ? w_flush_req : i_pwdata[2];
  assign w_csr_pwdata[1] = w_mask_mode_wr ? o_pclk_mode : i_pwdata[1];
  assign w_csr_pwdata[0] = w_mask_capture_wr ? w_capture_en : i_pwdata[0];

  // Combined registered level interrupt: every status bit with its enable.
  always_ff @(posedge i_clk_apb, negedge i_rst_n_apb) begin : p_ff_int
    if (!i_rst_n_apb)
      reg_int_dvp <= 1'b0;
    else
      reg_int_dvp <= |(w_irq_sts & w_irq_en);
  end

  // Interrupt output without a glitch.
  assign o_int_dvp = reg_int_dvp;

  // The data-ready level has no sticky bit; it reaches the interrupt directly.
  assign w_irq_sts[LPARA_IRQ_W-1] = w_data_rdy;

  // A frame is damaged when it lost pixels or had none.
  assign w_frame_err = w_frame_end & (w_frame_lost | w_frame_empty);

  // Results of the last four ended frames, newest in bit 0, and the count of ended frames.
  always_ff @(posedge i_clk_apb, negedge i_rst_n_apb) begin : p_ff_frame_sts
    if (!i_rst_n_apb) begin
      reg_lost_hist <= '0;
      reg_no_data   <= 1'b0;
      reg_end_count <= '0;
    end else if (w_frame_end) begin
      reg_lost_hist <= {reg_lost_hist[2:0], w_frame_lost};
      reg_no_data   <= w_frame_empty;
      reg_end_count <= reg_end_count + 4'd1;
    end
  end

  // Count accepted frame-start events in the APB domain; natural overflow is modulo 2^16.
  always_ff @(posedge i_clk_apb, negedge i_rst_n_apb) begin : p_ff_frame_count
    if (!i_rst_n_apb)
      reg_frame_count <= '0;
    else if (w_frame_start)
      reg_frame_count <= reg_frame_count + 16'd1;
  end

  // Tie CSR access protection off and enable the generated alignment/strobe error behavior.
  m_vlsit_tie #(
    .PARA_TIE_WIDTH (32'd1),
    .PARA_TIE_VALUE (32'd0)
  ) u_tie_protect (
    .o_tie (w_protect_en)
  );

  m_vlsit_tie #(
    .PARA_TIE_WIDTH (32'd1),
    .PARA_TIE_VALUE (32'd1)
  ) u_tie_slverr (
    .o_tie (w_slverr_en)
  );

  // Generated CSR block from the approved workbook; its RTL remains untouched.
  m_vlsit_csr_dvp #(
    .PARA_ASYNCHRONOUS (32'd0)
  ) u_csr (
    .i_clk_apb                      (i_clk_apb),
    .i_rst_n_apb                    (i_rst_n_apb),
    .i_clk_reg                      (i_clk_apb),
    .i_rst_n_reg                    (i_rst_n_apb),
    .i_apb_psel                     (w_csr_sel),
    .i_apb_penable                  (i_penable),
    .i_apb_pwrite                   (i_pwrite),
    .i_apb_paddr                    (i_paddr),
    .i_apb_pwdata                   (w_csr_pwdata),
    .i_apb_pstrb                    (i_pstrb),
    .i_apb_pprot                    (i_pprot),
    .o_apb_pready                   (w_csr_pready),
    .o_apb_pslverr                  (w_csr_pslverr),
    .o_apb_prdata                   (w_csr_prdata),
    .i_protect_en                   (w_protect_en),
    .i_slverr_en                    (w_slverr_en),
    .i_dvp_version_major            (LPARA_VERSION_MAJOR[15:0]),
    .i_dvp_version_minor            (LPARA_VERSION_MINOR[15:0]),
    .o_dvp_ctrl_drop_en             (w_drop_en),
    .o_dvp_ctrl_pad_en              (w_pad_en),
    .o_dvp_ctrl_pack_en             (w_pack_en),
    .o_dvp_ctrl_pclk_mode           (o_pclk_mode),
    .o_dvp_ctrl_capture_en          (w_capture_en),
    .o_dvp_ctrl_fifo_flush          (w_flush_req),
    .i_hw_wdata_dvp_ctrl_fifo_flush (1'b0),
    .i_hw_we_dvp_ctrl_fifo_flush    (w_flush_done),
    .o_dvp_wmark_level              (w_wmark_level),
    .o_dvp_timeout_cycles           (w_timeout_cycles),
    .i_dvp_fifo_sts_data_rdy        (w_data_rdy),
    .o_dvp_fifo_sts_stop            (w_irq_sts[5]),
    .i_hw_wdata_dvp_fifo_sts_stop   (w_stopped),
    .i_hw_we_dvp_fifo_sts_stop      (w_stopped),
    .o_dvp_fifo_sts_rd_err          (w_irq_sts[4]),
    .i_hw_wdata_dvp_fifo_sts_rd_err (w_fifo_pslverr),
    .i_hw_we_dvp_fifo_sts_rd_err    (w_fifo_pslverr),
    .o_dvp_fifo_sts_err             (w_irq_sts[3]),
    .i_hw_wdata_dvp_fifo_sts_err    (w_frame_err),
    .i_hw_we_dvp_fifo_sts_err       (w_frame_err),
    .o_dvp_fifo_sts_done            (w_irq_sts[2]),
    .i_hw_wdata_dvp_fifo_sts_done   (w_frame_done),
    .i_hw_we_dvp_fifo_sts_done      (w_frame_done),
    .o_dvp_fifo_sts_sof             (w_irq_sts[1]),
    .i_hw_wdata_dvp_fifo_sts_sof    (w_frame_start),
    .i_hw_we_dvp_fifo_sts_sof       (w_frame_start),
    .o_dvp_fifo_sts_ovf             (w_irq_sts[0]),
    .i_hw_wdata_dvp_fifo_sts_ovf    (w_overflow_event),
    .i_hw_we_dvp_fifo_sts_ovf       (w_overflow_event),
    .i_dvp_fifo_sts_full            (w_fifo_full),
    .i_dvp_fifo_sts_empty           (w_fifo_empty),
    .i_dvp_fifo_sts_active          (w_capture_active),
    .i_dvp_fifo_level_count         (w_fifo_occupancy),
    .i_dvp_frame_count_count        (reg_frame_count),
    .o_dvp_irq_en_data_rdy          (w_irq_en[6]),
    .o_dvp_irq_en_stop              (w_irq_en[5]),
    .o_dvp_irq_en_rd_err            (w_irq_en[4]),
    .o_dvp_irq_en_err               (w_irq_en[3]),
    .o_dvp_irq_en_done              (w_irq_en[2]),
    .o_dvp_irq_en_sof               (w_irq_en[1]),
    .o_dvp_irq_en_ovf               (w_irq_en[0]),
    .i_dvp_frame_sts_end_count      (reg_end_count),
    .i_dvp_frame_sts_no_data        (reg_no_data),
    .i_dvp_frame_sts_lost_hist      (reg_lost_hist)
  );

  // FIFO_DATA waits when empty, times out and pops only on success.
  m_dvp_apb_data #(
    .PARA_DATA_W (LPARA_BUS_W)
  ) u_apb_data (
    .i_clk_apb        (i_clk_apb),
    .i_rst_n_apb      (i_rst_n_apb),
    .i_psel           (w_fifo_sel),
    .i_penable        (i_penable),
    .i_pwrite         (i_pwrite),
    .i_fifo_aligned   (w_fifo_aligned),
    .i_timeout_cycles (w_timeout_cycles),
    .i_fifo_data      (w_fifo_data),
    .i_fifo_empty     (w_fifo_empty),
    .o_fifo_rd_en     (w_data_rd),
    .o_pready         (w_fifo_pready),
    .o_prdata         (w_fifo_prdata),
    .o_pslverr        (w_fifo_pslverr)
  );

  // Shared pixel FIFO of both clock modes with its status and flush.
  m_dvp_buffer #(
    .PARA_FIFO_DEPTH      (PARA_FIFO_DEPTH),
    .PARA_DATA_W          (PARA_DATA_W),
    .PARA_AFIFO_CELL_TYPE (PARA_AFIFO_CELL_TYPE),
    .PARA_VSYNC_ACTIVE    (PARA_VSYNC_ACTIVE)
  ) u_dvp_buf (
    .i_clk_apb           (i_clk_apb),
    .i_rst_n_apb         (i_rst_n_apb),
    .i_clk_dvp           (i_clk_dvp),
    .i_capture_en        (w_capture_en),
    .i_pclk_mode         (o_pclk_mode),
    .i_scan_mode         (i_scan_mode),
    .i_pack_en           (w_pack_en),
    .i_pad_en            (w_pad_en),
    .i_drop_en           (w_drop_en),
    .i_wmark             (w_wmark_level),
    .o_capture_go        (o_capture_en),
    .i_cont_frame_active (i_cont_frame_active),
    .i_cont_frame_start  (i_cont_frame_start),
    .i_cont_wr_en        (i_afifo_wr_en),
    .i_cont_wr_data      (i_afifo_wr_data),
    .i_capture_quiescent (i_capture_quiescent),
    .i_dvp_vsync         (i_dvp_vsync),
    .i_pixel_toggle      (i_pixel_toggle),
    .i_gated_data        (i_gated_data),
    .i_flush_req         (w_flush_req),
    .i_rd_en             (w_data_rd),
    .o_rd_data           (w_fifo_data),
    .o_empty             (w_fifo_empty),
    .o_full              (w_fifo_full),
    .o_occupancy         (w_fifo_occupancy),
    .o_active            (w_capture_active),
    .o_overflow_event    (w_overflow_event),
    .o_mode_change_safe  (w_mode_change_safe),
    .o_frame_start       (w_frame_start),
    .o_flush_done        (w_flush_done),
    .o_frame_end         (w_frame_end),
    .o_frame_lost        (w_frame_lost),
    .o_frame_empty       (w_frame_empty),
    .o_frame_done        (w_frame_done),
    .o_stopped           (w_stopped)
  );

  // Request one DMA batch at the configured FIFO occupancy watermark.
  m_dvp_dma_req #(
    .PARA_FIFO_DEPTH (PARA_FIFO_DEPTH)
  ) u_dma_req (
    .i_clk_apb   (i_clk_apb),
    .i_rst_n_apb (i_rst_n_apb),
    .i_occupancy (w_fifo_occupancy),
    .i_watermark (w_wmark_level),
    .i_dma_ack   (i_dma_ack),
    .i_data_rd   (w_data_rd),
    .i_flush_req (w_flush_req),
    .o_dma_req   (o_dma_req),
    .o_data_rdy  (w_data_rdy)
  );

  // Merge the endpoint responses. The FIFO endpoint drives zero outside its own access, so only the
  // held CSR response needs its select.
  assign o_pready = (w_csr_sel & w_csr_pready) | w_fifo_pready;
  assign o_prdata = (w_csr_sel ? w_csr_prdata : 32'd0) | w_fifo_prdata;
  assign o_pslverr = (w_csr_sel & w_csr_pslverr) | w_fifo_pslverr;

endmodule
