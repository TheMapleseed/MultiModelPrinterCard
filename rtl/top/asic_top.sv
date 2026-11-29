// ============================================================================
// File: asic_top.sv
// Project: 750W CXL-Enabled Live-Inference & Training ASIC
// Description: Top-Level ASIC SoC with Multi-Card Meta-Model Architecture:
//              - Card Role Configuration: Target Model vs Writer / Architect GPU
//              - Top High-Bandwidth Inter-Card Bridge (~200 GB/s direct link)
//              - Remote Network RDMA Fabric Shim (RoCEv2 / Ultra Ethernet)
//              - Live Model Hot-Patch Engine for real-time weight surgery
//              - CXL 3.0 (CXL.io, CXL.cache, CXL.mem) with Direct Local RAM DMA
//              - On-Card M.2 NVMe Gen5 x4 Write-Ahead Logging (WAL) Engine
//              - Dolt Git-Style Content-Addressed Merkle/Prolly Tree Versioning
//              - 32GB GDDR7 PAM3 Multi-Port Memory Controller
//              - 750W 24-Phase Zero-Droop PDN & Thermal Telemetry
// ============================================================================

`timescale 1ns/1ps

module asic_top
  import asic_config_pkg::*;
(
  // Primary Clocks and Resets
  input  logic                            clk_sys,        // 1.4 GHz Compute System Clock
  input  logic                            clk_cxl,        // 1.0 GHz CXL / PCIe Clock
  input  logic                            clk_bridge,     // 1.25 GHz Top Bridge Clock
  input  logic                            clk_nvme,       // 1.0 GHz On-Board M.2 NVMe Clock
  input  logic                            rst_n,

  // Multi-Card Role & Interconnect Configuration
  input  card_role_e                      card_role_i,      // TARGET vs WRITER
  input  writer_link_mode_e               writer_link_sel_i,// TOP_BRIDGE vs NETWORK vs APU

  // External Multi-Card Lockstep Genlock Pin
  input  logic                            ext_sync_pulse,
  input  logic                            lockstep_en,

  // Physical CXL 3.0 Port (512-bit Flits to Host / CXL Fabric)
  input  logic                            cxl_rx_val_i,
  output logic                            cxl_rx_rdy_o,
  input  logic [CXL_DATA_WIDTH-1:0]       cxl_rx_flit_i,
  input  cxl_protocol_mode_e              cxl_rx_proto_i,

  output logic                            cxl_tx_val_o,
  input  logic                            cxl_tx_rdy_i,
  output logic [CXL_DATA_WIDTH-1:0]       cxl_tx_flit_o,
  output cxl_protocol_mode_e              cxl_tx_proto_o,

  // Direct On-Card DMA Control Descriptor (from Host or Embedded Firmware)
  input  direct_dma_desc_t                dma_desc_i,
  output logic                            dma_busy_o,
  output logic                            dma_complete_irq_o,

  // Physical Top High-Bandwidth Inter-Card Bridge Connector (~200 GB/s)
  output logic                            bridge_tx_val_o,
  input  logic                            bridge_tx_rdy_i,
  output logic [TOP_BRIDGE_DATA_WIDTH-1:0] bridge_tx_flit_o,
  output logic [1:0]                      bridge_tx_type_o,

  input  logic                            bridge_rx_val_i,
  output logic                            bridge_rx_rdy_o,
  input  logic [TOP_BRIDGE_DATA_WIDTH-1:0] bridge_rx_flit_i,
  input  logic [1:0]                      bridge_rx_type_i,

  // Physical Network RDMA Streaming Interface (e.g., 400G/800G Ultra Ethernet / RoCEv2)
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

  // On-Board M.2 NVMe Gen5 x4 Physical Interface
  output logic                            nvme_tx_val_o,
  input  logic                            nvme_tx_rdy_i,
  output logic [NVME_DATA_WIDTH-1:0]      nvme_tx_data_o,
  output logic [63:0]                     nvme_tx_lba_o,
  output logic                            nvme_tx_last_o,
  output logic                            nvme_drive_ready_o,

  // Dolt Git Engine Host Commands (Commit, Branch, Rollback)
  input  logic                            dolt_cmd_commit_i,
  input  logic                            dolt_cmd_rollback_i,
  input  logic [DOLT_HASH_WIDTH-1:0]      dolt_cmd_rollback_hash_i,
  input  logic [63:0]                     dolt_cmd_branch_name_i,
  output dolt_commit_meta_t               dolt_current_commit_o,
  output logic [31:0]                     dolt_commit_count_o,

  // Writer Mode Direct Model Synthesis Port (When configured as CARD_ROLE_WRITER)
  input  weight_patch_cmd_t               writer_synth_patch_i,
  input  logic                            writer_synth_patch_val_i,
  output logic                            writer_synth_patch_rdy_o,

  // GDDR7 Memory Channel PHY Interface (PAM3 Digital Symbol Interface)
  output logic [GDDR7_PSEUDO_CHANNELS-1:0][GDDR7_DATA_WIDTH_PIN-1:0][1:0] tx_pam3_symbols_o,
  output logic [GDDR7_PSEUDO_CHANNELS-1:0]                                tx_ck_p_o,
  output logic [GDDR7_PSEUDO_CHANNELS-1:0]                                tx_ck_n_o,
  input  logic [GDDR7_PSEUDO_CHANNELS-1:0][GDDR7_DATA_WIDTH_PIN-1:0][1:0] rx_pam3_symbols_i,
  input  logic [GDDR7_PSEUDO_CHANNELS-1:0]                                phy_ready_i,

  // Mixed-Signal 750W AMS Telemetry Inputs (from power_thermal_monitor.vams)
  input  ams_power_telemetry_t            ams_telemetry_i,
  output logic [3:0]                      active_clusters_o,
  output logic                            training_mode_active_o,
  output logic                            lockstep_throttled_o,

  // Live Real-Time Weight Location Telemetry Tap
  output weight_location_pkt_t            live_weight_tap_o,
  output logic                            live_weight_tap_val_o,

  // Debug & Status Outputs
  output lockstep_state_t                 lockstep_state_o,
  output logic [NUM_COMPUTE_CLUSTERS-1:0] cluster_busy_o,
  output logic [31:0]                     total_live_patches_applied_o
);

  // --------------------------------------------------------------------------
  // Interconnect Signals & Wires
  // --------------------------------------------------------------------------
  lockstep_state_t                 lockstep_state;
  logic                            cluster_step_valid;
  logic [NUM_COMPUTE_CLUSTERS-1:0] cluster_barrier_req;
  logic [NUM_COMPUTE_CLUSTERS-1:0] cluster_barrier_ack;
  logic                            effective_sync_pulse;

  // Job and Model Correction Control
  logic                            job_start;
  logic                            mode_training_corr_en;
  logic [TENSOR_ID_WIDTH-1:0]      cfg_tensor_id;
  logic [LAYER_ID_WIDTH-1:0]       cfg_layer_id;
  logic [WEIGHT_INDEX_WIDTH-1:0]   cfg_matrix_m;
  logic [WEIGHT_INDEX_WIDTH-1:0]   cfg_matrix_k;
  logic [WEIGHT_INDEX_WIDTH-1:0]   cfg_matrix_n;
  logic [GDDR7_ADDR_WIDTH-1:0]     cfg_weight_base_addr;

  // GDDR7 Multi-Port Interconnect
  logic [NUM_COMPUTE_CLUSTERS-1:0]                       cluster_mem_req_val;
  logic [NUM_COMPUTE_CLUSTERS-1:0]                       cluster_mem_req_rdy;
  logic [NUM_COMPUTE_CLUSTERS-1:0][GDDR7_ADDR_WIDTH-1:0] cluster_mem_req_addr;
  logic [NUM_COMPUTE_CLUSTERS-1:0]                       cluster_mem_req_we;
  logic [NUM_COMPUTE_CLUSTERS-1:0][255:0]                cluster_mem_req_wdata;
  logic [NUM_COMPUTE_CLUSTERS-1:0]                       cluster_mem_resp_val;
  logic [NUM_COMPUTE_CLUSTERS-1:0][255:0]                cluster_mem_resp_data;

  // CXL.mem Direct Interface to GDDR7
  logic                            cxl_mem_req_val;
  logic                            cxl_mem_req_rdy;
  logic [GDDR7_ADDR_WIDTH-1:0]     cxl_mem_req_addr;
  logic                            cxl_mem_req_we;
  logic [255:0]                    cxl_mem_req_wdata;
  logic                            cxl_mem_resp_val;
  logic [255:0]                    cxl_mem_resp_rdata;

  // Direct On-Card DMA Port to GDDR7
  logic                            dma_local_ram_req_val;
  logic                            dma_local_ram_req_rdy;
  logic [GDDR7_ADDR_WIDTH-1:0]     dma_local_ram_req_addr;
  logic                            dma_local_ram_req_we;
  logic [255:0]                    dma_local_ram_req_wdata;
  logic                            dma_local_ram_resp_val;
  logic [255:0]                    dma_local_ram_resp_rdata;

  // NVMe Checkpointing DMA Port to GDDR7
  logic                            nvme_dma_req_val;
  logic                            nvme_dma_req_rdy;
  logic [GDDR7_ADDR_WIDTH-1:0]     nvme_dma_req_addr;
  logic                            nvme_dma_req_we;
  logic [255:0]                    nvme_dma_wdata;
  logic                            nvme_dma_resp_val;
  logic [255:0]                    nvme_dma_rdata;

  // Live Model Patch Port to GDDR7
  logic                            patch_mem_req_val;
  logic                            patch_mem_req_rdy;
  logic [GDDR7_ADDR_WIDTH-1:0]     patch_mem_req_addr;
  logic                            patch_mem_req_we;
  logic [255:0]                    patch_mem_req_wdata;

  // Dolt Git RAM Rollback Restore Signals
  logic                            ram_restore_val;
  logic                            ram_restore_rdy;
  logic [GDDR7_ADDR_WIDTH-1:0]     ram_restore_addr;
  logic [31:0]                     ram_restore_weight;

  // Muxed Physical RAM Write Port (Live Patch vs Git Rollback Restore)
  logic                            effective_ram_patch_val;
  logic                            effective_ram_patch_rdy;
  logic [GDDR7_ADDR_WIDTH-1:0]     effective_ram_patch_addr;
  logic                            effective_ram_patch_we;
  logic [255:0]                    effective_ram_patch_wdata;

  always_comb begin
    patch_mem_req_rdy = 1'b0;
    ram_restore_rdy   = 1'b0;

    if (ram_restore_val) begin
      // Git rollback physically restores previous weight in GDDR7 RAM
      effective_ram_patch_val   = 1'b1;
      effective_ram_patch_addr  = ram_restore_addr;
      effective_ram_patch_we    = 1'b1;
      effective_ram_patch_wdata = {8{ram_restore_weight}};
      ram_restore_rdy           = effective_ram_patch_rdy;
    end else begin
      // Live patch mutates GDDR7 RAM in place
      effective_ram_patch_val   = patch_mem_req_val;
      effective_ram_patch_addr  = patch_mem_req_addr;
      effective_ram_patch_we    = patch_mem_req_we;
      effective_ram_patch_wdata = patch_mem_req_wdata;
      patch_mem_req_rdy         = effective_ram_patch_rdy;
    end
  end

  // Weight Location Telemetry
  weight_location_pkt_t            cluster_weight_pkt [NUM_COMPUTE_CLUSTERS-1:0];
  logic [NUM_COMPUTE_CLUSTERS-1:0] cluster_weight_val;
  logic [NUM_COMPUTE_CLUSTERS-1:0] cluster_weight_rdy;

  // Weight Differential Stream (Cluster -> Dolt Merkle Engine)
  weight_delta_t                   cluster_delta [NUM_COMPUTE_CLUSTERS-1:0];
  logic [NUM_COMPUTE_CLUSTERS-1:0] cluster_delta_val;
  logic [NUM_COMPUTE_CLUSTERS-1:0] cluster_delta_rdy;

  // Live Patch Stream (Patch Engine -> Dolt Merkle Engine)
  weight_delta_t                   patch_engine_delta;
  logic                            patch_engine_delta_val;
  logic                            patch_engine_delta_rdy;

  // Bridge & Network Patch Commands
  weight_patch_cmd_t               bridge_rx_patch_cmd;
  logic                            bridge_rx_patch_val;
  logic                            bridge_rx_patch_rdy;

  weight_patch_cmd_t               net_rx_patch_cmd;
  logic                            net_rx_patch_val;
  logic                            net_rx_patch_rdy;

  // WAL Pipeline (Dolt Merkle Engine -> M.2 NVMe Engine)
  wal_log_entry_t                  wal_entry;
  logic                            wal_entry_val;
  logic                            wal_entry_rdy;

  // --------------------------------------------------------------------------
  // Default Control Initialization
  // --------------------------------------------------------------------------
  always_ff @(posedge clk_sys or negedge rst_n) begin
    if (!rst_n) begin
      job_start              <= 1'b0;
      mode_training_corr_en  <= (card_role_i == CARD_ROLE_TARGET || card_role_i == CARD_ROLE_STANDALONE);
      cfg_tensor_id          <= 8'd1;
      cfg_layer_id           <= 10'd0;
      cfg_matrix_m           <= 16'd16;
      cfg_matrix_k           <= 16'd16;
      cfg_matrix_n           <= 16'd16;
      cfg_weight_base_addr   <= 35'h0000_0000;
    end else begin
      if (lockstep_state.global_cycle_timestamp == 64'd10) begin
        job_start <= 1'b1;
      end else begin
        job_start <= 1'b0;
      end
    end
  end

  assign training_mode_active_o = mode_training_corr_en;

  // --------------------------------------------------------------------------
  // 1. Global Lockstep Synchronization & Deterministic Timing Controller
  // --------------------------------------------------------------------------
  lockstep_sync_controller u_lockstep_controller (
    .clk                  (clk_sys),
    .rst_n                (rst_n),
    .ext_sync_pulse       (effective_sync_pulse),
    .lockstep_enable      (lockstep_en),
    .ams_telemetry_i      (ams_telemetry_i),
    .cluster_barrier_req_i(cluster_barrier_req),
    .cluster_barrier_ack_o(cluster_barrier_ack),
    .lockstep_state_o     (lockstep_state),
    .cluster_step_valid_o (cluster_step_valid)
  );

  assign lockstep_state_o     = lockstep_state;
  assign lockstep_throttled_o = (lockstep_state.throttle_phase_step > 4'd1);

  // --------------------------------------------------------------------------
  // 2. Compute Subsystem: 4x Lockstep Inference & Training Clusters
  // --------------------------------------------------------------------------
  for (genvar c = 0; c < NUM_COMPUTE_CLUSTERS; c++) begin: gen_clusters
    inference_core #(
      .CLUSTER_ID(c)
    ) u_inference_cluster (
      .clk                     (clk_sys),
      .rst_n                   (rst_n),
      .lockstep_state_i        (lockstep_state),
      .cluster_step_valid_i    (cluster_step_valid),
      .barrier_req_o           (cluster_barrier_req[c]),
      .barrier_ack_i           (cluster_barrier_ack[c]),
      .job_start_i             (job_start),
      .mode_training_corr_en_i (mode_training_corr_en),
      .cfg_tensor_id_i         (cfg_tensor_id),
      .cfg_layer_id_i          (cfg_layer_id),
      .cfg_matrix_m_i          (cfg_matrix_m),
      .cfg_matrix_k_i          (cfg_matrix_k),
      .cfg_matrix_n_i          (cfg_matrix_n),
      .cfg_weight_base_addr_i  (cfg_weight_base_addr + (c * 35'h1000_0000)),
      .gddr7_req_val_o         (cluster_mem_req_val[c]),
      .gddr7_req_rdy_i         (cluster_mem_req_rdy[c]),
      .gddr7_req_addr_o        (cluster_mem_req_addr[c]),
      .gddr7_req_we_o          (cluster_mem_req_we[c]),
      .gddr7_req_wdata_o       (cluster_mem_req_wdata[c]),
      .gddr7_resp_val_i        (cluster_mem_resp_val[c]),
      .gddr7_resp_data_i       (cluster_mem_resp_data[c]),
      .weight_pkt_o            (cluster_weight_pkt[c]),
      .weight_pkt_valid_o      (cluster_weight_val[c]),
      .weight_pkt_ready_i      (cluster_weight_rdy[c]),
      .weight_delta_o          (cluster_delta[c]),
      .weight_delta_val_o      (cluster_delta_val[c]),
      .weight_delta_rdy_i      (cluster_delta_rdy[c]),
      .core_busy_o             (cluster_busy_o[c]),
      .debug_mac_accum_o       ()
    );
  end

  always_comb begin
    active_clusters_o = 4'd0;
    for (int i = 0; i < NUM_COMPUTE_CLUSTERS; i++) begin
      if (cluster_busy_o[i]) active_clusters_o = active_clusters_o + 4'd1;
    end
  end

  assign live_weight_tap_o     = cluster_weight_pkt[0];
  assign live_weight_tap_val_o = cluster_weight_val[0];

  // --------------------------------------------------------------------------
  // 3. Top High-Bandwidth Inter-Card Bridge Controller (~200 GB/s)
  // --------------------------------------------------------------------------
  logic bridge_sync_pulse;
  assign effective_sync_pulse = ext_sync_pulse | bridge_sync_pulse;

  inter_card_bridge_controller u_bridge_controller (
    .clk_bridge              (clk_bridge),
    .rst_n                   (rst_n),
    .card_role_i             (card_role_i),
    .lockstep_state_i        (lockstep_state),
    .bridge_sync_pulse_o     (bridge_sync_pulse),
    .ext_sync_pulse_i        (ext_sync_pulse),
    .local_weight_tap_i      (cluster_weight_pkt[0]),
    .local_weight_tap_val_i  (cluster_weight_val[0]),
    .remote_weight_tap_o     (),
    .remote_weight_tap_val_o (),
    .local_patch_cmd_i       (writer_synth_patch_i),
    .local_patch_cmd_val_i   (writer_synth_patch_val_i),
    .local_patch_cmd_rdy_o   (writer_synth_patch_rdy_o),
    .remote_patch_cmd_o      (bridge_rx_patch_cmd),
    .remote_patch_cmd_val_o  (bridge_rx_patch_val),
    .remote_patch_cmd_rdy_i  (bridge_rx_patch_rdy),
    .bridge_tx_val_o         (bridge_tx_val_o),
    .bridge_tx_rdy_i         (bridge_tx_rdy_i),
    .bridge_tx_flit_o        (bridge_tx_flit_o),
    .bridge_tx_type_o        (bridge_tx_type_o),
    .bridge_rx_val_i         (bridge_rx_val_i),
    .bridge_rx_rdy_o         (bridge_rx_rdy_o),
    .bridge_rx_flit_i        (bridge_rx_flit_i),
    .bridge_rx_type_i        (bridge_rx_type_i)
  );

  // --------------------------------------------------------------------------
  // 4. Remote Network RDMA Fabric Shim (RoCEv2 / Ultra Ethernet / CPU-APU)
  // --------------------------------------------------------------------------
  remote_fabric_shim u_fabric_shim (
    .clk_net                (clk_sys),
    .rst_n                  (rst_n),
    .writer_link_sel_i      (writer_link_sel_i),
    .net_rx_val_i           (net_rx_val_i),
    .net_rx_rdy_o           (net_rx_rdy_o),
    .net_rx_data_i          (net_rx_data_i),
    .net_rx_sop_i           (net_rx_sop_i),
    .net_rx_eop_i           (net_rx_eop_i),
    .net_tx_val_o           (net_tx_val_o),
    .net_tx_rdy_i           (net_tx_rdy_i),
    .net_tx_data_o          (net_tx_data_o),
    .net_tx_sop_o           (net_tx_sop_o),
    .net_tx_eop_o           (net_tx_eop_o),
    .local_weight_tap_i     (cluster_weight_pkt[0]),
    .local_weight_tap_val_i (cluster_weight_val[0]),
    .net_patch_cmd_o        (net_rx_patch_cmd),
    .net_patch_cmd_val_o    (net_rx_patch_val),
    .net_patch_cmd_rdy_i    (net_rx_patch_rdy)
  );

  // --------------------------------------------------------------------------
  // 5. Live Model Hot-Patch Engine (Performs Live Weight Surgery in Lockstep)
  // --------------------------------------------------------------------------
  live_model_patch_engine u_patch_engine (
    .clk                          (clk_sys),
    .rst_n                        (rst_n),
    .lockstep_state_i             (lockstep_state),
    .cluster_step_valid_i         (cluster_step_valid),
    .bridge_patch_cmd_i           (bridge_rx_patch_cmd),
    .bridge_patch_cmd_val_i       (bridge_rx_patch_val),
    .bridge_patch_cmd_rdy_o       (bridge_rx_patch_rdy),
    .net_patch_cmd_i              (net_rx_patch_cmd),
    .net_patch_cmd_val_i          (net_rx_patch_val),
    .net_patch_cmd_rdy_o          (net_rx_patch_rdy),
    .gddr7_patch_req_val_o        (patch_mem_req_val),
    .gddr7_patch_req_rdy_i        (patch_mem_req_rdy),
    .gddr7_patch_req_addr_o       (patch_mem_req_addr),
    .gddr7_patch_req_we_o         (patch_mem_req_we),
    .gddr7_patch_req_wdata_o      (patch_mem_req_wdata),
    .patch_delta_o                (patch_engine_delta),
    .patch_delta_val_o            (patch_engine_delta_val),
    .patch_delta_rdy_i            (patch_engine_delta_rdy),
    .total_live_patches_applied_o (total_live_patches_applied_o)
  );

  // --------------------------------------------------------------------------
  // 6. Dolt-Style Git Merkle-Tree Weight Versioning Engine
  // --------------------------------------------------------------------------
  // Priority arbiter between internal cluster training deltas and external live patch deltas
  weight_delta_t dolt_muxed_delta;
  logic          dolt_muxed_delta_val;
  logic          dolt_delta_rdy;

  always_comb begin
    patch_engine_delta_rdy = 1'b0;
    cluster_delta_rdy      = '0;

    if (patch_engine_delta_val) begin
      dolt_muxed_delta       = patch_engine_delta;
      dolt_muxed_delta_val   = 1'b1;
      patch_engine_delta_rdy = dolt_delta_rdy;
    end else begin
      dolt_muxed_delta       = cluster_delta[0];
      dolt_muxed_delta_val   = cluster_delta_val[0];
      cluster_delta_rdy[0]   = dolt_delta_rdy;
    end
  end

  dolt_merkle_tree_engine u_dolt_engine (
    .clk                   (clk_sys),
    .rst_n                 (rst_n),
    .lockstep_state_i      (lockstep_state),
    .weight_delta_i        (dolt_muxed_delta),
    .weight_delta_val_i    (dolt_muxed_delta_val),
    .weight_delta_rdy_o    (dolt_delta_rdy),
    .wal_entry_o           (wal_entry),
    .wal_entry_val_o       (wal_entry_val),
    .wal_entry_rdy_i       (wal_entry_rdy),
    .cmd_create_commit_i   (dolt_cmd_commit_i),
    .cmd_rollback_i        (dolt_cmd_rollback_i),
    .cmd_rollback_hash_i   (dolt_cmd_rollback_hash_i),
    .cmd_branch_name_i     (dolt_cmd_branch_name_i),
    .ram_restore_val_o     (ram_restore_val),
    .ram_restore_rdy_i     (ram_restore_rdy),
    .ram_restore_addr_o    (ram_restore_addr),
    .ram_restore_weight_o  (ram_restore_weight),
    .current_head_commit_o (dolt_current_commit_o),
    .active_commit_count_o (dolt_commit_count_o),
    .rollback_active_o     ()
  );

  // --------------------------------------------------------------------------
  // 7. On-Card M.2 NVMe Gen5 x4 Write-Ahead Logging (WAL) Engine
  // --------------------------------------------------------------------------
  nvme_m2_wal_engine u_nvme_wal (
    .clk_nvme                  (clk_nvme),
    .rst_n                     (rst_n),
    .lockstep_state_i          (lockstep_state),
    .wal_entry_i               (wal_entry),
    .wal_entry_val_i           (wal_entry_val),
    .wal_entry_rdy_o           (wal_entry_rdy),
    .wal_flushed_seq_o         (),
    .wal_sync_pulse_o          (),
    .nvme_dma_req_val_o        (nvme_dma_req_val),
    .nvme_dma_req_rdy_i        (nvme_dma_req_rdy),
    .nvme_dma_req_addr_o       (nvme_dma_req_addr),
    .nvme_dma_req_we_o         (nvme_dma_req_we),
    .nvme_dma_wdata_o          (nvme_dma_wdata),
    .nvme_dma_resp_val_i       (nvme_dma_resp_val),
    .nvme_dma_rdata_i          (nvme_dma_rdata),
    .nvme_tx_val_o             (nvme_tx_val_o),
    .nvme_tx_rdy_i             (nvme_tx_rdy_i),
    .nvme_tx_data_o            (nvme_tx_data_o),
    .nvme_tx_lba_o             (nvme_tx_lba_o),
    .nvme_tx_last_o            (nvme_tx_last_o),
    .total_wal_bytes_written_o (),
    .nvme_drive_ready_o        (nvme_drive_ready_o)
  );

  // --------------------------------------------------------------------------
  // 8. CXL 3.0 Controller with Direct Local RAM DMA Engine
  // --------------------------------------------------------------------------
  cxl_endpoint_controller u_cxl_controller (
    .clk_cxl                   (clk_cxl),
    .rst_n                     (rst_n),
    .lockstep_state_i          (lockstep_state),
    .cxl_rx_val_i              (cxl_rx_val_i),
    .cxl_rx_rdy_o              (cxl_rx_rdy_o),
    .cxl_rx_flit_i             (cxl_rx_flit_i),
    .cxl_rx_proto_i            (cxl_rx_proto_i),
    .cxl_tx_val_o              (cxl_tx_val_o),
    .cxl_tx_rdy_i              (cxl_tx_rdy_i),
    .cxl_tx_flit_o             (cxl_tx_flit_o),
    .cxl_tx_proto_o            (cxl_tx_proto_o),
    .cxl_mem_req_val_o         (cxl_mem_req_val),
    .cxl_mem_req_rdy_i         (cxl_mem_req_rdy),
    .cxl_mem_req_addr_o        (cxl_mem_req_addr),
    .cxl_mem_req_we_o          (cxl_mem_req_we),
    .cxl_mem_req_wdata_o       (cxl_mem_req_wdata),
    .cxl_mem_resp_val_i        (cxl_mem_resp_val),
    .cxl_mem_resp_rdata_i      (cxl_mem_resp_rdata),
    .dma_local_ram_req_val_o   (dma_local_ram_req_val),
    .dma_local_ram_req_rdy_i   (dma_local_ram_req_rdy),
    .dma_local_ram_req_addr_o  (dma_local_ram_req_addr),
    .dma_local_ram_req_we_o    (dma_local_ram_req_we),
    .dma_local_ram_req_wdata_o (dma_local_ram_req_wdata),
    .dma_local_ram_resp_val_i  (dma_local_ram_resp_val),
    .dma_local_ram_resp_rdata_i(dma_local_ram_resp_rdata),
    .weight_pkt_i              (cluster_weight_pkt),
    .weight_pkt_val_i          (cluster_weight_val),
    .weight_pkt_rdy_o          (cluster_weight_rdy),
    .dma_desc_i                (dma_desc_i),
    .dma_busy_o                (dma_busy_o),
    .dma_complete_irq_o        (dma_complete_irq_o),
    .cxl_hdm_cfg_o             ()
  );

  // --------------------------------------------------------------------------
  // 9. GDDR7 32GB PAM3 Multi-Port Memory Controller (With Live Patch Port)
  // --------------------------------------------------------------------------
  gddr7_controller u_gddr7_controller (
    .clk                  (clk_sys),
    .rst_n                (rst_n),
    .lockstep_state_i     (lockstep_state),
    .cluster_req_val_i    (cluster_mem_req_val),
    .cluster_req_rdy_o    (cluster_mem_req_rdy),
    .cluster_req_addr_i   (cluster_mem_req_addr),
    .cluster_req_we_i     (cluster_mem_req_we),
    .cluster_req_wdata_i  (cluster_mem_req_wdata),
    .cluster_resp_val_o   (cluster_mem_resp_val),
    .cluster_resp_data_o  (cluster_mem_resp_data),
    .cxl_mem_req_val_i    (cxl_mem_req_val),
    .cxl_mem_req_rdy_o    (cxl_mem_req_rdy),
    .cxl_mem_req_addr_i   (cxl_mem_req_addr),
    .cxl_mem_req_we_i     (cxl_mem_req_we),
    .cxl_mem_req_wdata_i  (cxl_mem_req_wdata),
    .cxl_mem_resp_val_o   (cxl_mem_resp_val),
    .cxl_mem_resp_rdata_o (cxl_mem_resp_rdata),
    .dma_req_val_i        (dma_local_ram_req_val),
    .dma_req_rdy_o        (dma_local_ram_req_rdy),
    .dma_req_addr_i       (dma_local_ram_req_addr),
    .dma_req_we_i         (dma_local_ram_req_we),
    .dma_req_wdata_i      (dma_local_ram_req_wdata),
    .dma_resp_val_o       (dma_local_ram_resp_val),
    .dma_resp_rdata_o     (dma_local_ram_resp_rdata),
    .nvme_dma_req_val_i   (nvme_dma_req_val),
    .nvme_dma_req_rdy_o   (nvme_dma_req_rdy),
    .nvme_dma_req_addr_i  (nvme_dma_req_addr),
    .nvme_dma_req_we_i    (nvme_dma_req_we),
    .nvme_dma_wdata_i     (nvme_dma_wdata),
    .nvme_dma_resp_val_o  (nvme_dma_resp_val),
    .nvme_dma_resp_rdata_o(nvme_dma_rdata),
    .patch_req_val_i      (effective_ram_patch_val),
    .patch_req_rdy_o      (effective_ram_patch_rdy),
    .patch_req_addr_i     (effective_ram_patch_addr),
    .patch_req_we_i       (effective_ram_patch_we),
    .patch_req_wdata_i    (effective_ram_patch_wdata),
    .tx_pam3_symbols_o    (tx_pam3_symbols_o),
    .tx_ck_p_o            (tx_ck_p_o),
    .tx_ck_n_o            (tx_ck_n_o),
    .rx_pam3_symbols_i    (rx_pam3_symbols_i),
    .phy_ready_i          (phy_ready_i)
  );

endmodule: asic_top
