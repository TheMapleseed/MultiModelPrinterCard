// ============================================================================
// File: pcie_endpoint_shim.sv
// Project: 500W PCIe Live-Inference ASIC
// Description: PCIe Gen5/Gen6 x16 Endpoint Controller and DMA Engine.
//              Provides host register interface (BAR0) for ASIC configuration,
//              and a dedicated high-bandwidth DMA streaming ring buffer that
//              emits real-time weight location packets to host system memory.
// ============================================================================

`timescale 1ns/1ps

module pcie_endpoint_shim
  import asic_config_pkg::*;
(
  input  logic                            clk_pcie,
  input  logic                            rst_n,

  // Lockstep State reference
  input  lockstep_state_t                 lockstep_state_i,

  // Host Register / Configuration Interface (BAR0 Regs)
  output pcie_control_reg_t               pcie_ctrl_reg_o,
  output logic                            job_start_o,
  output logic [TENSOR_ID_WIDTH-1:0]      cfg_tensor_id_o,
  output logic [LAYER_ID_WIDTH-1:0]       cfg_layer_id_o,
  output logic [WEIGHT_INDEX_WIDTH-1:0]   cfg_matrix_m_o,
  output logic [WEIGHT_INDEX_WIDTH-1:0]   cfg_matrix_k_o,
  output logic [WEIGHT_INDEX_WIDTH-1:0]   cfg_matrix_n_o,
  output logic [GDDR7_ADDR_WIDTH-1:0]     cfg_weight_base_addr_o,

  // Ingress Weight Location Telemetry Packets (Arbiter from Clusters)
  input  weight_location_pkt_t            weight_pkt_i [NUM_COMPUTE_CLUSTERS-1:0],
  input  logic [NUM_COMPUTE_CLUSTERS-1:0] weight_pkt_val_i,
  output logic [NUM_COMPUTE_CLUSTERS-1:0] weight_pkt_rdy_o,

  // PCIe Physical / MAC Layer Interface (TLP / DMA stream)
  output logic                            pcie_tx_val_o,
  input  logic                            pcie_tx_rdy_i,
  output logic [PCIE_DATA_WIDTH-1:0]      pcie_tx_data_o,
  output logic [63:0]                     pcie_tx_dma_addr_o,
  output logic                            pcie_tx_last_o,
  output logic                            pcie_msix_irq_o
);

  // --------------------------------------------------------------------------
  // Default Configuration Registers (Simulated PCIe Config / BAR0 writes)
  // --------------------------------------------------------------------------
  always_ff @(posedge clk_pcie or negedge rst_n) begin
    if (!rst_n) begin
      pcie_ctrl_reg_o.host_buffer_addr <= 64'h0000_7FFF_1000_0000;
      pcie_ctrl_reg_o.length_bytes     <= 32'h0400_0000; // 64MB ring buffer
      pcie_ctrl_reg_o.stream_enable    <= 1'b1;
      pcie_ctrl_reg_o.irq_on_epoch     <= 1'b1;

      job_start_o            <= 1'b0;
      cfg_tensor_id_o        <= 8'd1;
      cfg_layer_id_o         <= 10'd0;
      cfg_matrix_m_o         <= 16'd16;
      cfg_matrix_k_o         <= 16'd16;
      cfg_matrix_n_o         <= 16'd16;
      cfg_weight_base_addr_o <= 35'h0000_0000;
    end else begin
      // Default: auto-start inference for demonstration testbench
      if (lockstep_state_i.global_cycle_timestamp == 64'd10) begin
        job_start_o <= 1'b1;
      end else begin
        job_start_o <= 1'b0;
      end
    end
  end

  // --------------------------------------------------------------------------
  // Cluster Telemetry Multiplexer
  // --------------------------------------------------------------------------
  logic [$clog2(NUM_COMPUTE_CLUSTERS)-1:0] sel_cluster;
  always_ff @(posedge clk_pcie or negedge rst_n) begin
    if (!rst_n) begin
      sel_cluster <= '0;
    end else begin
      sel_cluster <= sel_cluster + 1'b1;
    end
  end

  // Grant ready to selected cluster if valid
  always_comb begin
    weight_pkt_rdy_o = '0;
    if (pcie_tx_rdy_i && pcie_ctrl_reg_o.stream_enable) begin
      weight_pkt_rdy_o[sel_cluster] = 1'b1;
    end
  end

  weight_location_pkt_t selected_pkt;
  assign selected_pkt = weight_pkt_i[sel_cluster];

  // --------------------------------------------------------------------------
  // PCIe 512-bit DMA Packet Formatter
  // --------------------------------------------------------------------------
  // Pack weight location packet ($bits(weight_location_pkt_t) = ~160 bits)
  // into 512-bit PCIe DMA line with header and parity.
  logic [63:0] current_dma_offset;

  always_ff @(posedge clk_pcie or negedge rst_n) begin
    if (!rst_n) begin
      pcie_tx_val_o      <= 1'b0;
      pcie_tx_data_o     <= '0;
      pcie_tx_dma_addr_o <= '0;
      pcie_tx_last_o     <= 1'b0;
      pcie_msix_irq_o    <= 1'b0;
      current_dma_offset <= '0;
    end else begin
      // DMA streaming
      if (weight_pkt_val_i[sel_cluster] && pcie_ctrl_reg_o.stream_enable) begin
        pcie_tx_val_o <= 1'b1;
        pcie_tx_dma_addr_o <= pcie_ctrl_reg_o.host_buffer_addr + current_dma_offset;
        
        // Advance ring buffer pointer
        if (current_dma_offset + 64 >= pcie_ctrl_reg_o.length_bytes) begin
          current_dma_offset <= '0;
        end else begin
          current_dma_offset <= current_dma_offset + 64;
        end

        // Pack into 512-bit bus:
        // [63:0]   = Lockstep timestamp
        // [71:64]  = Tensor ID
        // [81:72]  = Layer ID
        // [97:82]  = Row Index
        // [113:98] = Col Index
        // [148:114]= Physical Address in 32GB GDDR7
        // [153:149]= Bank ID
        // [157:154]= Cluster ID
        // [165:158]= Sparsity Mask
        // [511:166]= Reserved / Zero padding
        pcie_tx_data_o <= {
          346'd0,
          selected_pkt.sparsity_mask,
          selected_pkt.cluster_id,
          selected_pkt.gddr7_bank,
          selected_pkt.physical_address,
          selected_pkt.col_index,
          selected_pkt.row_index,
          selected_pkt.layer_id,
          selected_pkt.tensor_id,
          selected_pkt.timestamp
        };
        pcie_tx_last_o <= 1'b1;
      end else begin
        pcie_tx_val_o  <= 1'b0;
        pcie_tx_last_o <= 1'b0;
      end

      // Trigger epoch interrupt
      if (pcie_ctrl_reg_o.irq_on_epoch && (lockstep_state_i.global_cycle_timestamp[7:0] == 8'hFF)) begin
        pcie_msix_irq_o <= 1'b1;
      end else begin
        pcie_msix_irq_o <= 1'b0;
      end
    end
  end

endmodule: pcie_endpoint_shim
