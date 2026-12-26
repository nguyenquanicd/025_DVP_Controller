// f_dma_req.sv - formal harness for m_dvp_dma_req (t_dvp_control_formal: dma_request_state).
// AI-generated candidate (R-117). Properties: HDS REQ-IF-004 and DEC-035: the request holds until ACK, a flush or a watermark of 0 or above the
// depth; one request is one batch of exactly WM reads, counted from the request; the next request comes when the batch is closed and the
// occupancy reaches the watermark, and no other occupancy condition can block it.
// Assumptions: the occupancy never exceeds the FIFO depth; the watermark is stable from the start of a batch until its last read (it is a static setting, HDS REQ-IF-004)
// unless it ends the batch with 0 or a value above the depth.
module f_dma_req (
  input wire        clk,
  input wire        rst_n,
  input wire [6:0]  occ,
  input wire [5:0]  wm,
  input wire        ack,
  input wire        data_rd,
  input wire        flush
);
  localparam [31:0] DEPTH = 32'd8;
  wire req, rdy;
  // registers of the design, connected by name in f_dma_req.sby after flattening (Yosys has no hierarchical references)
  wire       f_open;
  wire [5:0] f_left;
  m_dvp_dma_req #(.PARA_FIFO_DEPTH(DEPTH)) dut (
    .i_clk_apb (clk), .i_rst_n_apb (rst_n), .i_occupancy (occ), .i_watermark (wm), .i_dma_ack (ack),
    .i_data_rd (data_rd), .i_flush_req (flush), .o_dma_req (req), .o_data_rdy (rdy));

  wire stop  = flush || (wm == 6'd0) || (wm > 6'd8);
  wire start = !stop && (occ >= {1'b0, wm});

  // the data-ready level is the watermark condition alone, whatever the batch does
  always @(posedge clk) assert (rdy == start);

  // harness view of the batch: open from the request until exactly WM reads; cnt = reads since the request rose
  reg       served = 1'b0;            // acknowledged, not closed
  reg [5:0] cnt = 6'd0;
  wire      full   = (cnt >= wm);
  wire      active = req || (served && !full);

  reg past_valid = 1'b0;
  always @(posedge clk) past_valid <= 1'b1;
  initial assume (!rst_n);
  always @(posedge clk) begin
    if (past_valid && $past(rst_n)) assume (rst_n);
    assume (occ <= 7'd8);
    if (past_valid && rst_n && $past(rst_n) && ($past(active) || $past(start)) && !$past(stop) && !stop) assume (wm == $past(wm));
  end

  always @(posedge clk) begin
    if (!rst_n || stop) begin served <= 1'b0; cnt <= 6'd0; end
    else if (active) begin
      if (req && ack) served <= 1'b1;
      if (data_rd && !full) cnt <= cnt + 6'd1;
    end else begin served <= 1'b0; cnt <= 6'd0; end
  end

  always @(posedge clk) if (past_valid && rst_n && $past(rst_n)) begin
    if ($past(req) && !$past(ack) && !$past(stop)) assert (req);                   // the request holds until ACK
    if (req && !$past(req)) assert ($past(start) && !$past(active));               // it rises only for a full batch and never inside an open batch
    if ($past(start) && !$past(active)) assert (req);                              // nothing else can hold it back (the old hang)
    if ($past(req) && ($past(ack) || $past(stop))) assert (!req);
  end
  // these two tie the state of the design to the harness, so the induction converges
  always @(posedge clk) if (past_valid && rst_n) begin
    assert (cnt <= 6'd8);
    if (!stop) assert (f_open == (active && !full));
    if (!stop && active && !full) assert (f_left == wm - cnt);
  end

  always @(posedge clk) if (past_valid && rst_n && $past(rst_n)) begin
    cover (req && ack);
    cover (req && !$past(req) && $past(req, 6) && wm == 6'd2);                     // a second batch
    cover (req && !$past(req) && $past(req, 6) && $past(occ) == 7'd8 && $past(occ, 4) == 7'd8 && wm == 6'd2);   // re-arm with a FIFO that stays full
    cover ($past(req) && !req && $past(flush));
    cover (full && req && !ack);                                                   // all reads before the acknowledge
  end
endmodule
