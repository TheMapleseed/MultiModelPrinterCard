// ============================================================================
// File: live_model_patch_engine.sv
// Project: 750W CXL-Enabled Live-Inference & Training ASIC
// Description: Live Model Hot-Patch & Weight Surgery Engine.
//              Applies real-time weight modifications received from the Writer GPU
//              (via Top High-Bandwidth Bridge, Network RDMA, or Host CPU/APU)
//              directly into on-card GDDR7 RAM without halting live inference.
//              Synchronizes updates at lockstep epoch boundaries and logs to Dolt/WAL.
// ============================================================================

`timescale 1ns/1ps

module live_model_patch_engine
  import asic_config_pkg::*;
(
  input  logic                            clk,
  input  logic                            rst_n,

  // Lockstep Reference
  input  lockstep_state_t                 lockstep_state_i,
  input  logic                            cluster_step_valid_i,

  // Ingress Port 0: Patches from Top High-Bandwidth Bridge (Card B GPU)
  input  weight_patch_cmd_t               bridge_patch_cmd_i,
  input  logic                            bridge_patch_cmd_val_i,
  output logic                            bridge_patch_cmd_rdy_o,

  // Ingress Port 1: Patches from Remote Network RDMA / Host CPU/APU
  input  weight_patch_cmd_t               net_patch_cmd_i,
  input  logic                            net_patch_cmd_val_i,
  output logic                            net_patch_cmd_rdy_o,

  // Port to Local GDDR7 Memory Controller for Atomic Weight Overwrite
  output logic                            gddr7_patch_req_val_o,
  input  logic                            gddr7_patch_req_rdy_i,
  output logic [GDDR7_ADDR_WIDTH-1:0]     gddr7_patch_req_addr_o,
  output logic                            gddr7_patch_req_we_o,
  output logic [255:0]                    gddr7_patch_req_wdata_o,

  // Forward Patch to Dolt Git Engine & On-Board NVMe WAL
  output weight_delta_t                   patch_delta_o,
  output logic                            patch_delta_val_o,
  input  logic                            patch_delta_rdy_i,

  // Telemetry Statistics
  output logic [31:0]                     total_live_patches_applied_o
);

  // --------------------------------------------------------------------------
  // Ingress Arbiter: Priority given to Top High-Bandwidth Bridge, then Network
  // --------------------------------------------------------------------------
  weight_patch_cmd_t active_patch;
  logic              active_patch_val;

  always_comb begin
    bridge_patch_cmd_rdy_o = 1'b0;
    net_patch_cmd_rdy_o    = 1'b0;

    if (bridge_patch_cmd_val_i) begin
      active_patch           = bridge_patch_cmd_i;
      active_patch_val       = 1'b1;
      bridge_patch_cmd_rdy_o = gddr7_patch_req_rdy_i && patch_delta_rdy_i;
    end else if (net_patch_cmd_val_i) begin
      active_patch           = net_patch_cmd_i;
      active_patch_val       = 1'b1;
      net_patch_cmd_rdy_o    = gddr7_patch_req_rdy_i && patch_delta_rdy_i;
    end else begin
      active_patch           = '0;
      active_patch_val       = 1'b0;
    end
  end

  // --------------------------------------------------------------------------
  // Epoch Boundary Detection for Non-Intrusive Live Model Surgery
  // --------------------------------------------------------------------------
  // Checks if the cycle counter is at the epoch boundary (last cycle of epoch)
  logic epoch_boundary;
  assign epoch_boundary = (lockstep_state_i.global_cycle_timestamp[7:0] == 8'h00);

  logic can_apply;
  assign can_apply = active_patch_val && (!active_patch.apply_at_epoch_edge || epoch_boundary);

  // --------------------------------------------------------------------------
  // Apply Weight Modification into Local GDDR7 Memory
  // --------------------------------------------------------------------------
  logic [31:0] patches_applied;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      gddr7_patch_req_val_o   <= 1'b0;
      gddr7_patch_req_addr_o  <= '0;
      gddr7_patch_req_we_o    <= 1'b0;
      gddr7_patch_req_wdata_o <= '0;
      patch_delta_val_o       <= 1'b0;
      patch_delta_o           <= '0;
      patches_applied         <= '0;
    end else begin
      if (can_apply && gddr7_patch_req_rdy_i && patch_delta_rdy_i) begin
        // Issue write to GDDR7
        gddr7_patch_req_val_o   <= 1'b1;
        gddr7_patch_req_we_o    <= 1'b1;
        gddr7_patch_req_addr_o  <= active_patch.gddr7_physical_addr;
        // Pack 32-bit float into 256-bit DRAM word
        gddr7_patch_req_wdata_o <= {8{active_patch.new_weight_fp32}};

        // Formulate delta for Dolt Versioning and NVMe WAL
        patch_delta_val_o        <= 1'b1;
        patch_delta_o.timestamp  <= lockstep_state_i.global_cycle_timestamp;
        patch_delta_o.tensor_id  <= active_patch.tensor_id;
        patch_delta_o.layer_id   <= active_patch.layer_id;
        patch_delta_o.row_index  <= active_patch.row_index;
        patch_delta_o.col_index  <= active_patch.col_index;
        patch_delta_o.old_weight <= active_patch.old_weight_verify;
        patch_delta_o.new_weight <= active_patch.new_weight_fp32;
        patch_delta_o.gradient   <= active_patch.old_weight_verify ^ active_patch.new_weight_fp32;
        patch_delta_o.node_hash  <= active_patch.dolt_commit_hash;
        patch_delta_o.valid      <= 1'b1;

        patches_applied <= patches_applied + 1'b1;
      end else begin
        gddr7_patch_req_val_o <= 1'b0;
        patch_delta_val_o     <= 1'b0;
      end
    end
  end

  assign total_live_patches_applied_o = patches_applied;

endmodule: live_model_patch_engine
