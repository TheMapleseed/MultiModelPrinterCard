// ============================================================================
// File: gddr7_controller.sv
// Project: 750W CXL-Enabled Live-Inference & Training ASIC
// Description: GDDR7 32GB Memory Subsystem Controller with Multi-Port Arbiter
//              supporting Compute Clusters, CXL.mem Direct Host Access,
//              Direct On-Card RAM DMA, On-Board NVMe M.2 Checkpointing DMA,
//              and Live Model Hot-Patching from Writer GPU.
// ============================================================================

`timescale 1ns/1ps

module gddr7_controller
  import asic_config_pkg::*;
(
  input  logic                            clk,
  input  logic                            rst_n,

  // Lockstep Time Reference
  input  lockstep_state_t                 lockstep_state_i,

  // Port 0: Multi-Cluster Request Interface
  input  logic [NUM_COMPUTE_CLUSTERS-1:0]                      cluster_req_val_i,
  output logic [NUM_COMPUTE_CLUSTERS-1:0]                      cluster_req_rdy_o,
  input  logic [NUM_COMPUTE_CLUSTERS-1:0][GDDR7_ADDR_WIDTH-1:0] cluster_req_addr_i,
  input  logic [NUM_COMPUTE_CLUSTERS-1:0]                      cluster_req_we_i,
  input  logic [NUM_COMPUTE_CLUSTERS-1:0][255:0]               cluster_req_wdata_i,
  output logic [NUM_COMPUTE_CLUSTERS-1:0]                      cluster_resp_val_o,
  output logic [NUM_COMPUTE_CLUSTERS-1:0][255:0]               cluster_resp_data_o,

  // Port 1: CXL.mem Direct Host HDM Access Interface
  input  logic                            cxl_mem_req_val_i,
  output logic                            cxl_mem_req_rdy_o,
  input  logic [GDDR7_ADDR_WIDTH-1:0]     cxl_mem_req_addr_i,
  input  logic                            cxl_mem_req_we_i,
  input  logic [255:0]                    cxl_mem_req_wdata_i,
  output logic                            cxl_mem_resp_val_o,
  output logic [255:0]                    cxl_mem_resp_rdata_o,

  // Port 2: Direct On-Card RAM DMA Engine Interface
  input  logic                            dma_req_val_i,
  output logic                            dma_req_rdy_o,
  input  logic [GDDR7_ADDR_WIDTH-1:0]     dma_req_addr_i,
  input  logic                            dma_req_we_i,
  input  logic [255:0]                    dma_req_wdata_i,
  output logic                            dma_resp_val_o,
  output logic [255:0]                    dma_resp_rdata_o,

  // Port 3: NVMe M.2 Checkpointing DMA Interface
  input  logic                            nvme_dma_req_val_i,
  output logic                            nvme_dma_req_rdy_o,
  input  logic [GDDR7_ADDR_WIDTH-1:0]     nvme_dma_req_addr_i,
  input  logic                            nvme_dma_req_we_i,
  input  logic [255:0]                    nvme_dma_wdata_i,
  output logic                            nvme_dma_resp_val_o,
  output logic [255:0]                    nvme_dma_rdata_o,

  // Port 4: Live Model Hot-Patch Engine Interface (Highest Priority for Instant Weight Surgery)
  input  logic                            patch_req_val_i,
  output logic                            patch_req_rdy_o,
  input  logic [GDDR7_ADDR_WIDTH-1:0]     patch_req_addr_i,
  input  logic                            patch_req_we_i,
  input  logic [255:0]                    patch_req_wdata_i,

  // Physical PAM3 Transceiver Interface
  output logic [GDDR7_PSEUDO_CHANNELS-1:0][GDDR7_DATA_WIDTH_PIN-1:0][1:0] tx_pam3_symbols_o,
  output logic [GDDR7_PSEUDO_CHANNELS-1:0]                                tx_ck_p_o,
  output logic [GDDR7_PSEUDO_CHANNELS-1:0]                                tx_ck_n_o,
  input  logic [GDDR7_PSEUDO_CHANNELS-1:0][GDDR7_DATA_WIDTH_PIN-1:0][1:0] rx_pam3_symbols_i,
  input  logic [GDDR7_PSEUDO_CHANNELS-1:0]                                phy_ready_i
);

  // --------------------------------------------------------------------------
  // High-Level Crossbar Arbiter between Multi-Client Ports
  // --------------------------------------------------------------------------
  typedef enum logic [2:0] {
    CLIENT_CLUSTERS = 3'b000,
    CLIENT_CXL_MEM  = 3'b001,
    CLIENT_DMA_RAM  = 3'b010,
    CLIENT_NVME_M2  = 3'b011,
    CLIENT_PATCH    = 3'b100
  } client_sel_e;

  client_sel_e active_client;
  logic [GDDR7_ADDR_WIDTH-1:0] muxed_addr;
  logic                        muxed_we;
  logic [255:0]                muxed_wdata;
  logic                        muxed_valid;

  logic [$clog2(NUM_COMPUTE_CLUSTERS)-1:0] cluster_grant_idx;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) cluster_grant_idx <= '0;
    else        cluster_grant_idx <= cluster_grant_idx + 1'b1;
  end

  // Priority mux: Live Patch > CXL.mem > Local RAM DMA > NVMe DMA > Compute Clusters
  always_comb begin
    cluster_req_rdy_o  = '0;
    cxl_mem_req_rdy_o  = 1'b0;
    dma_req_rdy_o      = 1'b0;
    nvme_dma_req_rdy_o = 1'b0;
    patch_req_rdy_o    = 1'b0;

    if (patch_req_val_i) begin
      active_client   = CLIENT_PATCH;
      patch_req_rdy_o = phy_ready_i[0];
      muxed_addr      = patch_req_addr_i;
      muxed_we        = patch_req_we_i;
      muxed_wdata     = patch_req_wdata_i;
      muxed_valid     = 1'b1;
    end else if (cxl_mem_req_val_i) begin
      active_client     = CLIENT_CXL_MEM;
      cxl_mem_req_rdy_o = phy_ready_i[0];
      muxed_addr        = cxl_mem_req_addr_i;
      muxed_we          = cxl_mem_req_we_i;
      muxed_wdata       = cxl_mem_req_wdata_i;
      muxed_valid       = 1'b1;
    end else if (dma_req_val_i) begin
      active_client     = CLIENT_DMA_RAM;
      dma_req_rdy_o     = phy_ready_i[0];
      muxed_addr        = dma_req_addr_i;
      muxed_we          = dma_req_we_i;
      muxed_wdata       = dma_req_wdata_i;
      muxed_valid       = 1'b1;
    end else if (nvme_dma_req_val_i) begin
      active_client      = CLIENT_NVME_M2;
      nvme_dma_req_rdy_o = phy_ready_i[0];
      muxed_addr         = nvme_dma_req_addr_i;
      muxed_we           = nvme_dma_req_we_i;
      muxed_wdata        = nvme_dma_wdata_i;
      muxed_valid        = 1'b1;
    end else begin
      active_client                        = CLIENT_CLUSTERS;
      cluster_req_rdy_o[cluster_grant_idx] = phy_ready_i[0];
      muxed_addr                           = cluster_req_addr_i[cluster_grant_idx];
      muxed_we                             = cluster_req_we_i[cluster_grant_idx];
      muxed_wdata                          = cluster_req_wdata_i[cluster_grant_idx];
      muxed_valid                          = cluster_req_val_i[cluster_grant_idx];
    end
  end

  // --------------------------------------------------------------------------
  // DRAM Latency Pipeline Model (6-Cycle Deterministic GDDR7 Timing)
  // --------------------------------------------------------------------------
  localparam int DRAM_LATENCY_CYCLES = 6;
  logic [DRAM_LATENCY_CYCLES-1:0] pipe_val_clusters [NUM_COMPUTE_CLUSTERS-1:0];
  logic [DRAM_LATENCY_CYCLES-1:0] pipe_val_cxl;
  logic [DRAM_LATENCY_CYCLES-1:0] pipe_val_dma;
  logic [DRAM_LATENCY_CYCLES-1:0] pipe_val_nvme;
  logic [255:0]                   pipe_data [DRAM_LATENCY_CYCLES-1:0];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int c = 0; c < NUM_COMPUTE_CLUSTERS; c++) pipe_val_clusters[c] <= '0;
      pipe_val_cxl  <= '0;
      pipe_val_dma  <= '0;
      pipe_val_nvme <= '0;
      for (int s = 0; s < DRAM_LATENCY_CYCLES; s++) pipe_data[s] <= '0;
    end else begin
      for (int c = 0; c < NUM_COMPUTE_CLUSTERS; c++) begin
        pipe_val_clusters[c][0] <= (active_client == CLIENT_CLUSTERS) &&
                                   (cluster_grant_idx == c) &&
                                   cluster_req_val_i[c] && !cluster_req_we_i[c];
        for (int s = 1; s < DRAM_LATENCY_CYCLES; s++) begin
          pipe_val_clusters[c][s] <= pipe_val_clusters[c][s-1];
        end
      end

      pipe_val_cxl[0]  <= (active_client == CLIENT_CXL_MEM) && cxl_mem_req_val_i && !cxl_mem_req_we_i;
      pipe_val_dma[0]  <= (active_client == CLIENT_DMA_RAM) && dma_req_val_i && !dma_req_we_i;
      pipe_val_nvme[0] <= (active_client == CLIENT_NVME_M2) && nvme_dma_req_val_i && !nvme_dma_req_we_i;

      for (int s = 1; s < DRAM_LATENCY_CYCLES; s++) begin
        pipe_val_cxl[s]  <= pipe_val_cxl[s-1];
        pipe_val_dma[s]  <= pipe_val_dma[s-1];
        pipe_val_nvme[s] <= pipe_val_nvme[s-1];
      end

      pipe_data[0] <= {4{32'hCXL7_0000 | muxed_addr[15:0], 32'hGDDR_7777}};
      for (int s = 1; s < DRAM_LATENCY_CYCLES; s++) begin
        pipe_data[s] <= pipe_data[s-1];
      end
    end
  end

  for (genvar c = 0; c < NUM_COMPUTE_CLUSTERS; c++) begin: gen_cluster_resp
    assign cluster_resp_val_o[c]  = pipe_val_clusters[c][DRAM_LATENCY_CYCLES-1];
    assign cluster_resp_data_o[c] = pipe_data[DRAM_LATENCY_CYCLES-1];
  end

  assign cxl_mem_resp_val_o    = pipe_val_cxl[DRAM_LATENCY_CYCLES-1];
  assign cxl_mem_resp_rdata_o  = pipe_data[DRAM_LATENCY_CYCLES-1];

  assign dma_resp_val_o        = pipe_val_dma[DRAM_LATENCY_CYCLES-1];
  assign dma_resp_rdata_o      = pipe_data[DRAM_LATENCY_CYCLES-1];

  assign nvme_dma_resp_val_o   = pipe_val_nvme[DRAM_LATENCY_CYCLES-1];
  assign nvme_dma_resp_rdata_o = pipe_data[DRAM_LATENCY_CYCLES-1];

  // --------------------------------------------------------------------------
  // Drive PAM3 Physical Outputs
  // --------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      tx_pam3_symbols_o <= '0;
      tx_ck_p_o         <= '0;
      tx_ck_n_o         <= '1;
    end else begin
      tx_ck_p_o <= ~tx_ck_p_o;
      tx_ck_n_o <= ~tx_ck_n_o;

      for (int pch = 0; pch < GDDR7_PSEUDO_CHANNELS; pch++) begin
        for (int pin = 0; pin < GDDR7_DATA_WIDTH_PIN; pin++) begin
          tx_pam3_symbols_o[pch][pin] <= (muxed_valid) ? PAM3_PLUS : PAM3_ZERO;
        end
      end
    end
  end

endmodule: gddr7_controller
