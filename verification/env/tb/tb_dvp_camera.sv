// tb_dvp_camera.sv - m_dvp_controller driven by third-party camera models, used unmodified (fetched by env/scripts/dvp_camera.py, not stored here):
//   P_CAM=0  PULP cam_vip.sv (ETH Zurich, SHL-0.51): 8-bit RGB565 camera, two photo frames, VSYNC pulse 3 lines, 17 + 10 blank lines, no line blanking
//   P_CAM=1  Elphel simul_sensor12bits.v (GPL-3.0-or-later): 12-bit image sensor, frame-valid VACT, line-valid HACT, black pixels outside HACT
// Expected pixels are computed from the image files, never from the model outputs. Public DUT pins only.
// Both models launch on the rising PCLK edge, so P_EDGE=1 samples mid-cycle; P_EDGE=0 inverts the PCLK wire. The gated mode stops PCLK while HREF is low,
// as sensors with a PCLK gating register do. The PCLK period of cam_vip is fixed at 150 ns: the APB period is scaled to obtain the wanted ratio.
// Plusargs: +TEST=, +MODE=0 continuous|1 gated, +RATIO100=APB frequency / PCLK frequency x 100, +MEM=memory cycles per word, +PACK=, +WM=, +FRAMES=,
//           +IMG0= +IMG1= image files, +DUMP= received image as PPM/PGM, +VSIM_PATH= (cam_vip)
`timescale 1ns/1ps
module tb_dvp_camera;
  parameter int P_CAM = 0;
  parameter int P_W = 8;
  parameter int P_EDGE = 1;
  parameter int P_VS = 1;
  parameter int P_HR = 1;
  parameter int P_DEPTH = 32;
  localparam int LANES = (P_W == 8) ? 4 : 2;
  localparam int LANE_W = 32 / LANES;
  localparam int COLS = (P_CAM == 0) ? 320 : 260;
  localparam int ROWS = (P_CAM == 0) ? 240 : 260;
  localparam int NPIX = (P_CAM == 0) ? COLS * ROWS * 2 : COLS * ROWS;   // PCLK samples per frame
  localparam logic [15:0] A_CTRL = 16'h04, A_WM = 16'h08, A_TO = 16'h0C, A_STS = 16'h10, A_LVL = 16'h14, A_FC = 16'h18, A_IEN = 16'h1C, A_FST = 16'h20, A_DATA = 16'h100;

  string test = "t_dvp_camera_stream", img0 = "", img1 = "", dump = "";
  bit gated = 0, pack = 1; int ratio100 = 417, mem_cost = 0, wm = 4, frames = 2, seed = 1;
  real t_pclk = 41.667, t_apb = 10.0;
  logic clk = 1'b0, rst_n = 1'b1;
  initial begin #1; forever #(t_apb / 2.0) clk = ~clk; end

  // ---- camera
  logic c_pclk, c_vs, c_hr; logic [P_W-1:0] c_d;
  logic [23:0] rgb0 [0:320*240-1]; logic [23:0] rgb1 [0:320*240-1]; logic [15:0] raw12 [0:260*260-1];
  generate
    if (P_CAM == 0) begin : g_pulp
      cam_vip #(.HRES(320), .VRES(240)) u_cam (.cam_pclk_o(c_pclk), .cam_vsync_o(c_vs), .cam_href_o(c_hr), .cam_data_o(c_d));
    end else begin : g_elphel
      logic mclk = 1'b0, mrst = 1'b0; wire [11:0] d; wire sda, bpf, vact1;
      initial begin #1; forever #(t_pclk / 2.0) mclk = ~mclk; end
      initial begin #20000; mrst = 1'b1; end
      simul_sensor12bits #(.SENSOR_IMAGE_TYPE("260X260A"), .lline(320), .ncols(260), .nrows(260), .nVLO(8), .trigdly(2), .ramp(0)) u_cam (
        .MCLK(mclk), .MRST(mrst), .ARO(1'b0), .ARST(mrst), .OE(1'b0), .SCL(1'b1), .SDA(sda), .OFST(1'b1), .D(d), .DCLK(c_pclk),
        .BPF(bpf), .HACT(c_hr), .VACT(c_vs), .VACT1(vact1));
      assign c_d = d[11 -: P_W];                            // the upper bits of the sensor go to a narrower DVP port
    end
  endgenerate
  wire w_gclk = gated ? (c_pclk | ~c_hr) : c_pclk;
  wire dvp_clk = (P_EDGE == 1) ? w_gclk : ~w_gclk;
  wire dvp_vsync = (P_VS == 1) ? c_vs : ~c_vs;
  wire dvp_href = (P_HR == 1) ? c_hr : ~c_hr;

  function automatic logic [P_W-1:0] exp_pix(input int f, input int i);
    logic [23:0] p;
    if (P_CAM == 1) return P_W'(raw12[i][11:0] >> (12 - P_W));
    p = f[0] ? rgb1[i / 2] : rgb0[i / 2];
    return i[0] ? P_W'({p[12:10], p[7:3]}) : P_W'({p[23:19], p[15:13]});
  endfunction

  // ---- DUT and APB requester
  logic [15:0] paddr; logic psel, penable, pwrite; logic [31:0] pwdata; logic [3:0] pstrb; logic [2:0] pprot;
  logic pready; logic [31:0] prdata; logic pslverr; logic dma_ack = 1'b0; logic dma_req; logic irq;
  m_dvp_controller #(.PARA_DVP_DATA_W(32'(P_W)), .PARA_DVP_SAMPLE_EDGE(32'(P_EDGE)), .PARA_DVP_VSYNC_ACTIVE(32'(P_VS)),
    .PARA_DVP_HREF_ACTIVE(32'(P_HR)), .PARA_FIFO_DEPTH(32'(P_DEPTH))) u_dut (
    .i_clk_apb(clk), .i_rst_n_sys(rst_n), .i_clk_dvp(dvp_clk), .i_dvp_data(c_d), .i_dvp_vsync(dvp_vsync), .i_dvp_href(dvp_href),
    .i_paddr(paddr), .i_psel(psel), .i_penable(penable), .i_pwrite(pwrite), .i_pwdata(pwdata), .i_pstrb(pstrb), .i_pprot(pprot),
`ifdef DV_BASE_RTL
    .o_pready(pready), .o_prdata(prdata), .o_pslverr(pslverr), .i_dma_ack(dma_ack), .o_dma_req(dma_req));
  assign irq = 1'b0;
