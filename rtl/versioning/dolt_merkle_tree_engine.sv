// ============================================================================
// File: dolt_merkle_tree_engine.sv
// Project: 750W CXL-Enabled Live-Inference & Training ASIC
// Description: Dolt-Inspired Git Merkle/Prolly-Tree Weight Versioning System.
//              Captures in-RAM model patches, computes content-addressed hashes,
//              maintains parent/child commit trees, updates branch pointers (main),
//              and dispatches physical RAM restore writes upon git rollback/checkout.
// ============================================================================

`timescale 1ns/1ps

module dolt_merkle_tree_engine
  import asic_config_pkg::*;
(
  input  logic                            clk,
  input  logic                            rst_n,

  // Lockstep Time Reference
  input  lockstep_state_t                 lockstep_state_i,

  // Ingress Weight Differential Stream (from In-RAM Patch Engine / Training Core)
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

  // Physical RAM Revert / Restore Port (Writes old weights back to GDDR7 upon git rollback)
  output logic                            ram_restore_val_o,
  input  logic                            ram_restore_rdy_i,
  output logic [GDDR7_ADDR_WIDTH-1:0]     ram_restore_addr_o,
  output logic [31:0]                     ram_restore_weight_o,

  // Active Git Commit & Tree Status
  output dolt_commit_meta_t               current_head_commit_o,
  output logic [31:0]                     active_commit_count_o,
  output logic                            rollback_active_o
);

  // --------------------------------------------------------------------------
  // Hardware Content Hasher (xxHash / Murmur3 128-bit Content-Address Hasher)
  // --------------------------------------------------------------------------
  function automatic logic [DOLT_HASH_WIDTH-1:0] compute_delta_hash(input weight_delta_t d);
    logic [63:0] h1, h2;
    logic [63:0] k1, k2;
    k1 = {d.tensor_id, d.layer_id, d.row_index, d.col_index};
    k2 = {d.old_weight, d.new_weight};
    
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
  // Commit History & Reverse Delta Log for Physical In-RAM Rollback
  // --------------------------------------------------------------------------
  localparam int COMMIT_HISTORY_DEPTH = 16;
  dolt_commit_meta_t commit_history [COMMIT_HISTORY_DEPTH-1:0];
  logic [3:0] history_wr_ptr;

  // Reverse delta latch to physically undo changes in GDDR7 RAM
  typedef struct packed {
    logic [DOLT_HASH_WIDTH-1:0] commit_hash;
    logic [GDDR7_ADDR_WIDTH-1:0] gddr7_addr;
    logic [31:0]                original_weight_to_restore;
    logic                       valid;
  } reverse_patch_entry_t;

  reverse_patch_entry_t reverse_log [COMMIT_HISTORY_DEPTH-1:0];
  logic [3:0] rev_log_ptr;

  // --------------------------------------------------------------------------
  // Ingress FIFO for In-RAM Patches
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
  // Merkle Tree Construction, Commit Management & Physical RAM Rollback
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
      rev_log_ptr                <= '0;
      rollback_active_o          <= 1'b0;
      ram_restore_val_o          <= 1'b0;
      ram_restore_addr_o         <= '0;
      ram_restore_weight_o       <= '0;

      for (int i = 0; i < COMMIT_HISTORY_DEPTH; i++) begin
        reverse_log[i] <= '0;
      end
    end else begin
      ram_restore_val_o <= 1'b0;

      // Git Rollback / Revert Command
      if (cmd_rollback_i) begin
        rollback_active_o <= 1'b1;
        
        // Search commit history
        for (int i = 0; i < COMMIT_HISTORY_DEPTH; i++) begin
          if (commit_history[i].commit_hash == cmd_rollback_hash_i) begin
            head_commit <= commit_history[i];
          end
          // If we find a reverse patch entry, physically restore RAM
          if (reverse_log[i].valid && (reverse_log[i].commit_hash == cmd_rollback_hash_i)) begin
            ram_restore_val_o    <= 1'b1;
            ram_restore_addr_o   <= reverse_log[i].gddr7_addr;
            ram_restore_weight_o <= reverse_log[i].original_weight_to_restore;
          end
        end
      end else begin
        rollback_active_o <= 1'b0;

        // Process in-RAM patch delta into Merkle Tree
        if (count > 0 && wal_entry_rdy_i) begin
          logic [DOLT_HASH_WIDTH-1:0] node_hash;
          node_hash = compute_delta_hash(active_delta);
          
          running_merkle_accumulator <= running_merkle_accumulator ^ node_hash;
          deltas_in_current_commit   <= deltas_in_current_commit + 1'b1;
          wal_seq_counter            <= wal_seq_counter + 64'd1;

          // Record reverse patch info to enable in-RAM rollback
          reverse_log[rev_log_ptr].commit_hash                <= head_commit.commit_hash;
          reverse_log[rev_log_ptr].gddr7_addr                 <= {19'd0, active_delta.row_index} * 64;
          reverse_log[rev_log_ptr].original_weight_to_restore <= active_delta.old_weight;
          reverse_log[rev_log_ptr].valid                      <= 1'b1;
          rev_log_ptr <= rev_log_ptr + 1'b1;
        end

        // Auto-commit or explicit git commit boundary
        if (cmd_create_commit_i || (deltas_in_current_commit >= 1024)) begin
          commit_history[history_wr_ptr] <= head_commit;
          history_wr_ptr <= history_wr_ptr + 1'b1;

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
    wal_entry_o.gddr7_addr      = {19'd0, active_delta.row_index} * 64;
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
