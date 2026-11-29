// ============================================================================
// File: inter_card_bridge_controller.sv
// Project: 750W CXL-Enabled Live-Inference & Training ASIC
// Description: Top High-Bandwidth Inter-Card Bridge (X-Bridge) Controller (~200 GB/s).
//              Directly links two identical accelerator cards over a top-edge PCB bridge.
//              Enables Card B (Writer GPU) to receive Card A's live weight telemetry,
//              synthesize Card A's model from scratch, and live-edit weights in Card A's
//              GDDR7 RAM in lockstep while Card A is running.
// ============================================================================

`timescale 1ns/1ps

module inter_card_bridge_controller
  import asic_config_pkg::*;
(
  input  logic                            clk_bridge,     // 1.25 GHz Top Bridge Clock
  input  logic                            rst_n,

  // Card Role Configuration
  input  card_role_e                      card_role_i,

  // Lockstep Reference & Multi-Card Genlock
  input  lockstep_state_t                 lockstep_state_i,
  output logic                            bridge_sync_pulse_o,
  input  logic                            ext_sync_pulse_i,

  // Internal Egress Port: Live Weight Telemetry (Target -> Writer)
  input  weight_location_pkt_t            local_weight_tap_i,
  input  logic                            local_weight_tap_val_i,

  // Internal Ingress Port: Received Remote Weight Telemetry (available to Writer GPU)
  output weight_location_pkt_t            remote_weight_tap_o,
  output logic                            remote_weight_tap_val_o,

  // Internal Egress Port: Live Model Patch Commands (Writer -> Target)
  input  weight_patch_cmd_t               local_patch_cmd_i,
  input  logic                            local_patch_cmd_val_i,
  output logic                            local_patch_cmd_rdy_o,

  // Internal Ingress Port: Received Weight Patch Commands (Target executes)
  output weight_patch_cmd_t               remote_patch_cmd_o,
  output logic                            remote_patch_cmd_val_o,
  input  logic                            remote_patch_cmd_rdy_i,

  // Physical Top High-Bandwidth Bridge Connector (Differential Lanes, 512-bit)
  output logic                            bridge_tx_val_o,
  input  logic                            bridge_tx_rdy_i,
  output logic [TOP_BRIDGE_DATA_WIDTH-1:0] bridge_tx_flit_o,
  output logic [1:0]                      bridge_tx_type_o, // 0=Telemetry, 1=Patch, 2=Sync

  input  logic                            bridge_rx_val_i,
  output logic                            bridge_rx_rdy_o,
  input  logic [TOP_BRIDGE_DATA_WIDTH-1:0] bridge_rx_flit_i,
  input  logic [1:0]                      bridge_rx_type_i
);

  // --------------------------------------------------------------------------
  // Multi-Card Lockstep Genlock Routing
  // --------------------------------------------------------------------------
  // If Writer GPU: broadcast sync pulse to Target GPU.
  // If Target GPU: receive sync pulse from Writer GPU.
  always_ff @(posedge clk_bridge or negedge rst_n) begin
    if (!rst_n) begin
      bridge_sync_pulse_o <= 1'b0;
    end else begin
      if (card_role_i == CARD_ROLE_TARGET) begin
        bridge_sync_pulse_o <= (bridge_rx_val_i && (bridge_rx_type_i == 2'b10));
      end else begin
        bridge_sync_pulse_o <= ext_sync_pulse_i;
      end
    end
  end

  // --------------------------------------------------------------------------
  // Transmitter Multiplexer (Card A transmits telemetry; Card B transmits patches)
  // --------------------------------------------------------------------------
  always_comb begin
    local_patch_cmd_rdy_o = 1'b0;
    bridge_tx_val_o       = 1'b0;
    bridge_tx_flit_o      = '0;
    bridge_tx_type_o      = 2'b00;

    if (card_role_i == CARD_ROLE_WRITER) begin
      // Writer GPU transmits weight patch / synthesis commands to Target GPU
      local_patch_cmd_rdy_o = bridge_tx_rdy_i;
      if (local_patch_cmd_val_i) begin
        bridge_tx_val_o  = 1'b1;
        bridge_tx_type_o = 2'b01; // Patch type
        bridge_tx_flit_o = {
          119'd0,
          local_patch_cmd_i.dolt_commit_hash,
          local_patch_cmd_i.old_weight_verify,
          local_patch_cmd_i.new_weight_fp32,
          local_patch_cmd_i.gddr7_physical_addr,
          local_patch_cmd_i.col_index,
          local_patch_cmd_i.row_index,
          local_patch_cmd_i.layer_id,
          local_patch_cmd_i.tensor_id,
          local_patch_cmd_i.target_cluster_mask,
          local_patch_cmd_i.apply_at_epoch_edge,
          local_patch_cmd_i.timestamp
        };
      end
    end else begin
      // Target GPU transmits live weight location stream to Writer GPU
      if (local_weight_tap_val_i) begin
        bridge_tx_val_o  = 1'b1;
        bridge_tx_type_o = 2'b00; // Telemetry type
        bridge_tx_flit_o = {
          346'd0,
          local_weight_tap_i.sparsity_mask,
          local_weight_tap_i.cluster_id,
          local_weight_tap_i.gddr7_bank,
          local_weight_tap_i.physical_address,
          local_weight_tap_i.col_index,
          local_weight_tap_i.row_index,
          local_weight_tap_i.layer_id,
          local_weight_tap_i.tensor_id,
          local_weight_tap_i.timestamp
        };
      end
    end
  end

  // --------------------------------------------------------------------------
  // Receiver Demultiplexer
  // --------------------------------------------------------------------------
  assign bridge_rx_rdy_o = (card_role_i == CARD_ROLE_TARGET) ? remote_patch_cmd_rdy_i : 1'b1;

  always_ff @(posedge clk_bridge or negedge rst_n) begin
    if (!rst_n) begin
      remote_weight_tap_o     <= '0;
      remote_weight_tap_val_o <= 1'b0;
      remote_patch_cmd_o      <= '0;
      remote_patch_cmd_val_o  <= 1'b0;
    end else begin
      remote_weight_tap_val_o <= 1'b0;
      remote_patch_cmd_val_o  <= 1'b0;

      if (bridge_rx_val_i) begin
        if (bridge_rx_type_i == 2'b00) begin
          // Telemetry packet unpacked for Writer GPU
          remote_weight_tap_o.timestamp        <= bridge_rx_flit_i[63:0];
          remote_weight_tap_o.tensor_id        <= bridge_rx_flit_i[71:64];
          remote_weight_tap_o.layer_id         <= bridge_rx_flit_i[81:72];
          remote_weight_tap_o.row_index        <= bridge_rx_flit_i[97:82];
          remote_weight_tap_o.col_index        <= bridge_rx_flit_i[113:98];
          remote_weight_tap_o.physical_address <= bridge_rx_flit_i[148:114];
          remote_weight_tap_o.gddr7_bank       <= bridge_rx_flit_i[153:149];
          remote_weight_tap_o.cluster_id       <= bridge_rx_flit_i[157:154];
          remote_weight_tap_o.sparsity_mask    <= bridge_rx_flit_i[165:158];
          remote_weight_tap_o.valid            <= 1'b1;
          remote_weight_tap_val_o              <= 1'b1;
        end else if (bridge_rx_type_i == 2'b01) begin
          // Patch packet unpacked for Target GPU
          remote_patch_cmd_o.timestamp           <= bridge_rx_flit_i[63:0];
          remote_patch_cmd_o.apply_at_epoch_edge <= bridge_rx_flit_i[64];
          remote_patch_cmd_o.target_cluster_mask <= bridge_rx_flit_i[80:65];
          remote_patch_cmd_o.tensor_id           <= bridge_rx_flit_i[96:81];
          remote_patch_cmd_o.layer_id            <= bridge_rx_flit_i[112:97];
          remote_patch_cmd_o.row_index           <= bridge_rx_flit_i[128:113];
          remote_patch_cmd_o.col_index           <= bridge_rx_flit_i[144:129];
          remote_patch_cmd_o.gddr7_physical_addr <= bridge_rx_flit_i[179:145];
          remote_patch_cmd_o.new_weight_fp32     <= bridge_rx_flit_i[211:180];
          remote_patch_cmd_o.old_weight_verify   <= bridge_rx_flit_i[243:212];
          remote_patch_cmd_o.dolt_commit_hash    <= bridge_rx_flit_i[371:244];
          remote_patch_cmd_o.valid               <= 1'b1;
          remote_patch_cmd_val_o                 <= 1'b1;
        end
      end
    end
  end

endmodule: inter_card_bridge_controller
