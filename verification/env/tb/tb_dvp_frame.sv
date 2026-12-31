// tb_dvp_frame.sv - packing, batch padding, frame drop, interrupt and DMA-streaming tests of m_dvp_controller (public pins only).
// t_dvp_counter_carry is the only test that touches internal state: it preloads two 16-bit counters to reach their upper bits.
// Expected values come from the pixels the sensor BFM was told to send and from HDS REQ-IF-004, REQ-IF-007 and
// REQ-FUNC-011..013. No other internal DUT signal is read or forced.
// DMA contract used by the model: one request = exactly dvp_wmark.level FIFO_DATA reads.
// With pad_en every frame fills whole batches, so the received words are compared frame by frame; a frame that lost pixels must be a
// correct prefix followed by zeros, and the overflow flag must be set exactly when something is missing.
// Plusargs: +TEST=name, +SEED=n, +MODE=0 continuous | 1 gated.
// DV_BASE_RTL builds t_dvp_legacy_rate against the RTL before CSR v1.2, which has no interrupt output (fail-before evidence).
`timescale 1ns/1ps
module tb_dvp_frame;
  parameter int P_W = 8;
  parameter int P_EDGE = 0;
  parameter int P_VS = 1;
  parameter int P_HR = 1;
  parameter int P_DEPTH = 32;
  localparam real T_APB = 10.26;
  localparam int LANES = (P_W == 8) ? 4 : 2;
  localparam int LANE_W = 32 / LANES;
  localparam int CAP_W = P_DEPTH / LANES;                    // FIFO capacity in packed words
  localparam logic [15:0] A_VER = 16'h00, A_CTRL = 16'h04, A_WM = 16'h08, A_TO = 16'h0C, A_STS = 16'h10, A_LVL = 16'h14, A_FC = 16'h18, A_IEN = 16'h1C, A_FST = 16'h20, A_DATA = 16'h100;
  localparam logic [31:0] C_EN = 32'h1, C_GATED = 32'h2, C_FLUSH = 32'h4, C_PACK = 32'h8, C_PAD = 32'h10, C_DROP = 32'h20;
  localparam logic [31:0] S_OVF = 32'h8, S_SOF = 32'h10, S_DONE = 32'h20, S_ERR = 32'h40, S_RDE = 32'h80, S_STOP = 32'h100, S_RDY = 32'h200, S_ALL = 32'h3F8;

  logic clk = 1'b0, rst_n = 1'b1;
  always #(T_APB / 2.0) clk = ~clk;
  logic dvp_clk; logic [P_W-1:0] dvp_data; logic dvp_vsync, dvp_href;
  logic [15:0] paddr; logic psel, penable, pwrite; logic [31:0] pwdata; logic [3:0] pstrb; logic [2:0] pprot;
  logic [2:0] pprot_drv = 3'd0;
  logic pready; logic [31:0] prdata; logic pslverr; logic dma_ack = 1'b0; logic dma_req; logic irq;

  m_dvp_controller #(.PARA_DVP_DATA_W(32'(P_W)), .PARA_DVP_SAMPLE_EDGE(32'(P_EDGE)), .PARA_DVP_VSYNC_ACTIVE(32'(P_VS)),
    .PARA_DVP_HREF_ACTIVE(32'(P_HR)), .PARA_FIFO_DEPTH(32'(P_DEPTH))) u_dut (
    .i_clk_apb(clk), .i_rst_n_sys(rst_n), .i_clk_dvp(dvp_clk), .i_dvp_data(dvp_data), .i_dvp_vsync(dvp_vsync), .i_dvp_href(dvp_href),
    .i_paddr(paddr), .i_psel(psel), .i_penable(penable), .i_pwrite(pwrite), .i_pwdata(pwdata), .i_pstrb(pstrb), .i_pprot(pprot ^ pprot_drv),
`ifdef DV_BASE_RTL
    .o_pready(pready), .o_prdata(prdata), .o_pslverr(pslverr), .i_dma_ack(dma_ack), .o_dma_req(dma_req));
  assign irq = 1'b0;
