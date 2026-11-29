// ============================================================================
// File: weight_tracker.sv
// Project: 500W PCIe Live-Inference ASIC
// Description: Real-time Weight Location and Coordinate Extraction Engine.
//              Captures active weight addresses, matrix coordinates, layer/tensor
//              IDs, and sparsity masks in lockstep, formatting them into high-speed
//              telemetry packets to be streamed out via PCIe DMA.
// ============================================================================

`timescale 1ns/1ps

module weight_tracker
  import asic_config_pkg::*;
(
  input  logic                            clk,
  input  logic                            rst_n,

  // Lockstep synchronization inputs
  input  lockstep_state_t                 lockstep_state_i,
  input  logic                            cluster_step_valid_i,
  input  logic [3:0]                      cluster_id_i,

  // Inference Core PE Weight Ingestion Tap
  input  logic                            weight_active_i,
  input  logic [TENSOR_ID_WIDTH-1:0]      tensor_id_i,
  input  logic [LAYER_ID_WIDTH-1:0]       layer_id_i,
  input  logic [WEIGHT_INDEX_WIDTH-1:0]   row_idx_i,
  input  logic [WEIGHT_INDEX_WIDTH-1:0]   col_idx_i,
  input  logic [GDDR7_ADDR_WIDTH-1:0]     mem_addr_i,
  input  logic [GDDR7_BANK_WIDTH-1:0]     mem_bank_i,
  input  logic [7:0]                      sparsity_mask_i,

  // Real-time Weight Location Stream Output (Ready/Valid handshaking to PCIe DMA)
  output weight_location_pkt_t            weight_pkt_o,
  output logic                            weight_pkt_valid_o,
  input  logic                            weight_pkt_ready_i,

  // Overflow / Drop statistics
  output logic [31:0]                     dropped_pkt_count_o
);

  // --------------------------------------------------------------------------
  // FIFO for Decoupling Live Execution and Telemetry Egress
  // --------------------------------------------------------------------------
  localparam int FIFO_DEPTH = 32;
  weight_location_pkt_t fifo_mem [FIFO_DEPTH-1:0];
  logic [$clog2(FIFO_DEPTH):0] wr_ptr, rd_ptr;
  logic [$clog2(FIFO_DEPTH):0] fifo_count;
  logic fifo_full, fifo_empty;

  assign fifo_full  = (fifo_count == FIFO_DEPTH);
  assign fifo_empty = (fifo_count == 0);

  // --------------------------------------------------------------------------
  // Packet Construction (Cycle-Accurate Lockstep Timestamping)
  // --------------------------------------------------------------------------
  weight_location_pkt_t incoming_pkt;
  always_comb begin
    incoming_pkt.timestamp        = lockstep_state_i.global_cycle_timestamp;
    incoming_pkt.tensor_id        = tensor_id_i;
    incoming_pkt.layer_id         = layer_id_i;
    incoming_pkt.row_index        = row_idx_i;
    incoming_pkt.col_index        = col_idx_i;
    incoming_pkt.physical_address = mem_addr_i;
    incoming_pkt.gddr7_bank       = mem_bank_i;
    incoming_pkt.cluster_id       = cluster_id_i;
    incoming_pkt.sparsity_mask    = sparsity_mask_i;
    incoming_pkt.valid            = weight_active_i && cluster_step_valid_i;
  end

  // --------------------------------------------------------------------------
  // FIFO Push / Pop and Dropped Packet Counting
  // --------------------------------------------------------------------------
  logic push_en, pop_en;
  assign push_en = incoming_pkt.valid && !fifo_full;
  assign pop_en  = !fifo_empty && weight_pkt_ready_i;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      wr_ptr              <= '0;
      rd_ptr              <= '0;
      fifo_count          <= '0;
      dropped_pkt_count_o <= '0;
    end else begin
      // Push operation
      if (push_en) begin
        fifo_mem[wr_ptr[$clog2(FIFO_DEPTH)-1:0]] <= incoming_pkt;
        wr_ptr <= wr_ptr + 1'b1;
      end else if (incoming_pkt.valid && fifo_full) begin
        dropped_pkt_count_o <= dropped_pkt_count_o + 1'b1;
      end

      // Pop operation
      if (pop_en) begin
        rd_ptr <= rd_ptr + 1'b1;
      end

      // Track occupancy
      case ({push_en, pop_en})
        2'b10: fifo_count <= fifo_count + 1'b1;
        2'b01: fifo_count <= fifo_count - 1'b1;
        default: fifo_count <= fifo_count;
      endcase
    end
  end

  // --------------------------------------------------------------------------
  // Stream Outputs
  // --------------------------------------------------------------------------
  assign weight_pkt_o       = fifo_mem[rd_ptr[$clog2(FIFO_DEPTH)-1:0]];
  assign weight_pkt_valid_o = !fifo_empty;

endmodule: weight_tracker
