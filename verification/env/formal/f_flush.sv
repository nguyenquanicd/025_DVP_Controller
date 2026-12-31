// f_flush.sv - formal harness for the flush handshake of m_dvp_buffer fed by the real m_dvp_capture (t_dvp_control_formal: flush_state).
// AI-generated candidate (R-117). Properties come from HDS REQ-FUNC-010 and ERR-007: after a flush completes the selected FIFO is empty and
// stays empty until capture is enabled again, and a pending flush shows an empty and full FIFO to the APB side.
// Single-clock abstraction (clk_dvp = clk_apb), FIFO depth 8. The CSR/service contract that surrounds the buffer is modelled as assumptions:
//   - a flush request rises only while capture is disabled and no flush is pending, is held until the hardware done pulse and may then
//     stay high for any time (a software write can keep the CSR bit set): the buffer must keep issuing done until the request falls;
//   - capture is enabled only when no flush is pending; the mode changes only while capture is disabled, no flush is pending and
//     o_mode_change_safe was 1;
//   - gated mode: HREF pulses are at least four cycles apart and VSYNC changes only after three stable cycles (sensor contract);
//   - one reset at the start, no later reset.
// The sensor pins are free. No internal signal of the DUT is forced; four registers are read for the clock-switch and Gray-pointer checks.
module f_flush (
  input wire        clk,
  input wire        rst_n,
  input wire [7:0]  dvp_data,
  input wire        dvp_vsync,
  input wire        dvp_href,
  input wire        cap,
  input wire        mode,
  input wire        pack,
  input wire        pad,
  input wire        drop,
  input wire [5:0]  wm,
  input wire        req,
  input wire        rd_en
);
  wire        go, wr_en, valid_toggle, cont_active, cont_start, quiescent;
  wire [7:0]  wr_data, gated_data;
  wire [31:0] rd_data;
  wire        empty, full, active, ovf, mode_safe, frame_start, done;
  wire [6:0]  occ;
  wire        busy = req;
  // registers of the buffer, connected by name in f_flush.sby after flattening (Yosys has no hierarchical references)
  wire        f_rst_n, f_mode, f_pack;
  wire [3:0]  f_rgray, f_wbin, f_rbin;
  wire        f_wend, f_wrst_n, f_wstart, f_wlost, f_wpix;
  wire        fr_end, fr_lost, fr_empty, fr_done, stopped;

  m_dvp_capture #(.PARA_DATA_W(32'd8), .PARA_SAMPLE_EDGE(32'd0), .PARA_VSYNC_ACTIVE(32'd1), .PARA_HREF_ACTIVE(32'd1)) u_cap (
    .i_clk_dvp (clk), .i_rst_n_dvp (rst_n), .i_rst_n_gated (rst_n),
    .i_dvp_data (dvp_data), .i_dvp_vsync (dvp_vsync), .i_dvp_href (dvp_href),
    .i_capture_en (go), .i_pclk_mode (mode),
    .o_afifo_wr_en (wr_en), .o_afifo_wr_data (wr_data), .o_gated_data (gated_data), .o_valid_toggle (valid_toggle),
    .o_cont_frame_active (cont_active), .o_cont_frame_start (cont_start), .o_capture_quiescent (quiescent));

  m_dvp_buffer #(.PARA_FIFO_DEPTH(32'd8), .PARA_DATA_W(32'd8), .PARA_AFIFO_CELL_TYPE(32'd2), .PARA_VSYNC_ACTIVE(32'd1)) u_buf (
    .i_clk_apb (clk), .i_rst_n_apb (rst_n), .i_clk_dvp (clk), .i_scan_mode (1'b0),
    .i_capture_en (cap), .i_pclk_mode (mode), .i_pack_en (pack), .i_pad_en (pad), .i_drop_en (drop), .i_wmark (wm), .o_capture_go (go),
    .i_cont_frame_active (cont_active), .i_cont_frame_start (cont_start), .i_cont_wr_en (wr_en), .i_cont_wr_data (wr_data),
    .i_capture_quiescent (quiescent), .i_dvp_vsync (dvp_vsync), .i_pixel_toggle (valid_toggle), .i_gated_data (gated_data),
    .i_flush_req (req), .i_rd_en (rd_en), .o_rd_data (rd_data), .o_empty (empty), .o_full (full), .o_occupancy (occ), .o_active (active),
    .o_overflow_event (ovf), .o_mode_change_safe (mode_safe), .o_frame_start (frame_start), .o_flush_done (done),
    .o_frame_end (fr_end), .o_frame_lost (fr_lost), .o_frame_empty (fr_empty), .o_frame_done (fr_done), .o_stopped (stopped));

  reg past_valid = 1'b0;
  always @(posedge clk) past_valid <= 1'b1;

  // ---- assumptions
  initial assume (!rst_n);
  reg [2:0] hr_hist = 3'd0;      // HREF of the three previous cycles
  reg [2:0] vs_hist = 3'd0;      // VSYNC stable-cycle history (1 = changed in that cycle)
  always @(posedge clk) begin
    hr_hist <= {hr_hist[1:0], dvp_href};
    vs_hist <= {vs_hist[1:0], past_valid && (dvp_vsync != $past(dvp_vsync))};
  end
  always @(posedge clk) begin
    if (past_valid && $past(rst_n)) assume (rst_n);
    if (!rst_n) begin assume (!cap); assume (!req); assume (!mode); assume (!pack); assume (!pad); assume (!drop); end
    if (past_valid && rst_n && !$past(rst_n)) begin assume (!cap); assume (!req); assume (!mode); assume (!pack); assume (!pad); assume (!drop); end   // the CSR resets to zero and changes only by an APB write
    if (past_valid && rst_n && $past(rst_n)) begin
      if (req && !$past(req)) begin assume (!$past(cap) && !cap); assume (!$past(busy)); end        // request only with capture off and no flush pending
      if ($past(req) && !$past(done)) assume (req);                                                  // held until the hardware done pulse
      if (cap && !$past(cap)) begin assume (!$past(req)); assume (!$past(busy)); end                 // capture enable is masked while a flush is pending
      if ({mode, pack, pad, drop} != $past({mode, pack, pad, drop})) begin                                                                 // mode change guard (REQ-FUNC-004)
        assume (!$past(cap) && !cap); assume (!$past(req) && !req); assume ($past(mode_safe)); assume (!$past(busy));
      end
      if (rst_n && !(!$past(cap) && !cap && $past(mode_safe))) assume (wm == $past(wm));                 // static setting: changed with the modes only
      assume (!rd_en || !empty);                                                                     // the endpoint pops only an available word
      if (mode) begin                                                                                // gated-sensor contract
        if (dvp_href) assume (!hr_hist[0] && !hr_hist[1] && !hr_hist[2]);
        if (dvp_vsync != $past(dvp_vsync)) assume (!vs_hist[0] && !vs_hist[1] && !vs_hist[2]);
      end
    end
  end

  // ---- properties
  reg flushed = 1'b0;            // a flush has completed and capture has not been enabled again
  always @(posedge clk) begin
    if (!rst_n || cap) flushed <= 1'b0;
    else if (past_valid && $past(busy) && !busy) flushed <= 1'b1;
  end

  always @(posedge clk) if (past_valid && rst_n && $past(rst_n)) begin
    // a pending flush presents an empty, full, zero-occupancy FIFO and blocks reads (ERR-007)
    if (busy) begin assert (empty); assert (full); end
    // when the flush completes the selected FIFO is empty (a_flush_empty_at_done)
    if ($past(busy) && !busy) begin assert (empty); assert (!full); assert (occ == 7'd0); end
    // and it stays empty while capture stays disabled: no sample in flight survives the reset (a_flush_no_stale_sample)
    if (flushed && !cap) begin assert (empty); assert (occ == 7'd0); end
    // the hardware done pulse only occurs while a request is pending and capture is disabled
    if (done) begin assert (req); assert (!cap); end
  end

  // the read pointer never changes more than one Gray bit per cycle, also during a flush, and the occupancy stays inside the FIFO
  reg [3:0] rgray_q = 4'd0;
  always @(posedge clk) rgray_q <= f_rgray;
  wire [3:0] rgray_diff = f_rgray ^ rgray_q;
  always @(posedge clk) if (past_valid && rst_n && $past(rst_n) && f_rst_n && $past(f_rst_n)) begin
    assert ((rgray_diff & (rgray_diff - 4'd1)) == 4'd0);
    assert (occ <= (pack && f_pack ? 7'd2 : 7'd8));
  end
  // the active clock mode changes only while the FIFO is in reset (DEC-040)
  always @(posedge clk) if (past_valid && rst_n && $past(rst_n)) begin
    if (f_mode != $past(f_mode)) assert (!f_rst_n && !$past(f_rst_n));
    if (go) assert (f_rst_n && f_mode == $past(mode) && f_pack == $past(pack));
  end

  // ---- frame results (REQ-IF-009): wide counts of stored and removed pixels, taken from the pointers only
  reg [7:0] wcnt = 8'd0, rcnt = 8'd0, w_target = 8'd0, r_target = 8'd0;
  reg [3:0] wbin_q = 4'd0, rbin_q = 4'd0;
  reg [1:0] w_ends = 2'd0;                      // frame ends launched by the writer and not yet delivered
  reg       r_single = 1'b0;                    // the delivered end stands for exactly one frame; closer ends may merge (HDS 6.4)
  reg       done_due = 1'b0;                    // a frame end was delivered and its done event is outstanding
  reg [2:0] late = 3'd0;                        // cycles since every pixel of that frame was removed and no newer one is visible
  wire [3:0] wdiff = f_wbin - wbin_q;
  wire [3:0] rdiff = f_rbin - rbin_q;
  wire [7:0] wnow = wcnt + {4'd0, wdiff};
  wire [7:0] rnow = rcnt + {4'd0, rdiff};
  // The first pixel of the next frame can be stored in the cycle of its frame start, before the end of the old frame is launched. With packing the old
  // frame is filled to a whole word, so such a pixel is the only possible remainder; the assertion on f_wend below checks this.
  wire [7:0] wframe = f_pack ? {wnow[7:2], 2'b00} : wnow;
  always @(posedge clk) begin
    if (!f_rst_n) begin
      wcnt <= 8'd0; rcnt <= 8'd0; w_target <= 8'd0; r_target <= 8'd0; wbin_q <= 4'd0; rbin_q <= 4'd0; done_due <= 1'b0; late <= 3'd0; w_ends <= 2'd0; r_single <= 1'b0;
    end else begin
      wcnt <= wnow; rcnt <= rnow; wbin_q <= f_wbin; rbin_q <= f_rbin;
      w_target <= ({8{f_wend}} & wframe) | ({8{~f_wend}} & w_target);   // no if: the proc pass drops the driver of a bare late-connected wire
      if (fr_end) begin r_target <= w_target; r_single <= (w_ends == 2'd1) && !f_wend; end
      w_ends <= (fr_end ? 2'd0 : w_ends) + ((f_wend && (fr_end || w_ends != 2'd3)) ? 2'd1 : 2'd0);
      done_due <= fr_end || (done_due && !fr_done);
      late <= (done_due && !fr_done && !fr_end && rnow == wnow) ? late + 3'd1 : 3'd0;
    end
  end
  always @(posedge clk) if (past_valid && rst_n && $past(rst_n) && f_rst_n && $past(f_rst_n)) begin
    if (fr_done) begin assert (done_due); if (r_single) assert (rnow >= r_target); end       // never early: every pixel and padding zero of the frame was removed
    if (f_wend && f_pack) assert (wnow[1:0] <= 2'd1);                          // a frame end is word aligned, except for that one pixel
    assert (late < 3'd2);                                                       // never missing: it follows the last read at once
    if (stopped) begin assert (!cap); assert (empty); end
  end
  // the result flags of a delivered end belong to the frame that ended: reference from the pixel stream at the writer input
  reg m_open = 1'b0, m_bad = 1'b0, m_any = 1'b0, e_bad = 1'b0, e_none = 1'b0;
  reg [1:0] ends = 2'd0;                        // ends closed at the writer and not yet delivered
  wire m_close = m_open && (f_wstart || w_stop);
  wire w_stop = f_mode ? 1'b0 : quiescent;
  always @(posedge clk) begin
    if (!f_wrst_n) begin m_open <= 1'b0; m_bad <= 1'b0; m_any <= 1'b0; ends <= 2'd0; end
    else if (!f_mode) begin
      m_open <= f_wstart || (m_open && !w_stop);
      m_bad  <= !f_wstart && (m_bad || f_wlost);
      m_any  <= !f_wstart && (m_any || f_wpix);
      if (m_close) begin e_bad <= m_bad || f_wlost; e_none <= !(m_any || f_wpix); end
      ends <= (m_close && ends != 2'd3) ? ends + 2'd1 : (fr_end && ends != 2'd3) ? 2'd0 : ends;
    end
  end
  always @(posedge clk) if (past_valid && rst_n && f_wrst_n && !f_mode && fr_end && ends == 2'd1 && !m_close) begin
    assert (fr_lost == e_bad); assert (fr_empty == e_none);
  end
  always @(posedge clk) if (past_valid && rst_n && $past(rst_n)) begin
    cover (fr_done && !req && had_word && !mode);
    cover (fr_done && !req && had_word && mode);
    cover (fr_end && fr_lost);
    cover (fr_end && fr_empty);
    cover (stopped && !req);
    cover (fr_done && pack && pad && had_word && !req);
  end
  reg had_word = 1'b0;
  always @(posedge clk) had_word <= rst_n && !fr_done && (had_word || rd_en);

  // non-vacuity (cg_formal_flush_cover): a flush completes in each mode after the FIFO held data, and a sample was in flight at the request
  reg had_data = 1'b0;
  always @(posedge clk) begin
    if (!rst_n || (past_valid && $past(busy) && !busy)) had_data <= 1'b0;
    else if (!empty) had_data <= 1'b1;
  end
  always @(posedge clk) if (past_valid && rst_n && $past(rst_n)) begin
    cover ($past(busy) && !busy && had_data && !mode);
    cover ($past(busy) && !busy && had_data && mode);
    cover (req && !$past(req) && (wr_en || $past(wr_en)) && !mode);
    cover (flushed && !cap && cap == 1'b0 && $past(flushed) && !mode);
    cover ($past(busy) && !busy && had_data && !mode && pack);
    cover ($past(busy) && !busy && had_data && mode && pack);
    cover (done && $past(full) && pad);
    cover (ovf);
  end
endmodule