`else
    .o_pready(pready), .o_prdata(prdata), .o_pslverr(pslverr), .i_dma_ack(dma_ack), .o_dma_req(dma_req), .o_int_dvp(irq), .i_scan_mode(1'b0));
`endif
  dv_dvp_source #(.W(P_W), .EDGE(P_EDGE), .VS_ACT(P_VS), .HR_ACT(P_HR), .T_APB_NS(T_APB)) u_src (
    .o_clk(dvp_clk), .o_data(dvp_data), .o_vsync(dvp_vsync), .o_href(dvp_href));
  dv_apb_requester u_apb (.i_clk(clk), .i_rst_n(rst_n), .o_paddr(paddr), .o_psel(psel), .o_penable(penable), .o_pwrite(pwrite),
    .o_pwdata(pwdata), .o_pstrb(pstrb), .o_pprot(pprot), .i_pready(pready), .i_prdata(prdata), .i_pslverr(pslverr));

  int errors = 0, checks = 0;
  int c_full = 0, c_trunc = 0, c_lost = 0, c_pad = 0, c_partial = 0, c_flush = 0, c_ovf = 0, c_batches = 0, c_wait = 0, c_switch = 0;
  task automatic ok(input bit good, input string what, input longint got, input longint exp);
    checks++;
    if (!good) begin errors++; if (errors < 20) $display("DV_ERROR t=%0t %s: got 0x%0h expected 0x%0h", $time, what, got, exp); end
  endtask
  task automatic eq(input string what, input longint got, input longint exp); ok(got == exp, what, got, exp); endtask

  int unsigned rng = 1;
  function automatic int rnd(input int n);
    rng = rng ^ (rng << 13); rng = rng ^ (rng >> 17); rng = rng ^ (rng << 5); return int'(rng % unsigned'(n));
  endfunction
  task automatic idle(input int n); repeat (n) @(posedge clk); endtask
  // the DMA model and the test share one APB requester: one transfer at a time
  semaphore bus = new(1);
  task automatic w(input logic [15:0] a, input logic [31:0] d, input bit exp_err = 0);
    bit e; bus.get(1); u_apb.write(a, d, e); bus.put(1); eq("APB write response", e, exp_err);
  endtask
  task automatic rd(input logic [15:0] a, output logic [31:0] d, output bit e, output int c);
    bus.get(1); u_apb.read(a, d, e, c); bus.put(1);
  endtask
  task automatic r(input logic [15:0] a, output logic [31:0] d); bit e; int c; rd(a, d, e, c); eq("CSR read response", e, 0); endtask
  task automatic reset_dut();
    rst_n = 1'b0; idle(6); #1 rst_n = 1'b1; idle(12);
  endtask

  // ---- DMA model: collects the words of a session; the words are compared with the sent frames after the session
  int mem_cost = 0; real mem_stall_ns = 0.0; realtime t_stall = 0; int c_stall = 0;   // memory model: cycles per word, long periodic stall
  int wm, lat, stall, ack_last; bit pack; bit dma_on = 0, dma_busy = 0;
  logic [31:0] buf_w [$];
  int f_first [0:255]; int f_len [0:255]; int nf = 0; int skipped = 0;

  task automatic dma_batch();
    logic [31:0] d; bit e; int c;
    c_batches++;
    idle(lat);
    if (!ack_last) begin dma_ack <= 1'b1; @(posedge clk); dma_ack <= 1'b0; end
    for (int i = 0; i < wm; i++) begin
      rd(A_DATA, d, e, c);
      eq("batch read response", e, 0);
      if (c > 1) c_wait++;
      buf_w.push_back(d);
      if (stall > 0 && rnd(4) == 0) idle(rnd(stall));
      idle(mem_cost);
      if (mem_stall_ns > 0 && $realtime >= t_stall) begin #(mem_stall_ns); t_stall = $realtime + 16000.0; c_stall++; end
    end
    if (ack_last) begin dma_ack <= 1'b1; @(posedge clk); dma_ack <= 1'b0; end
  endtask
  initial forever begin
    @(posedge clk);
    if (dma_on && dma_req && rst_n) begin dma_busy = 1; dma_batch(); dma_busy = 0; end
  end
  task automatic dma_settle();
    int q; q = 0;
    while (q < 120) begin @(posedge clk); if (dma_req || dma_busy) q = 0; else q++; end
  endtask

  // pixel i of the received words; bits outside the pixel must be zero
  function automatic int npix(); return buf_w.size() * (pack ? LANES : 1); endfunction
  function automatic logic [P_W-1:0] gotpix(input int i);
    return pack ? P_W'(buf_w[i / LANES] >> ((i % LANES) * LANE_W)) : P_W'(buf_w[i]);
  endfunction
  task automatic check_unused_bits();
    foreach (buf_w[i]) begin
      logic [31:0] x; x = buf_w[i];
      if (pack) for (int l = 0; l < LANES; l++) x[l*LANE_W +: P_W] = '0; else x[P_W-1:0] = '0;
      eq("bits outside the pixels are zero", x, 0);
    end
  endtask
  // Frame-by-frame comparison: unit = pixels per DMA batch (pad_en) or per word (packing only). Every sent frame appears as a prefix of 0 to all of its
  // pixels, filled with zeros up to a whole unit. A pixel of a later frame can equal the next pixel of a cut frame by chance, so the longest match is
  // tried first and shorter cuts at a unit boundary follow. Damaged data still fails: then no choice of cuts explains all received pixels.
  int  cut_len [0:255];          // pixels of each frame found in the received data
  bit  cut_bad [longint];        // {frame, position} pairs already known to lead nowhere
  int  cut_far;                  // furthest explained position, for the error message
  function automatic bit match_from(input int f, input int p, input int unit);
    int n, m, stop; bit z; longint key;
    if (p > cut_far) cut_far = p;
    if (p == npix()) begin for (int i = f; i < nf; i++) cut_len[i] = 0; return 1; end
    if (f >= nf || p > npix()) return 0;
    key = (longint'(f) << 32) | longint'(p);
    if (cut_bad.exists(key)) return 0;
    n = f_len[f]; m = 0;
    while (m < n && p + m < npix() && gotpix(p + m) === u_src.sent_q[f_first[f] + m]) m++;
    stop = ((m + unit - 1) / unit) * unit; z = (p + stop <= npix());
    for (int i = m; i < stop && p + i < npix(); i++) if (gotpix(p + i) != 0) z = 0;
    if (z && match_from(f + 1, p + stop, unit)) begin cut_len[f] = m; return 1; end
    for (int c = ((m - 1) / unit) * unit; m > 0 && c >= 0; c -= unit)
      if (match_from(f + 1, p + c, unit)) begin cut_len[f] = c; return 1; end
    cut_bad[key] = 1;
    return 0;
  endfunction
  task automatic check_frames(input int unit);
    bit good; skipped = 0; cut_far = 0; cut_bad.delete();
    check_unused_bits();
    if (nf > 256) $fatal(1, "check_frames: more than 256 frames");
    good = match_from(0, 0, unit);
    eq("every received pixel belongs to a sent frame", good ? npix() : cut_far, npix());
    if (good) for (int f = 0; f < nf; f++) begin
      if (cut_len[f] == 0) begin skipped++; c_lost++; end
      else begin
        c_pad += (unit - cut_len[f] % unit) % unit;
        if (cut_len[f] < f_len[f]) begin skipped++; c_trunc++; end else c_full++;
        if (cut_len[f] % LANES != 0) c_partial++;
      end
    end else ok(0, "received data does not split into frames", cut_far, npix());
  endtask
  // drop_en = 0: pixels can be missing anywhere, the rest keeps its order; zeros may be inserted at frame boundaries. The nonzero pixels must be a
  // subsequence of the sent ones, and nothing is missing when their numbers are equal (a lost pixel of value zero cannot be told from padding).
  bit zero_sent;
  task automatic check_order();
    int k, sent, got; k = 0; sent = 0; got = 0; zero_sent = 0;
    check_unused_bits();
    foreach (u_src.sent_q[i]) if (u_src.sent_q[i] != 0) sent++; else zero_sent = 1;
    for (int i = 0; i < npix(); i++) if (gotpix(i) != 0) begin
      got++;
      while (k < u_src.sent_q.size() && u_src.sent_q[k] !== gotpix(i)) k++;
      if (k < u_src.sent_q.size()) k++; else ok(0, "pixel out of order", gotpix(i), i);
    end
    skipped = sent - got;
  endtask

  // one frame with a chosen vertical blanking (PCLK cycles in continuous mode)
  task automatic send_vb(input bit gated, input int lines, input int pix, input int hb, input int vb);
    f_first[nf] = u_src.sent_q.size(); f_len[nf] = lines * pix; nf++;
    if (gated) begin
      u_src.set_vsync(1); #(T_APB * 8); u_src.set_vsync(0); #(T_APB * (vb + 8));
      for (int l = 0; l < lines; l++) begin
        u_src.set_href(1); #(T_APB * 4);
        for (int p = 0; p < pix; p++) begin logic [P_W-1:0] v; v = u_src.pixel(l, p, 5, 77 + nf + l); u_src.sent_q.push_back(v); u_src.gated_pixel(v); end
        u_src.set_href(0); #(T_APB * 4 * (hb + 1));
      end
    end else begin
      repeat (4) u_src.cont_cycle('0, 0, 1);
      repeat (vb) u_src.cont_cycle('0, 0, 0);
      for (int l = 0; l < lines; l++) begin
        for (int p = 0; p < pix; p++) begin logic [P_W-1:0] v; v = u_src.pixel(l, p, 5, 77 + nf + l); u_src.sent_q.push_back(v); u_src.cont_cycle(v, 1, 0); end
        repeat (hb) u_src.cont_cycle('0, 0, 0);
      end
      repeat (3) u_src.cont_cycle('0, 0, 0);
    end
  endtask
  // blanking that covers the padding of one batch (HDS REQ-IF-008)
  function automatic int vb_ok(); return wm * LANES + 12; endfunction
  task automatic send(input bit gated, input int lines, input int pix, input int hb);
    send_vb(gated, lines, pix, hb, vb_ok());
  endtask
  task automatic vsync_only(input bit gated);
    if (gated) begin u_src.set_vsync(1); #(T_APB * 8); u_src.set_vsync(0); #(T_APB * 8); end
    else begin repeat (4) u_src.cont_cycle('0, 0, 1); repeat (6) u_src.cont_cycle('0, 0, 0); end
  endtask
  task automatic new_session();
    nf = 0; skipped = 0; buf_w.delete(); u_src.sent_q.delete();
  endtask
  // mode bits in their own write, then capture enable
  function automatic logic [31:0] cbits(input bit gated, input bit pk, input bit pd, input bit dr);
    return (gated ? C_GATED : 0) | (pk ? C_PACK : 0) | (pd ? C_PAD : 0) | (dr ? C_DROP : 0);
  endfunction
  task automatic cfg(input bit gated, input bit pk, input bit pd, input bit dr);
    logic [31:0] c, d;
    c = cbits(gated, pk, pd, dr); w(A_CTRL, c); r(A_CTRL, d); eq("mode bits accepted", d, c); pack = pk;
    // OP-001: a frame is accepted only after the enable crossed into PCLK (two flops), so a slow PCLK needs its own cycles before the first VSYNC
    w(A_CTRL, c | C_EN); idle(30); if (!gated) repeat (4) @(posedge dvp_clk);
  endtask
  task automatic stop(input bit gated, input logic [31:0] c);
    w(A_CTRL, c); if (!gated) repeat (8 + LANES * (wm + 1)) @(posedge dvp_clk); idle(40);
  endtask
  task automatic flush(input logic [31:0] c);
    logic [31:0] d; int n;
    w(A_CTRL, c | C_FLUSH); n = 0; d = C_FLUSH;
    while (d[2] && n < 400) begin r(A_CTRL, d); n++; end
    eq("flush completes", d[2], 0); idle(4); c_flush++;
  endtask

  // ---- random sessions: every combination of the use-case bits, watermark, rates, DMA behaviour and end of capture
  task automatic t_random(input bit gated);
    logic [31:0] d, c; bit fast, pk, pd, dr, ovf; int kind, n, cap; real p;
    for (int s = 0; s < 14; s++) begin
      new_session();
      // no loss is required only where the DMA model is faster than the source: packed words, two free batches in the FIFO
      fast = (s % 3) == 0 && CAP_W >= 4; pk = fast ? 1'b1 : (rnd(4) != 0); pd = fast ? 1'b1 : (rnd(4) != 0); dr = rnd(3) != 0;
      cap = pk ? CAP_W : P_DEPTH; if (cap > 63) cap = 63;
      wm = fast ? 1 + rnd(cap / 2) : 1 + rnd(cap); if (!pd) wm = 1;
      lat = fast ? rnd(3) : rnd(40); stall = fast ? 0 : rnd(60); ack_last = rnd(2);
      p = fast ? 90.0 : (6.0 + rnd(40));
      if (!gated) u_src.start_clk(p); else u_src.stop_clk();
      idle(40); c = cbits(gated, pk, pd, dr);
      w(A_TO, 32'd3000); w(A_WM, wm); w(A_STS, S_ALL);
      cfg(gated, pk, pd, dr); dma_on = 1;
      n = 2 + rnd(4);
      for (int f = 0; f < n; f++) send(gated, 1 + rnd(3), (fast ? 16 : 1) + rnd(45), rnd(4));
      kind = rnd(3);
      if (kind == 0) begin vsync_only(gated); idle(60); end
      if (kind == 2) begin                                   // stop the DMA, flush with data and an open frame, then capture again
        while (dma_busy) @(posedge clk);
        dma_on = 0; @(posedge clk); while (dma_busy) @(posedge clk);
        w(A_CTRL, c); flush(c); eq("request low after a flush", dma_req, 0);
        r(A_LVL, d); eq("level after a flush", d, 0);
        w(A_STS, S_ALL); idle(4);
        new_session(); w(A_CTRL, c | C_EN); idle(30); dma_on = 1;
        send(gated, 2, 1 + rnd(20), 1);
      end
      stop(gated, c); dma_settle(); dma_on = 0;             // capture off closes the last frame
      r(A_LVL, d); eq("FIFO empty at the end", d, 0);
      r(A_STS, d); ovf = d[3]; if (ovf) c_ovf++;
      if (dr) check_frames((pd ? wm : 1) * (pk ? LANES : 1)); else check_order();
      if (dr || !(ovf && zero_sent)) eq("overflow flag exactly when pixels are missing", ovf, skipped != 0);
      if (fast) eq("no loss when the DMA is fast enough", skipped, 0);
      w(A_CTRL, gated ? C_GATED : 0); r(A_CTRL, d); eq("use-case bits released", d, gated ? C_GATED : 0);
    end
  endtask

  // ---- legacy stream: a DMA that meets a level above the watermark after its batch must be asked again (PB-01)
  task automatic t_legacy_rate(input bit gated);
    logic [31:0] d, q; bit e; int c, k, got;
    wm = (P_DEPTH >= 4) ? P_DEPTH / 2 : 1; new_session(); got = 0; k = 0;
    if (!gated) u_src.start_clk(25.0); else u_src.stop_clk();
    idle(40); w(A_TO, 32'd3000); w(A_WM, wm); cfg(gated, 0, 0, 0);
    fork
      send(gated, (wm > 16) ? 12 : 6, 60, 2);                // long enough for more than five batches
      begin : legacy_dma
        int quiet, limit; quiet = 0; limit = 400 + 8 * wm;     // longer than one batch of pixels needs in either mode
        while (quiet < limit) begin
          @(posedge clk); quiet++;
          if (dma_req) begin
            quiet = 0; idle(4);
            dma_ack <= 1'b1; @(posedge clk); dma_ack <= 1'b0;
            for (int i = 0; i < wm; i++) begin
              rd(A_DATA, q, e, c); eq("legacy read response", e, 0); eq("legacy read never waits", c, 1); got++;
              while (k < u_src.sent_q.size() && 32'(u_src.sent_q[k]) != q) k++;
              ok(k < u_src.sent_q.size(), "legacy sample in order", q, 0); k++;
              idle(6);
            end
          end
        end
      end
    join
    r(A_LVL, d); ok(d < wm, "no full batch is left without a request", d, wm);
    ok(got > 5 * wm, "the stream kept running", got, 5 * wm);
    $display("DV_INFO legacy_rate gated=%0d sent=%0d read=%0d", gated, u_src.sent_q.size(), got);
    w(A_CTRL, {30'h0, gated, 1'b0}); idle(40); flush(gated ? C_GATED : 0); w(A_STS, 8);
  endtask

  // ---- streaming with memory back-pressure: packed frames at 24 MHz and a memory cost per word, with a stall that a 32-pixel FIFO can absorb
  task automatic t_stream(input bit gated);
    logic [31:0] d;
    if (P_DEPTH < 32) begin $display("DV_ERROR t_dvp_frame_stream needs P_DEPTH >= 32"); errors++; return; end
    new_session(); wm = (P_W == 8) ? 4 : 8; lat = 2; stall = 0; ack_last = 0; mem_cost = (P_W == 8) ? 4 : 1; mem_stall_ns = 200.0; t_stall = $realtime + 5000.0;
    if (!gated) u_src.start_clk(41.667); else u_src.stop_clk();
    idle(40); w(A_TO, 32'd3000); w(A_WM, wm); w(A_STS, S_ALL); cfg(gated, 1, 1, 1); dma_on = 1;
    for (int f = 0; f < 2; f++) send(gated, 4, 641, 4);
    stop(gated, cbits(gated, 1, 1, 1)); dma_settle(); dma_on = 0; mem_cost = 0; mem_stall_ns = 0.0;
    r(A_STS, d); check_frames(wm * LANES); eq("no pixel lost", skipped, 0); eq("no overflow", d[3], 0); eq("pixels sent", u_src.sent_q.size(), 2 * 4 * 641);
    ok(c_stall >= 5, "the memory stalled during the stream", c_stall, 5);
    w(A_CTRL, gated ? C_GATED : 0);
  endtask

  // ---- directed: reset values, guards, exact and one-pixel tails, mode switch without reset, interrupts, padding corner cases
  task automatic t_directed(input bit gated);
    logic [31:0] d, c; bit e; int cy;
    reset_dut(); if (!gated) u_src.start_clk(40.0); else u_src.stop_clk();
    idle(20);
    r(A_VER, d); eq("version", d, 32'h0001_0002); r(A_CTRL, d); eq("control reset", d, 0); eq("interrupt reset", irq, 0);
    r(A_TO, d); eq("timeout reset", d, 32'h0000_FFFF); r(A_IEN, d); eq("enable reset", d, 0); r(A_FST, d); eq("frame status reset", d, 0); r(16'h24, d); eq("no register after the frame status", d, 0);
    // use-case bits are ignored with capture_en in the same write and while capture is on; the upper bits are reserved
    c = cbits(gated, 1, 1, 1);
    w(A_CTRL, c | C_EN); r(A_CTRL, d); eq("use-case bits ignored with capture_en", d & 32'h3E, 0);
    w(A_CTRL, c | C_EN | 32'hFFFF_FFC0); r(A_CTRL, d); eq("reserved control bits", d, C_EN);
    w(A_CTRL, 0); idle(60);
    // frame lengths around the word and batch size
    lat = 2; stall = 0; ack_last = 0; w(A_TO, 3000);
    for (int m = 1; m <= CAP_W / 2 && m <= 5; m++) begin
      wm = m; w(A_WM, wm); new_session(); w(A_STS, S_ALL); cfg(gated, 1, 1, 1); dma_on = 1;
      for (int n = 1; n <= 2 * LANES * m + 1; n++) begin send(gated, 1, n, 1); idle(40 * m); end
      stop(gated, c); dma_settle(); dma_on = 0; check_frames(wm * LANES);
      eq("no frame lost", skipped, 0); r(A_STS, d); eq("no overflow", d[3], 0);
      r(A_CTRL, d); eq("options kept after the session", d, c);
    end
    // packing off and on again without a reset: the FIFO restarts at lane 0 although an odd number of pixels passed
    for (int k = 0; k < 4; k++) begin
      bit pk; pk = k[0]; c_switch++; wm = 1; w(A_WM, 1); new_session(); cfg(gated, pk, 0, 0); dma_on = 1; send(gated, 1, 5, 1); stop(gated, cbits(gated, pk, 0, 0));
      dma_settle(); dma_on = 0; check_frames(pk ? LANES : 1); eq("nothing lost after a mode switch", skipped, 0);
      eq("words after a mode switch", buf_w.size(), pk ? (5 + LANES - 1) / LANES : 5);
    end
    // padding with watermark 0: only the word is completed, no request
    w(A_WM, 0); wm = 1; new_session(); cfg(gated, 1, 1, 0); send(gated, 1, 1, 1); stop(gated, cbits(gated, 1, 1, 0));
    eq("no request with watermark 0", dma_req, 0); r(A_LVL, d); eq("one completed word", d, 1);
    rd(A_DATA, d, e, cy); eq("completed word", d, 32'(u_src.sent_q[0])); idle(20);
    // unpacked with padding: 3 pixels in batches of 4
    wm = 4; w(A_WM, 4); new_session(); cfg(gated, 0, 1, 0); dma_on = 1; send(gated, 1, 3, 1); stop(gated, cbits(gated, 0, 1, 0)); dma_settle(); dma_on = 0;
    eq("one unpacked batch", buf_w.size(), 4); check_frames(4); eq("nothing lost", skipped, 0);
    // a stale batch position does not survive pad_en = 0: 3 legacy pixels, then padding on
    wm = 1; new_session(); cfg(gated, 0, 0, 0); send(gated, 1, 3, 1); stop(gated, cbits(gated, 0, 0, 0));
    for (int i = 0; i < 3; i++) begin rd(A_DATA, d, e, cy); eq("polled sample", d, 32'(u_src.sent_q[i])); end
    idle(20); w(A_CTRL, cbits(gated, 0, 1, 0)); idle(60); r(A_LVL, d); eq("no spurious padding", d, 0);
    // flush of a completely full FIFO with an unfinished word, then normal operation
    w(A_WM, 1); w(A_STS, S_ALL); new_session(); cfg(gated, 1, 1, 1); send(gated, 1, P_DEPTH + 7, 1);
    r(A_STS, d); eq("full and overflow", d[3:2], 3); stop(gated, c); flush(c); r(A_LVL, d); eq("empty after flush", d, 0); r(A_STS, d); eq("status after flush", d[2:0], 3'b010);
    w(A_STS, S_ALL); new_session(); w(A_CTRL, c | C_EN); idle(30); dma_on = 1; send(gated, 1, 9, 1); stop(gated, c); dma_settle(); dma_on = 0; check_frames(LANES); eq("nothing lost after a flush", skipped, 0);
    w(A_CTRL, gated ? C_GATED : 0);
  endtask

  // ---- combined interrupt: every event of dvp_fifo_sts alone, every enable bit against it, clearing, and the data-ready level
  task automatic irq_sweep(input string what, input logic [31:0] exp);
    logic [31:0] d;
    r(A_STS, d); eq(what, d & S_ALL, exp);
    for (int k = 3; k <= 9; k++) begin w(A_IEN, 32'h1 << k); idle(3); eq({what, ", interrupt of one enable"}, irq, exp[k]); end
    w(A_IEN, S_ALL); idle(3); eq({what, ", all enabled"}, irq, exp != 0); w(A_IEN, 0); idle(3); eq({what, ", all masked"}, irq, 0);
    for (int k = 3; k <= 8; k++) if (exp[k]) begin
      w(A_STS, 32'h1 << k); exp[k] = 1'b0; r(A_STS, d); eq({what, ", one event cleared"}, d & S_ALL, exp);
    end
  endtask
  task automatic t_irq(input bit gated);
    logic [31:0] d, c; bit e; int cy; c = cbits(gated, 0, 0, 0);
    if (!gated) u_src.start_clk(40.0); else u_src.stop_clk();
    idle(40); w(A_IEN, 32'hFFFF_FFFF); r(A_IEN, d); eq("implemented enables", d, S_ALL); w(A_IEN, 0);
    irq_sweep("no event", 0);
    w(A_WM, 0); wm = 1; w(A_TO, 0); new_session(); cfg(gated, 0, 0, 0);
    vsync_only(gated); idle(40); irq_sweep("first frame start: nothing ended yet", S_SOF);
    vsync_only(gated); idle(40); r(A_FST, d); eq("one empty frame", d, 32'h110); irq_sweep("frame without a pixel", S_SOF | S_DONE | S_ERR);
    rd(A_DATA, d, e, cy); eq("empty read", e, 1); irq_sweep("read error", S_RDE);
    w(A_DATA + 16'd1, 0, 1); irq_sweep("misaligned access", S_RDE);
    send(gated, 1, 3, 1); idle(40); irq_sweep("frame start again, empty frame ended", S_SOF | S_DONE | S_ERR);
    w(A_WM, 2); idle(2); r(A_STS, d); eq("data ready", d & S_ALL, S_RDY); w(A_STS, 32'hFFFF_FFFF); r(A_STS, d); eq("the level is not cleared by a write", d & S_ALL, S_RDY);
    w(A_IEN, S_RDY); idle(3); eq("data-ready interrupt", irq, 1); rd(A_DATA, d, e, cy); rd(A_DATA, d, e, cy); idle(4); eq("the level falls below the watermark", irq, 0); w(A_IEN, 0);
    w(A_WM, 0); w(A_CTRL, c); idle(120); r(A_STS, d); eq("a word is left: neither done nor stopped", d & S_ALL, 0);
    rd(A_DATA, d, e, cy); idle(12); irq_sweep("last word read after the stop", S_DONE | S_STOP);
    w(A_CTRL, c | C_EN); idle(30); send(gated, 1, P_DEPTH + 3, 1); idle(40); irq_sweep("overflow", S_SOF | S_OVF);
    w(A_CTRL, c); idle(120); r(A_FST, d); eq("lost pixels, fourth frame", d, 32'h401); irq_sweep("damaged frame", S_ERR);
    flush(c); idle(10); irq_sweep("flush", S_DONE | S_STOP);
    r(A_FC, d); eq("frame count", d, 4); r(A_CTRL, d); eq("control unchanged", d, c);
  endtask

  // ---- result of every frame: good, damaged and empty frames in random order, a handler that is late by 1 to 5 frames
  task automatic t_frame_status(input bit gated);
    logic [31:0] d; bit x_lost [$]; bit x_empty [$]; int ended, last, kind, cap; bit bad;
    if (!gated) u_src.start_clk(150.0); else u_src.stop_clk();
    idle(40); lat = 0; stall = 0; ack_last = 0; w(A_TO, 3000); w(A_STS, S_ALL); ended = 0; last = 0;
    for (int s = 0; s < 3; s++) begin
      cap = CAP_W / 2; wm = 1 + rnd(cap); w(A_WM, wm); new_session(); cfg(gated, 1, 1, 1); dma_on = 1;
      for (int g = 0; g < 6; g++) begin
        for (int f = 0; f < 1 + rnd(5); f++) begin
          kind = rnd(3);
          if (kind == 0) vsync_only(gated);
          else if (kind == 1) send(gated, 1, 1 + rnd(2 * LANES * wm), 1);
          else begin                                          // no DMA during this frame: it cannot fit
            while (dma_busy) @(posedge clk); dma_on = 0; @(posedge clk); while (dma_busy) @(posedge clk);
            send(gated, 1, P_DEPTH + 1 + rnd(5), 1); idle(20); dma_on = 1;
          end
          // the next VSYNC comes after the padding of the previous frame (one pixel per write clock); an earlier one merges two frame ends (HDS 6.4)
          x_lost.push_back(kind == 2); x_empty.push_back(kind == 0); if (!gated) repeat (8 + LANES * (wm + 1)) @(posedge dvp_clk); idle(20); dma_settle();
        end
        if (g == 5) begin stop(gated, cbits(gated, 1, 1, 1)); dma_settle(); idle(20); end
        ended = x_lost.size() - ((g == 5) ? 0 : 1); r(A_FST, d);
        eq("ended frames", d[11:8], ended % 16);
        for (int i = 0; i < 4; i++) eq("lost history", d[i], (i < ended) ? x_lost[ended - 1 - i] : 1'b0);
        if (ended > 0) eq("empty frame flag", d[4], x_empty[ended - 1]);
        bad = 0; for (int i = last; i < ended; i++) bad |= x_lost[i] | x_empty[i];
        r(A_STS, d); eq("error event exactly for damaged frames", d[6], bad); eq("done event after the DMA is idle", d[5], ended > last); eq("stopped event", d[8], g == 5);
        w(A_STS, S_ALL); last = ended; if (bad) c_trunc++; else c_full++;
      end
      dma_on = 0; w(A_CTRL, gated ? C_GATED : 0); idle(20);
    end
  endtask

  // ---- frame done: never before the last word of the ended frames was read, always after it. Software reads the words one by one.
  task automatic t_frame_done(input bit gated);
    logic [31:0] d; bit e, pd, by_stop; int cy, words, unit, units, k, n, cap;
    if (!gated) u_src.start_clk(25.0); else u_src.stop_clk();
    idle(40); w(A_TO, 3000); w(A_IEN, S_DONE);
    for (int s = 0; s < 24; s++) begin
      pack = s[0]; pd = s[1]; by_stop = s[2]; cap = pack ? CAP_W : P_DEPTH; wm = pd ? 1 + rnd((cap / 2 > 20) ? 20 : cap / 2) : 1;
      unit = pd ? wm : 1; units = cap / unit; k = 1 + rnd(2); words = 0;      // unit = words that a frame fills up to
      new_session(); w(A_WM, wm); w(A_STS, S_ALL); cfg(gated, pack, pd, 0);
      for (int f = 0; f < k; f++) begin
        n = 1 + rnd((units / 2) * unit * (pack ? LANES : 1)); send(gated, 1, n, 1);
        words += (((n + (pack ? LANES : 1) - 1) / (pack ? LANES : 1) + unit - 1) / unit) * unit;
      end
      if (by_stop) stop(gated, cbits(gated, pack, pd, 0)); else vsync_only(gated);
      idle(60); r(A_LVL, d); eq("all words are in the FIFO", d, words); r(A_FST, d);
      eq("no loss", d[4:0], 0);
      for (int i = 0; i < words; i++) begin
        r(A_STS, d); eq("not done while a word is left", d[5], 0); eq("no early interrupt", irq, 0); eq("not stopped while a word is left", d[8], 0);
        rd(A_DATA, d, e, cy); eq("word available", e, 0);
      end
      idle(14); eq("done interrupt after the last word", irq, 1); r(A_STS, d); eq("done", d[5], 1); eq("stopped only after capture off", d[8], by_stop); eq("no error", d[6], 0);
      w(A_STS, S_ALL); w(A_CTRL, cbits(gated, pack, pd, 0)); idle(60); flush(cbits(gated, pack, pd, 0)); w(A_CTRL, gated ? C_GATED : 0); idle(20); c_batches++;
      reset_dut(); w(A_TO, 3000); w(A_IEN, S_DONE);
    end
  endtask

  // ---- too short vertical blanking: pixels that arrive during the padding are lost and reported; the next frame is complete again
  task automatic t_short_blank(input bit gated);
    logic [31:0] d, c; c = cbits(gated, 1, 1, 1);
    if (gated) u_src.stop_clk(); else u_src.start_clk(20.0);
    idle(40); w(A_TO, 3000); wm = CAP_W; w(A_WM, wm); w(A_STS, S_ALL); lat = 1; stall = 0; ack_last = 0; new_session(); cfg(gated, 1, 1, 1);
    // no DMA: the FIFO is full after frame 0, whose padding cannot finish before frame 1 starts
    send(gated, 1, P_DEPTH + 1, 1); send_vb(gated, 1, 5, 1, 4); idle(20);
    r(A_STS, d); eq("loss is reported", d[3], 1); w(A_STS, S_ALL); dma_on = 1; dma_settle();
    send(gated, 1, 6, 1); stop(gated, c); dma_settle(); dma_on = 0; r(A_STS, d); eq("no loss after recovery", d[3], 0);
    check_frames(wm * LANES); ok(skipped >= 1, "damaged frames", skipped, 1);
    eq("the last frame is complete", gotpix(npix() - wm * LANES + 5), u_src.sent_q[u_src.sent_q.size() - 1]);
    // padding still in progress when the first pixel arrives (continuous mode only: gated pixels are slower than the padding)
    if (!gated) begin
      new_session(); w(A_STS, S_ALL); w(A_CTRL, c | C_EN); idle(30); dma_on = 1;
      send(gated, 1, 1, 1); send_vb(gated, 1, 9, 1, 1); send(gated, 1, 7, 1); stop(gated, c); dma_settle(); dma_on = 0;
      r(A_STS, d); check_frames(wm * LANES); eq("frame 1 dropped as a whole", skipped, 1); eq("loss during padding is reported", d[3], 1); eq("two frames received", c_full >= 2, 1);
      // a frame of one pixel falls into the padding while the FIFO still has space, so only the padding can cause and report its loss
      new_session(); w(A_STS, S_ALL); w(A_CTRL, c | C_EN); idle(30); dma_on = 1;
      send(gated, 1, 1, 1); send_vb(gated, 1, 1, 1, 1); send(gated, 1, 7, 1); stop(gated, c); dma_settle(); dma_on = 0;
      r(A_STS, d); check_frames(wm * LANES); eq("one-pixel frame dropped", skipped, 1); eq("loss during padding with space in the FIFO is reported", d[3], 1);
    end
    w(A_CTRL, gated ? C_GATED : 0);
  endtask

  // ---- capture enable in the write right after a mode change: the frame that starts immediately is still captured completely
  task automatic t_mode_start(input bit gated);
    logic [31:0] d;
    if (!gated) u_src.start_clk(15.0); else u_src.stop_clk();
    idle(40); wm = 1; w(A_WM, 1); w(A_TO, 3000); lat = 0; stall = 0; ack_last = 0;
    for (int k = 0; k < 24; k++) begin
      logic [31:0] c; c = cbits(gated, k[0], 0, 0); new_session(); w(A_STS, S_ALL); pack = k[0];
      w(A_CTRL, cbits(~gated, ~k[0], 0, 0)); idle(rnd(12)); w(A_CTRL, c);
      r(A_CTRL, d); if (d != c) begin idle(12); w(A_CTRL, c); end
      w(A_CTRL, c | C_EN); idle(14 + rnd(6)); if (!gated) repeat (6) @(posedge dvp_clk);
      dma_on = 1; send(gated, 1, 3 + rnd(4), 1); stop(gated, c); dma_settle(); dma_on = 0; check_frames(pack ? LANES : 1);
      eq("first frame after a mode change is complete", skipped, 0); c_switch++;
    end
    w(A_CTRL, gated ? C_GATED : 0);
  endtask

  // ---- upper bits of the 16-bit frame counter and read-timeout counter: preload 2^k - 1, let the hardware carry, check through APB
  logic [15:0] pre;
  task automatic t_counter_carry(input bit gated);
    logic [31:0] d; bit e; int c;
    if (!gated) u_src.start_clk(25.0); else u_src.stop_clk();
    idle(40); w(A_TO, 32'd3000); w(A_WM, 0); cfg(gated, 0, 0, 0);
    for (int k = 0; k <= 16; k++) begin
      pre = 16'((32'h1 << k) - 1);
      @(negedge clk); force u_dut.u_dvp_apb_service.reg_frame_count = pre; @(negedge clk); release u_dut.u_dvp_apb_service.reg_frame_count;
      r(A_FC, d); eq("preloaded frame count", d, pre);
      vsync_only(gated); idle(20); r(A_FC, d); eq("frame count carry", d, (32'h1 << k) & 32'hFFFF);
    end
    w(A_CTRL, gated ? C_GATED : 0); idle(40);
    for (int k = 3; k <= 15; k++) begin                      // an empty read ends with an error exactly at the programmed count
      w(A_TO, (32'h1 << k) + 32'd4); pre = 16'((32'h1 << k) - 32'd2);
      fork
        rd(A_DATA, d, e, c);
        begin @(posedge penable); @(negedge clk); force u_dut.u_dvp_apb_service.u_apb_data.reg_timeout_count = pre; @(negedge clk);
          release u_dut.u_dvp_apb_service.u_apb_data.reg_timeout_count; end
      join
      eq("timeout error response", e, 1); ok(c >= 6 && c <= 8, "timeout length after the preload", c, 7);
    end
    w(A_TO, 32'd8); rd(A_DATA, d, e, c); eq("short timeout still works", e, 1);
  endtask
  // ---- PPROT is not used by this IP; a watermark of the whole FIFO works; one above the capacity never requests
  task automatic t_pprot_full(input bit gated);
    logic [31:0] d;
    for (int p = 0; p < 16; p++) begin
      pprot_drv = 3'(p ^ (p >> 1)); w(A_WM, 32'(p + 1)); r(A_WM, d); eq("access with any PPROT", d, p + 1);
    end
    pprot_drv = 3'd0;
    if (!gated) u_src.start_clk(100.0); else u_src.stop_clk();
    idle(40); wm = CAP_W; lat = 1; stall = 0; ack_last = 0; w(A_TO, 3000); w(A_WM, wm); w(A_STS, S_ALL); new_session(); cfg(gated, 1, 1, 1);
    send(gated, 1, P_DEPTH, 1); idle(30); r(A_LVL, d); eq("full FIFO in words", d, CAP_W); r(A_STS, d); eq("full, no loss", d[3:2], 1); eq("request at the capacity", dma_req, 1);
    dma_on = 1; stop(gated, cbits(gated, 1, 1, 1)); dma_settle(); dma_on = 0; check_frames(wm * LANES); eq("full-capacity frame", skipped, 0);
    w(A_WM, CAP_W + 1); new_session(); w(A_CTRL, cbits(gated, 1, 0, 1) | C_EN); idle(30); send(gated, 1, P_DEPTH, 1); idle(30); eq("no request above the capacity", dma_req, 0);
    w(A_CTRL, cbits(gated, 1, 1, 1)); idle(40); flush(cbits(gated, 1, 1, 1)); w(A_CTRL, gated ? C_GATED : 0);
  endtask

  string test = "t_dvp_frame_random"; int seed = 1; bit gated = 0;
  initial begin
    if ($value$plusargs("TEST=%s", test)) ; if ($value$plusargs("SEED=%d", seed)) ; if ($value$plusargs("MODE=%d", gated)) ;
    rng = 32'h9E37_79B9 ^ (32'(seed) * 32'd2654435761); if (rng == 0) rng = 1;
    #3; reset_dut();
    if (test == "t_dvp_frame_random") t_random(gated);
    else if (test == "t_dvp_legacy_rate") t_legacy_rate(gated);
    else if (test == "t_dvp_frame_stream") t_stream(gated);
    else if (test == "t_dvp_frame_directed") t_directed(gated);
    else if (test == "t_dvp_counter_carry") t_counter_carry(gated);
    else if (test == "t_dvp_pprot_full") t_pprot_full(gated);
    else if (test == "t_dvp_irq") t_irq(gated);
    else if (test == "t_dvp_frame_status") t_frame_status(gated);
    else if (test == "t_dvp_frame_done") t_frame_done(gated);
    else if (test == "t_dvp_short_blank") t_short_blank(gated);
    else if (test == "t_dvp_mode_start") t_mode_start(gated);
    else begin errors++; $display("DV_ERROR unknown test %s", test); end
    $display("DV_COVER full=%0d trunc=%0d lost=%0d pad=%0d partial=%0d flush=%0d ovf=%0d batches=%0d waits=%0d switch=%0d", c_full, c_trunc, c_lost, c_pad, c_partial, c_flush, c_ovf, c_batches, c_wait, c_switch);
    $display("DV_RESULT checks=%0d errors=%0d", checks, errors);
    $display("DV_TEST name=%s mode=%0d seed=%0d config=W%0d_E%0d_VS%0d_HR%0d_D%0d result=%s", test, gated, seed, P_W, P_EDGE, P_VS, P_HR, P_DEPTH, (errors == 0 && checks > 0) ? "PASS" : "FAIL");
    $finish;
  end
  initial begin #20ms; $display("DV_ERROR watchdog"); $display("DV_TEST name=%s result=TIMEOUT", test); $finish; end
endmodule