`else
    .o_pready(pready), .o_prdata(prdata), .o_pslverr(pslverr), .i_dma_ack(dma_ack), .o_dma_req(dma_req), .o_int_dvp(irq), .i_scan_mode(1'b0));
`endif
  dv_apb_requester u_apb (.i_clk(clk), .i_rst_n(rst_n), .o_paddr(paddr), .o_psel(psel), .o_penable(penable), .o_pwrite(pwrite),
    .o_pwdata(pwdata), .o_pstrb(pstrb), .o_pprot(pprot), .i_pready(pready), .i_prdata(prdata), .i_pslverr(pslverr));

  int errors = 0, checks = 0, c_full = 0, c_trunc = 0, c_missed = 0, c_start = 0, c_done = 0, c_err = 0, c_empty = 0;
  bit stopping = 0;                                          // capture was switched off by stop()
  task automatic ok(input bit good, input string what, input longint got, input longint exp);
    checks++;
    if (!good) begin errors++; if (errors < 20) $display("DV_ERROR t=%0t %s: got 0x%0h expected 0x%0h", $time, what, got, exp); end
  endtask
  task automatic eq(input string what, input longint got, input longint exp); ok(got == exp, what, got, exp); endtask
  task automatic idle(input int n); repeat (n) @(posedge clk); endtask
  semaphore bus = new(1);
  task automatic w(input logic [15:0] a, input logic [31:0] d);
    bit e; bus.get(1); u_apb.write(a, d, e); bus.put(1); eq("CSR write response", e, 0);
  endtask
  task automatic r(input logic [15:0] a, output logic [31:0] d);
    bit e; int c; bus.get(1); u_apb.read(a, d, e, c); bus.put(1); eq("read response", e, 0);
  endtask

  // ---- DMA model and frame memory; the received words are compared with the images after the capture was stopped
  localparam int MEMW = 400000;
  logic [31:0] mem [0:MEMW-1]; int nw = 0; bit dma_on = 0, dma_busy = 0;
  realtime t_last_read = 0;
  function automatic logic [P_W-1:0] got_pix(input int i);
    return pack ? P_W'(mem[i / LANES] >> ((i % LANES) * LANE_W)) : P_W'(mem[i]);
  endfunction
  task automatic write_image(input int base);
    int fd; logic [15:0] p;
    fd = $fopen(dump, "w"); if (fd == 0) return;
    if (P_CAM == 0) $fwrite(fd, "P3\n%0d %0d\n255\n", COLS, ROWS); else $fwrite(fd, "P2\n%0d %0d\n%0d\n", COLS, ROWS, (1 << P_W) - 1);
    for (int i = 0; i < COLS * ROWS; i++)
      if (P_CAM == 0) begin p = {8'(got_pix(base + 2 * i)), 8'(got_pix(base + 2 * i + 1))}; $fwrite(fd, "%0d %0d %0d\n", p[15:11] * 255 / 31, p[10:5] * 255 / 63, p[4:0] * 255 / 31); end
      else $fwrite(fd, "%0d\n", got_pix(base + i));
    $fclose(fd);
  endtask
  // pixels of frame f that match from position p on
  function automatic int match(input int f, input int p, input int total);
    int m; m = 0; while (m < NPIX && p + m < total && got_pix(p + m) === exp_pix(f, m)) m++; return m;
  endfunction
  // every frame starts at a batch boundary and is a correct prefix of the camera image followed by zeros up to the end of its last batch
  task automatic compare();
    int p, f, m, total, unit, stop, ln, bad; bit z, found;
    ln = pack ? LANES : 1; unit = wm * ln; total = nw * ln; p = 0; f = 0; bad = 0;
    eq("reads are whole batches", nw % wm, 0);
    for (int i = 0; i < nw; i++) begin
      logic [31:0] x; x = mem[i];
      if (pack) for (int l = 0; l < LANES; l++) x[l*LANE_W +: P_W] = '0; else x[P_W-1:0] = '0;
      if (x != 0) bad++;
    end
    eq("words with unused bits set", bad, 0);
    while (p < total && f < 32) begin
      m = match(f, p, total); checks += m;
      if (m == 0) begin f++; c_missed++; continue; end
      stop = p + ((m + unit - 1) / unit) * unit;
      if (m == NPIX) begin
        z = 1; for (int i = p + m; i < stop && i < total; i++) if (got_pix(i) != 0) z = 0;
        ok(z, "zeros after the last pixel", p + m, stop); c_full++; if (dump != "" && c_full == 1) write_image(p);
      end else begin
        // a cut frame: its zero padding can look like dark pixels, so search the batch boundary where the next frame starts
        found = 0;
        for (int s = stop; s > p && !found; s -= unit) begin
          z = 1; for (int i = p + m; i < s && i < total; i++) if (got_pix(i) != 0) z = 0;
          if (z && (s >= total || match(f + 1, s, total) >= unit || match(f + 2, s, total) >= unit)) begin found = 1; stop = s; end
        end
        ok(found, "a cut frame is a correct prefix with zero padding", m, NPIX); c_trunc++;
        if (!found) return;
      end
      $display("DV_INFO frame %0d matching samples=%0d of %0d, words up to %0d", f, m, NPIX, stop / ln);
      p = stop; f++;
    end
    eq("every received word belongs to a camera frame", p, total);
  endtask
  // interrupt service: count the frame starts, the damaged frames and the frames without pixels (capture stopped in the vertical blanking)
  task automatic serve_irq();
    logic [31:0] d;
    r(A_STS, d); d &= 32'h70; ok(d != 0, "an enabled event raised the interrupt", d, 32'h70); w(A_STS, d);
    if (d[4]) c_start++; if (d[5]) c_done++;
    if (d[6]) begin
      r(A_FST, d);
      if (d[4]) begin c_empty++; ok(stopping && !d[0], "only the frame that was stopped before its first pixel is empty", d, 32'h10); end
      else begin c_err++; ok(d[0], "the frame status names the frame with lost pixels", d, 1); end
    end
  endtask
  initial forever begin : dma_model
    logic [31:0] d; int cost;
    @(posedge clk);
    if (dma_on && dma_req && rst_n) begin
      dma_busy = 1; idle(2); dma_ack <= 1'b1; @(posedge clk); dma_ack <= 1'b0; cost = mem_cost;
      for (int i = 0; i < wm; i++) begin r(A_DATA, d); if (nw < MEMW) begin mem[nw] = d; nw++; end t_last_read = $realtime; idle(cost); end
      dma_busy = 0;
    end else if (irq === 1'b1 && rst_n) serve_irq();
  end
  function automatic logic [31:0] cbits(input bit frm);
    return {26'h0, frm, frm, pack, 1'b0, gated, 1'b0};         // drop, pad, pack, pclk_mode
  endfunction
  task automatic start(input bit frm);
    logic [31:0] d, c;
    w(A_TO, 32'd3000); w(A_WM, wm); w(A_STS, 32'h1F8); w(A_IEN, frm ? 32'h70 : 32'h0); c = cbits(frm);
    w(A_CTRL, c); r(A_CTRL, d); eq("mode bits accepted", d, c); idle(20); w(A_CTRL, c | 32'h1); dma_on = 1;
  endtask
  task automatic stop();                                    // capture off a short time after the start of the next frame
    int q; q = 0; idle(500); stopping = 1; w(A_CTRL, cbits(1));
    while (q < 400) begin @(posedge clk); if (dma_req || dma_busy) q = 0; else q++; end
    dma_on = 0;
  endtask

  // every frame complete and equal to the camera image, no overflow
  task automatic t_stream();
    logic [31:0] d;
    start(1); wait (c_start > frames); stop();
    r(A_STS, d); eq("no overflow", d[3], 0); r(A_LVL, d); eq("FIFO empty", d, 0); r(A_FC, d); eq("frame counter", d, c_start);
    compare(); eq("complete frames", c_full, frames); eq("no frame lost", c_missed, 0); eq("no frame error", c_err, 0); ok(c_empty <= 1, "at most the stopped frame is empty", c_empty, 1); eq("one done event for every frame", c_done, c_start); ok(c_trunc <= 1, "only the frame that was stopped is cut", c_trunc, 1);
  endtask
  // memory too slow during the first frame: it is cut and reported; after recovery complete frames follow
  task automatic t_overflow();
    logic [31:0] d; int fast;
    fast = mem_cost; mem_cost = 60; start(1);
    wait (c_start >= 2); mem_cost = fast; r(A_STS, d); eq("overflow reported", d[3], 1); w(A_STS, 32'h8);
    wait (c_start >= frames + 2); stop(); r(A_STS, d); eq("no overflow after recovery", d[3], 0);
    ok(c_err >= 1 && c_err <= 2, "frame error events", c_err, 1); ok(c_done >= frames, "done events", c_done, frames);
    compare(); eq("complete frames after recovery", c_full, frames); ok(c_trunc >= 1 && c_trunc <= 2, "first frame cut", c_trunc, 1);
  endtask
  // the reported failure: no packing, no padding, a DMA slower than the pixel stream must keep being asked until the end of the frame
  task automatic t_legacy();
    realtime t0; real late;
    pack = 0; wait (c_vs == 1'b0); start(0);
    wait (c_vs == 1'b1); wait (c_hr == 1'b1); t0 = $realtime; #(NPIX * t_pclk * ((P_CAM == 0) ? 1.0 : 1.23)); late = ($realtime - t_last_read) / ($realtime - t0);
    $display("DV_INFO legacy words read=%0d of %0d, last read at %0.1f %% of the frame", nw, NPIX, 100.0 * (1.0 - late));
    ok(late < 0.02, "the DMA is still requested at the end of the frame", longint'(late * 100), 2);
    dma_on = 0; idle(2000);
  endtask

  initial begin
    if ($value$plusargs("TEST=%s", test)) ; if ($value$plusargs("MODE=%d", gated)) ; if ($value$plusargs("RATIO100=%d", ratio100)) ;
    if ($value$plusargs("MEM=%d", mem_cost)) ; if ($value$plusargs("PACK=%d", pack)) ; if ($value$plusargs("WM=%d", wm)) ; if ($value$plusargs("SEED=%d", seed)) ;
    if ($value$plusargs("FRAMES=%d", frames)) ; if ($value$plusargs("IMG0=%s", img0)) ; if ($value$plusargs("IMG1=%s", img1)) ; if ($value$plusargs("DUMP=%s", dump)) ;
    if (P_CAM == 0) begin t_pclk = 150.0; t_apb = 15000.0 / ratio100; $readmemh(img0, rgb0); $readmemh(img1, rgb1); end
    else begin t_apb = 10.0; t_pclk = ratio100 / 10.0; $readmemh(img0, raw12); end
    #50; rst_n = 1'b0; idle(6); #1 rst_n = 1'b1; idle(12);
    if (test == "t_dvp_camera_stream") t_stream();
    else if (test == "t_dvp_camera_overflow") t_overflow();
    else if (test == "t_dvp_camera_legacy") t_legacy();
    else begin errors++; $display("DV_ERROR unknown test %s", test); end
    $display("DV_COVER full=%0d trunc=%0d missed=%0d", c_full, c_trunc, c_missed);
    $display("DV_RESULT checks=%0d errors=%0d", checks, errors);
    $display("DV_TEST name=%s mode=%0d config=CAM%0d_W%0d_E%0d_VS%0d_HR%0d_D%0d result=%s", test, gated, P_CAM, P_W, P_EDGE, P_VS, P_HR, P_DEPTH, (errors == 0 && checks > 0) ? "PASS" : "FAIL");
    $finish;
  end
  initial begin #600ms; $display("DV_ERROR watchdog"); $display("DV_TEST name=%s result=TIMEOUT", test); $finish; end
endmodule
