// tb_dvp_scan.sv - scan mode of m_dvp_controller (HDS DEC-051). This is the only bench that drives i_scan_mode; every
// functional bench ties it to 0. AI-generated candidate (R-117).
// There is no scan chain before the DFT flow, so shifting is imitated: random values are forced into the flops that
// select the write clock and drive the FIFO reset. Expected values come from HDS DEC-051 and section 16:
//   i_scan_mode = 1: the write clock is CLK-APB and every local reset equals i_rst_n_sys, whatever these flops hold;
//   i_scan_mode = 0: the flops are in control again, the reset release is synchronized, and the APB side answers.
// Plusargs: +SEED=n.
`timescale 1ns/1ps
module tb_dvp_scan;
  parameter int P_W = 8;
  parameter int P_EDGE = 0;
  parameter int P_VS = 1;
  parameter int P_HR = 1;
  parameter int P_DEPTH = 8;

  logic clk = 1'b0, dvp_clk = 1'b0, rst_n = 1'b1, scan = 1'b0;
  logic apb_on = 1'b1;
  always #5.13 clk = apb_on & ~clk;
  always #3.71 dvp_clk = ~dvp_clk;
  logic [P_W-1:0] dvp_data = '0; logic dvp_vsync = 1'b0, dvp_href = 1'b0;
  logic [15:0] paddr = '0; logic psel = 1'b0, penable = 1'b0; logic pready, pslverr, dma_req, irq; logic [31:0] prdata;

  m_dvp_controller #(.PARA_DVP_DATA_W(32'(P_W)), .PARA_DVP_SAMPLE_EDGE(32'(P_EDGE)), .PARA_DVP_VSYNC_ACTIVE(32'(P_VS)),
    .PARA_DVP_HREF_ACTIVE(32'(P_HR)), .PARA_FIFO_DEPTH(32'(P_DEPTH))) u_dut (
    .i_clk_apb(clk), .i_rst_n_sys(rst_n), .i_clk_dvp(dvp_clk), .i_dvp_data(dvp_data), .i_dvp_vsync(dvp_vsync), .i_dvp_href(dvp_href),
    .i_paddr(paddr), .i_psel(psel), .i_penable(penable), .i_pwrite(1'b0), .i_pwdata('0), .i_pstrb('0), .i_pprot('0),
    .o_pready(pready), .o_prdata(prdata), .o_pslverr(pslverr), .i_dma_ack(1'b0), .o_dma_req(dma_req), .o_int_dvp(irq), .i_scan_mode(scan));

  string test; int seed; int checks = 0, errors = 0;
  wire [3:0] rsts = {u_dut.w_rst_n_apb, u_dut.w_rst_n_dvp, u_dut.u_dvp_apb_service.u_dvp_buf.w_rst_n_fifo, u_dut.u_dvp_apb_service.u_dvp_buf.w_rst_n_wr};
  wire clk_wr = u_dut.u_dvp_apb_service.u_dvp_buf.w_clk_wr;

  task automatic eq(string what, logic [31:0] got, logic [31:0] want);
    checks++;
    if (got !== want) begin errors++; if (errors < 20) $display("DV_ERROR t=%0t %s got=%h want=%h", $time, what, got, want); end
  endtask

  // compare the write clock with one of the two pins at several moments
  task automatic clock_is(string what, bit apb);
    repeat (12) begin #1.37; eq(what, 32'(clk_wr), 32'(apb ? clk : dvp_clk)); end
  endtask

  task automatic apb_read(logic [15:0] a, output logic [31:0] d);
    @(negedge clk); paddr = a; psel = 1'b1; penable = 1'b0;
    @(negedge clk); penable = 1'b1;
    for (int i = 0; i < 50 && !pready; i++) @(negedge clk);
    eq("APB read completes", 32'(pready), 1); d = prdata;
    @(negedge clk); psel = 1'b0; penable = 1'b0;
  endtask

  task automatic scan_part;
    logic m, f;
    rst_n = 1'b0; #20; scan = 1'b1; #1;
    eq("scan: resets follow the pin, active", 32'(rsts), 0);
    // with CLK-APB stopped only a bypass can release the resets of CLK-APB and of the write side
    apb_on = 1'b0; #20; rst_n = 1'b1; #0.5;
    eq("scan: resets released without a clock edge", 32'(rsts), 32'hF);
    apb_on = 1'b1;
    repeat (60) begin
      m = 1'($urandom); f = 1'($urandom);
      @(negedge clk); force u_dut.u_dvp_apb_service.u_dvp_buf.reg_mode = m; force u_dut.u_dvp_apb_service.u_dvp_buf.reg_fifo_rst_n = f;
      dvp_data = P_W'($urandom); dvp_vsync = 1'($urandom); dvp_href = 1'($urandom);
      #0.5; eq("scan: shifting does not reset", 32'(rsts), 32'hF);
      clock_is("scan: write clock is CLK-APB", 1'b1);
      if ($urandom_range(7) == 0) begin
        rst_n = 1'b0; #0.5; eq("scan: reset pin controls every flop", 32'(rsts), 0);
        rst_n = 1'b1; #0.5; eq("scan: reset released", 32'(rsts), 32'hF);
      end
    end
    dvp_vsync = 1'b0; dvp_href = 1'b0;
    release u_dut.u_dvp_apb_service.u_dvp_buf.reg_mode; release u_dut.u_dvp_apb_service.u_dvp_buf.reg_fifo_rst_n;
  endtask

  task automatic function_part;
    logic [31:0] d;
    rst_n = 1'b0; #20; scan = 1'b0; apb_on = 1'b0; #20; rst_n = 1'b1; #0.5;
    eq("function: APB, FIFO and write resets wait for a clock", 32'({rsts[3], rsts[1:0]}), 0);
    apb_on = 1'b1; repeat (20) @(negedge clk);
    eq("function: resets released", 32'(rsts), 32'hF);
    clock_is("function: write clock is PCLK", 1'b0);
    force u_dut.u_dvp_apb_service.u_dvp_buf.reg_fifo_rst_n = 1'b0; #0.5;
    eq("function: the flop resets the FIFO", 32'(rsts), 32'hC);
    force u_dut.u_dvp_apb_service.u_dvp_buf.reg_mode = 1'b1; #0.5;
    clock_is("function: gated mode uses CLK-APB", 1'b1);
    release u_dut.u_dvp_apb_service.u_dvp_buf.reg_mode; release u_dut.u_dvp_apb_service.u_dvp_buf.reg_fifo_rst_n;
    rst_n = 1'b0; #20; rst_n = 1'b1; repeat (20) @(negedge clk);
    apb_read(16'h0000, d); eq("function: version register", d, 32'h0001_0002);
  endtask

  initial begin
    if (!$value$plusargs("TEST=%s", test)) test = "t_dvp_scan_mode";
    if (!$value$plusargs("SEED=%d", seed)) seed = 1;
    void'($urandom(seed));
    if (test == "t_dvp_scan_mode") begin function_part(); scan_part(); function_part(); scan_part(); function_part(); end
    else begin errors++; $display("DV_ERROR unknown test %s", test); end
    $display("DV_RESULT checks=%0d errors=%0d", checks, errors);
    $display("DV_TEST name=%s seed=%0d config=W%0d_E%0d_VS%0d_HR%0d_D%0d result=%s", test, seed, P_W, P_EDGE, P_VS, P_HR, P_DEPTH, (errors == 0 && checks > 0) ? "PASS" : "FAIL");
    $finish;
  end
  initial begin #1ms; $display("DV_ERROR watchdog"); $display("DV_TEST name=%s result=TIMEOUT", test); $finish; end
endmodule
