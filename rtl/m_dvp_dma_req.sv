/*
 * Project      : DVP_Controller
 * Author       : Nguyen Quan and Codex (user)
 * AI Flow      : VLSIT RTL Generator AI Automation Flow
 * AI Flow Page : https://github.com/nguyenquanicd/VLSIT_RTL_Generator_AI_Model
 * Date         : 2026-11-22
 * Description  : Requests one DMA batch of watermark words and re-arms after exactly that many
 *                words were read. Implements REQ-IF-004 and DEC-035.
 */
`timescale 1ns/1ps

module m_dvp_dma_req #(
  // Parameter Description: number of pixels in the shared FIFO; a larger watermark is unreachable.
  // Parameter values: 8, 16, 32 or 64; default is 32.
  // Parameter unit: count
  parameter logic [31:0] PARA_FIFO_DEPTH = 32'd32
) (
  // APB clock and reset
  input  wire        i_clk_apb,
  input  wire        i_rst_n_apb,

  // FIFO occupancy and software watermark in words
  input  wire  [6:0] i_occupancy,
  input  wire  [5:0] i_watermark,

  // DMA acknowledge, successful FIFO_DATA read and pending flush
  input  wire        i_dma_ack,
  input  wire        i_data_rd,
  input  wire        i_flush_req,

  // DMA batch request
  output logic       o_dma_req,

  // The FIFO holds at least one batch
  output logic       o_data_rdy
);

  // Request level, open batch and the number of reads that are left in the batch.
  logic reg_req;
  logic reg_open;
  logic [5:0] reg_left;
  logic w_stop;
  logic w_start;
  logic w_word_rd;

  // A flush, a zero watermark or one above the FIFO depth ends the batch. A new batch needs the
  // previous one read completely and its request acknowledged, whatever the occupancy is.
  assign w_stop = i_flush_req | (i_watermark == 6'd0) |
                  (32'(i_watermark) > PARA_FIFO_DEPTH);
  // At least one batch is in the FIFO; a request also needs the previous batch to be complete.
  assign o_data_rdy = ~w_stop & (i_occupancy >= {1'b0, i_watermark});
  assign w_start = ~reg_req & ~reg_open & (i_occupancy >= {1'b0, i_watermark});
  assign w_word_rd = reg_open & i_data_rd;

  // The request is a level from the start of a batch until the acknowledge.
  always_ff @(posedge i_clk_apb, negedge i_rst_n_apb) begin : p_ff_req
    if (!i_rst_n_apb)
      reg_req <= 1'b0;
    else
      casez ({w_stop, w_start, i_dma_ack})
        3'b1??: reg_req <= 1'b0;
        3'b01?: reg_req <= 1'b1;
        3'b001: reg_req <= 1'b0;
        default: reg_req <= reg_req;
      endcase
  end

  // The batch is open until its last word was read; reads before the acknowledge count as well.
  always_ff @(posedge i_clk_apb, negedge i_rst_n_apb) begin : p_ff_batch
    if (!i_rst_n_apb) begin
      reg_open <= 1'b0;
      reg_left <= '0;
    end else begin
      casez ({w_stop, w_start, w_word_rd})
        3'b1??: reg_open <= 1'b0;
        3'b01?: begin
          reg_open <= 1'b1;
          reg_left <= i_watermark;
        end
        3'b001: begin
          reg_open <= (reg_left != 6'd1);
          reg_left <= reg_left - 6'd1;
        end
        default: begin
          reg_open <= reg_open;
          reg_left <= reg_left;
        end
      endcase
    end
  end

  // Request level to the DMA.
  assign o_dma_req = reg_req;

endmodule
