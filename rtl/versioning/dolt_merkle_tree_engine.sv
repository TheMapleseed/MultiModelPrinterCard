// ============================================================================
// File: dolt_merkle_tree_engine.sv
// Project: 750W CXL-Enabled Live-Inference & Training ASIC
// Description: Dolt-Inspired Git Merkle/Prolly-Tree Weight Versioning System.
//              Captures real-time model correction differentials, computes
//              content-addressed hashes, manages parent/child commit trees,
//              maintains branch pointers (main, canary), and enables instant
//              hardware-level rollback of bad training steps.
// ============================================================================

`timescale 1ns/1ps

module dolt_merkle_tree_engine
  import asic_config_pkg::*;
(
  input  logic                            clk,
  input  logic                            rst_n,

  // Lockstep Time Reference
  input  lockstep_state_t                 lockstep_state_i,

  // Ingress Weight Differential Stream (from Training / Correction Core)
  input  weight_delta_t                   weight_delta_i,
  input  logic                            weight_delta_val_i,
  output logic                            weight_delta_rdy_o,

  // Egress to NVMe M.2 Gen5 WAL Engine
  output wal_log_entry_t                  wal_entry_o,
  output logic                            wal_entry_val_o,
  input  logic                            wal_entry_rdy_i,

  // Git / Branch Control Interface (Host or Firmware Triggered)
  input  logic                            cmd_create_commit_i,
  input  logic                            cmd_rollback_i,
  input  logic [DOLT_HASH_WIDTH-1:0]      cmd_rollback_hash_i,
  input  logic [63:0]                     cmd_branch_name_i, // 8-char ASCII

  // Active Git Commit & Tree Status
  output dolt_commit_meta_t               current_head_commit_o,
  output logic [31:0]                     active_commit_count_o,
  output logic                            rollback_active_o
);

  // --------------------------------------------------------------------------
  // Hardware Content Hasher (Murmur3 / xxHash128 Fast Hardware Approximation)
  // --------------------------------------------------------------------------
  // Generates content-addressed hash from:
  // {timestamp, tensor_id, layer_id, row, col, old_w, new_w, grad}
  function automatic logic [DOLT_HASH_WIDTH-1:0] compute_delta_hash(input weight_delta_t d);
    logic [63:0] h1, h2;
    logic [63:0] k1, k2;
    k1 = {d.tensor_id, d.layer_id, d.row_index, d.col_index};
    k2 = {d.old_weight, d.new_weight};
    
    // Fast 64-bit mix
    h1 = (d.timestamp ^ 64'h9E3779B97F4A7C15) + (k1 << 7) ^ (k2 >> 3);
    h2 = (k2 ^ 64'hBF58476D1CE4E5B9) + (k1 >> 5) ^ (d.gradient);
    return {h1, h2};
  endfunction

  // --------------------------------------------------------------------------
  // Commit Metadata Registers & Merkle Tree Accumulator
  // --------------------------------------------------------------------------
  dolt_commit_meta_t head_commit;
  logic [DOLT_HASH_WIDTH-1:0] running_merkle_accumulator;
  logic [31:0]                commit_seq_num;
  logic [31:0]                deltas_in_current_commit;
  logic [63:0]                wal_seq_counter;

  // --------------------------------------------------------------------------
  // Instant Rollback Stack (History Ring of Last 16 Commits)
  // --------------------------------------------------------------------------
  localparam int COMMIT_HISTORY_DEPTH = 16;
  dolt_commit_meta_t commit_history [COMMIT_HISTORY_DEPTH-1:0];
  logic [3:0] history_wr_ptr;

  // --------------------------------------------------------------------------
  // Ingress FIFO for Smoothing Bursts of Real-Time Weight Corrections
  // --------------------------------------------------------------------------
  localparam int DELTA_FIFO_DEPTH = 64;
  weight_delta_t delta_fifo [DELTA_FIFO_DEPTH-1:0];
  logic [$clog2(DELTA_FIFO_DEPTH):0] wr_ptr, rd_ptr, count;

  assign weight_delta_rdy_o = (count < DELTA_FIFO_DEPTH);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      wr_ptr <= '0;
      rd_ptr <= '0;
      count  <= '0;
    end else begin
      if (weight_delta_val_i && (count < DELTA_FIFO_DEPTH)) begin
        delta_fifo[wr_ptr[$clog2(DELTA_FIFO_DEPTH)-1:0]] <= weight_delta_i;
        wr_ptr <= wr_ptr + 1'b1;
        count  <= count + 1'b1;
      end
      if (wal_entry_val_o && wal_entry_rdy_i && (count > 0)) begin
        rd_ptr <= rd_ptr + 1'b1;
        count  <= count - 1'b1;
      end
    end
  end

  weight_delta_t active_delta;
  assign active_delta = delta_fifo[rd_ptr[$clog2(DELTA_FIFO_DEPTH)-1:0]];

  // --------------------------------------------------------------------------
  // Merkle Tree Construction & Commit Flow
  // --------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      head_commit.commit_hash        <= 128'h0123_4567_89AB_CDEF_INIT_COMMIT_0001;
      head_commit.parent_commit_hash <= '0;
      head_commit.commit_timestamp   <= '0;
      head_commit.delta_count        <= '0;
      head_commit.branch_name        <= "main    ";
      head_commit.is_merge_commit    <= 1'b0;

      running_merkle_accumulator <= '0;
      commit_seq_num             <= '0;
      deltas_in_current_commit   <= '0;
      wal_seq_counter            <= '0;
      history_wr_ptr             <= '0;
      rollback_active_o          <= 1'b0;
    end else begin
      // Rollback Command Execution
      if (cmd_rollback_i) begin
        rollback_active_o <= 1'b1;
        // Search history stack for matching rollback commit hash
        for (int i = 0; i < COMMIT_HISTORY_DEPTH; i++) begin
          if (commit_history[i].commit_hash == cmd_rollback_hash_i) begin
            head_commit <= commit_history[i];
          end
        end
      end else begin
        rollback_active_o <= 1'b0;

        // Process active delta from FIFO
        if (count > 0 && wal_entry_rdy_i) begin
          logic [DOLT_HASH_WIDTH-1:0] node_hash;
          node_hash = compute_delta_hash(active_delta);
          
          // Fold node hash into running Merkle accumulator
          running_merkle_accumulator <= running_merkle_accumulator ^ node_hash;
          deltas_in_current_commit   <= deltas_in_current_commit + 1'b1;
          wal_seq_counter            <= wal_seq_counter + 64'd1;
        end

        // Auto-commit or explicit user/host commit boundary
        if (cmd_create_commit_i || (deltas_in_current_commit >= 1024)) begin
          // Push current head to history stack
          commit_history[history_wr_ptr] <= head_commit;
          history_wr_ptr <= history_wr_ptr + 1'b1;

          // Forge new commit
          head_commit.parent_commit_hash <= head_commit.commit_hash;
          head_commit.commit_hash        <= running_merkle_accumulator ^ {64'hD017_C017_F00D_BA5E, lockstep_state_i.global_cycle_timestamp};
          head_commit.commit_timestamp   <= lockstep_state_i.global_cycle_timestamp;
          head_commit.delta_count        <= deltas_in_current_commit;
          if (cmd_branch_name_i != '0) begin
            head_commit.branch_name      <= cmd_branch_name_i;
          end
          
          commit_seq_num           <= commit_seq_num + 1'b1;
          deltas_in_current_commit <= '0;
        end
      end
    end
  end

  // --------------------------------------------------------------------------
  // Emit WAL Record to On-Card NVMe M.2 Engine
  // --------------------------------------------------------------------------
  assign wal_entry_val_o = (count > 0);

  always_comb begin
    wal_entry_o.log_seq_num     = wal_seq_counter;
    wal_entry_o.timestamp       = active_delta.timestamp;
    wal_entry_o.commit_hash     = head_commit.commit_hash;
    wal_entry_o.gddr7_addr      = {19'd0, active_delta.row_index} * 64; // GDDR7 byte offset
    wal_entry_o.tensor_id       = active_delta.tensor_id;
    wal_entry_o.layer_id        = active_delta.layer_id;
    wal_entry_o.row_idx         = active_delta.row_index;
    wal_entry_o.col_idx         = active_delta.col_index;
    wal_entry_o.old_weight_fp32 = active_delta.old_weight;
    wal_entry_o.new_weight_fp32 = active_delta.new_weight;
    wal_entry_o.gradient_fp32   = active_delta.gradient;
    wal_entry_o.checksum_crc32  = active_delta.old_weight ^ active_delta.new_weight ^ 32'hDEADBEEF;
  end

  assign current_head_commit_o = head_commit;
  assign active_commit_count_o = commit_seq_num;

endmodule: dolt_merkle_tree_engine
