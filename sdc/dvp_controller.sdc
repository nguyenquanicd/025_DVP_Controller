# Timing constraints of m_dvp_controller at 600 MHz (HDS section 17.1, DEC-048).
# Integration template: the clock periods are user targets; the uncertainty and the I/O shares are assumptions
# that the SoC must replace. The file has not been run in a timing tool (no cell library is available yet).

# ---- Targets and assumptions -------------------------------------------------------------------
set T_APB    1.667   ;# ns, 600 MHz, user target
set T_DVP    1.667   ;# ns, 600 MHz, user target; continuous mode only, see the limits below
set UNC_RATE 0.06    ;# clock uncertainty as a share of the period, assumption
set IO_SHARE 0.40    ;# share of the period used outside the IP, assumption
set T_CROSS  [expr {min($T_APB, $T_DVP)}]   ;# limit of every crossing path

# Limits of the design that a constraint cannot express (HDS section 13):
#  - gated mode needs a pixel spacing of at least 4 APB cycles: at most 150 MHz of PCLK minus margin at 600 MHz APB
#  - gated mode needs an active VSYNC of at least 4 APB cycles (6.67 ns)

# ---- Clocks ------------------------------------------------------------------------------------
create_clock -name CLK_APB -period $T_APB [get_ports i_clk_apb]
create_clock -name CLK_DVP -period $T_DVP [get_ports i_clk_dvp]

# FIFO write clock behind the clock multiplexer: PCLK in continuous mode, CLK-APB in gated mode.
set WR_MUX u_dvp_apb_service/u_dvp_buf/u_dont_touch_clk_wr_mux
create_generated_clock -name CLK_WR_DVP -divide_by 1 -source [get_ports i_clk_dvp] \
  -master_clock CLK_DVP -add [get_pins $WR_MUX/Z]
create_generated_clock -name CLK_WR_APB -divide_by 1 -source [get_ports i_clk_apb] \
  -master_clock CLK_APB -add [get_pins $WR_MUX/Z]

# Only one of the two write clocks exists at a time.
set_clock_groups -name WR_MODE -logically_exclusive -group {CLK_WR_DVP} -group {CLK_WR_APB}

set_clock_uncertainty [expr {$UNC_RATE * $T_APB}] [get_clocks {CLK_APB CLK_WR_APB}]
set_clock_uncertainty [expr {$UNC_RATE * $T_DVP}] [get_clocks {CLK_DVP CLK_WR_DVP}]

# ---- Asynchronous crossings --------------------------------------------------------------------
# No set_clock_groups -asynchronous and no false path for setup: both would switch off the limits that the Gray
# pointers, the held pixel and the frame flags need (CDC-001..003, CDC-007, EXC-001..003).
# One period of the faster clock is enough for each of them:
#  - Gray pointers: the skew between the bits stays below one source period
#  - held pixel in gated mode: it is written two APB edges or more after its toggle was launched
#  - FIFO entries and frame flags: they are used two destination edges or more after their pointer or event
# Use the option of the timing tool that leaves clock latency out of these paths, when it has one.
foreach {a b} {CLK_DVP CLK_APB  CLK_DVP CLK_WR_APB  CLK_WR_DVP CLK_APB} {
  set_max_delay $T_CROSS -from [get_clocks $a] -to [get_clocks $b]
  set_max_delay $T_CROSS -from [get_clocks $b] -to [get_clocks $a]
  set_false_path -hold   -from [get_clocks $a] -to [get_clocks $b]
  set_false_path -hold   -from [get_clocks $b] -to [get_clocks $a]
}

# ---- Mode --------------------------------------------------------------------------------------
# Functional mode. The scan mode needs its own constraints (HDS section 16).
set_case_analysis 0 [get_ports i_scan_mode]

# ---- Reset -------------------------------------------------------------------------------------
# The input reset only drives the asynchronous pins of the reset synchronizers. Recovery and removal of the local
# resets stay checked in their own clock domain.
set_false_path -from [get_ports i_rst_n_sys]

# ---- Interfaces --------------------------------------------------------------------------------
set APB_IN  [get_ports {i_paddr* i_psel i_penable i_pwrite i_pwdata* i_pstrb* i_pprot* i_dma_ack}]
set APB_OUT [get_ports {o_pready o_prdata* o_pslverr o_dma_req o_int_dvp}]
set DVP_IN  [get_ports {i_dvp_data* i_dvp_vsync i_dvp_href}]
set_input_delay  -max [expr {$IO_SHARE * $T_APB}] -clock CLK_APB $APB_IN
set_input_delay  -min 0.0                         -clock CLK_APB $APB_IN
set_output_delay -max [expr {$IO_SHARE * $T_APB}] -clock CLK_APB $APB_OUT
set_output_delay -min 0.0                         -clock CLK_APB $APB_OUT

# Rising-edge profile (PARA_DVP_SAMPLE_EDGE = 0): the sensor launches on the falling edge. For the falling-edge
# profile remove -clock_fall. Take the values from the sensor data sheet and the board.
set_input_delay -max [expr {0.5 * $IO_SHARE * $T_DVP}] -clock CLK_DVP -clock_fall $DVP_IN
set_input_delay -min 0.0                               -clock CLK_DVP -clock_fall $DVP_IN
