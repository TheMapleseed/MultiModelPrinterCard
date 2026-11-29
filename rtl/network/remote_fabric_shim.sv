// ============================================================================
// File: remote_fabric_shim.sv
// Project: 750W CXL-Enabled Live-Inference & Training ASIC
// Description: Remote Network RDMA Fabric & CPU/APU Interconnect Shim.
//              Allows a remote server across an Ultra Ethernet / RoCEv2 network,
//              or a local host CPU / APU over CXL, to act as the Writer Model,
//              synthesizing weights from scratch and streaming live patches to
//              the Target GPU card.
// ============================================================================

`timescale 1ns/1ps

module remote_fabric_shim
  import asic_config_pkg::*;
(
  input  logic                            clk_net,        // 1.0 GHz Network/Fabric Clock
  input  logic                            rst_n,

  // Link Selection (Network RDMA vs Host CPU/APU)
  input  writer_link_mode_e               writer_link_sel_i,

  // Remote Network RDMA Physical Streaming Interface (e.g. 400G/800G MAC or CXL Fabric)
  input  logic                            net_rx_val_i,
  output logic                            net_rx_rdy_o,
  input  logic [511:0]                    net_rx_data_i,
  input  logic                            net_rx_sop_i,
  input  logic                            net_rx_eop_i,

  output logic                            net_tx_val_o,
  input  logic                            net_tx_rdy_i,
  output logic [511:0]                    net_tx_data_o,
  output logic                            net_tx_sop_o,
  output logic                            net_tx_eop_o,

  // Local Weight Telemetry to stream to Remote Writer
  input  weight_location_pkt_t            local_weight_tap_i,
  input  logic                            local_weight_tap_val_i,

  // Live Model Patch Command Output (routed to Live Model Patch Engine)
  output weight_patch_cmd_t               net_patch_cmd_o,
  output logic                            net_patch_cmd_val_o,
  input  logic                            net_patch_cmd_rdy_i
);

  assign net_rx_rdy_o = net_patch_cmd_rdy_i;

  // --------------------------------------------------------------------------
  // Network Packet Demultiplexer: Unpacks Ingress Remote Weight Patch Commands
  // --------------------------------------------------------------------------
  always_ff @(posedge clk_net or negedge rst_n) begin
    if (!rst_n) begin
      net_patch_cmd_o     <= '0;
      net_patch_cmd_val_o <= 1'b0;
    end else begin
      net_patch_cmd_val_o <= 1'b0;

      if (net_rx_val_i && (writer_link_sel_i == WRITER_LINK_NETWORK_RDMA ||
                           writer_link_sel_i == WRITER_LINK_HOST_CPU_APU)) begin
        // RoCEv2 / Fabric payload unpack
        net_patch_cmd_o.timestamp           <= net_rx_data_i[63:0];
        net_patch_cmd_o.apply_at_epoch_edge <= net_rx_data_i[64];
        net_patch_cmd_o.target_cluster_mask <= net_rx_data_i[80:65];
        net_patch_cmd_o.tensor_id           <= net_rx_data_i[96:81];
        net_patch_cmd_o.layer_id            <= net_rx_data_i[112:97];
        net_patch_cmd_o.row_index           <= net_rx_data_i[128:113];
        net_patch_cmd_o.col_index           <= net_rx_data_i[144:129];
        net_patch_cmd_o.gddr7_physical_addr <= net_rx_data_i[179:145];
        net_patch_cmd_o.new_weight_fp32     <= net_rx_data_i[211:180];
        net_patch_cmd_o.old_weight_verify   <= net_rx_data_i[243:212];
        net_patch_cmd_o.dolt_commit_hash    <= net_rx_data_i[371:244];
        net_patch_cmd_o.valid               <= 1'b1;
        net_patch_cmd_val_o                 <= 1'b1;
      end
    end
  end

  // --------------------------------------------------------------------------
  // Network Packet Multiplexer: Encapsulates Live Weight Telemetry into RDMA Frames
  // --------------------------------------------------------------------------
  always_ff @(posedge clk_net or negedge rst_n) begin
    if (!rst_n) begin
      net_tx_val_o  <= 1'b0;
      net_tx_data_o <= '0;
      net_tx_sop_o  <= 1'b0;
      net_tx_eop_o  <= 1'b0;
    end else begin
      if (local_weight_tap_val_i && net_tx_rdy_i &&
         (writer_link_sel_i == WRITER_LINK_NETWORK_RDMA)) begin
        net_tx_val_o  <= 1'b1;
        net_tx_sop_o  <= 1'b1;
        net_tx_eop_o  <= 1'b1;
        net_tx_data_o <= {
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
      end else begin
        net_tx_val_o <= 1'b0;
        net_tx_sop_o <= 1'b0;
        net_tx_eop_o <= 1'b0;
      end
    end
  end

endmodule: remote_fabric_shim
