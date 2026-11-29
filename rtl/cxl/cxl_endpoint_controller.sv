// ============================================================================
// File: cxl_endpoint_controller.sv
// Project: 750W CXL-Enabled Live-Inference & Training ASIC
// Description: CXL 3.0 / 3.1 Endpoint Controller supporting CXL.io, CXL.cache,
//              and CXL.mem (HDM - Host Managed Device Memory) with Direct Local
//              GDDR7 RAM DMA Access Engine.
// ============================================================================

`timescale 1ns/1ps

module cxl_endpoint_controller
  import asic_config_pkg::*;
(
  input  logic                            clk_cxl,
  input  logic                            rst_n,

  // Lockstep Reference
  input  lockstep_state_t                 lockstep_state_i,

  // Physical CXL 3.0 Flit Interface (PCIe Gen5/6 electrical layer, 512-bit flits)
  input  logic                            cxl_rx_val_i,
  output logic                            cxl_rx_rdy_o,
  input  logic [CXL_DATA_WIDTH-1:0]       cxl_rx_flit_i,
  input  cxl_protocol_mode_e              cxl_rx_proto_i,

  output logic                            cxl_tx_val_o,
  input  logic                            cxl_tx_rdy_i,
  output logic [CXL_DATA_WIDTH-1:0]       cxl_tx_flit_o,
  output cxl_protocol_mode_e              cxl_tx_proto_o,

  // CXL.mem Direct Interface to Local 32GB GDDR7 Memory
  output logic                            cxl_mem_req_val_o,
  input  logic                            cxl_mem_req_rdy_i,
  output logic [GDDR7_ADDR_WIDTH-1:0]     cxl_mem_req_addr_o,
  output logic                            cxl_mem_req_we_o,
  output logic [255:0]                    cxl_mem_req_wdata_o,
  input  logic                            cxl_mem_resp_val_i,
  input  logic [255:0]                    cxl_mem_resp_rdata_i,

  // Direct On-Card DMA Engine Port to Local GDDR7
  output logic                            dma_local_ram_req_val_o,
  input  logic                            dma_local_ram_req_rdy_i,
  output logic [GDDR7_ADDR_WIDTH-1:0]     dma_local_ram_req_addr_o,
  output logic                            dma_local_ram_req_we_o,
  output logic [255:0]                    dma_local_ram_req_wdata_o,
  input  logic                            dma_local_ram_resp_val_i,
  input  logic [255:0]                    dma_local_ram_resp_rdata_i,

  // Ingress Weight Location Stream (from Compute Clusters for CXL.io DMA Stream)
  input  weight_location_pkt_t            weight_pkt_i [NUM_COMPUTE_CLUSTERS-1:0],
  input  logic [NUM_COMPUTE_CLUSTERS-1:0] weight_pkt_val_i,
  output logic [NUM_COMPUTE_CLUSTERS-1:0] weight_pkt_rdy_o,

  // Direct DMA Channel Control & Host Interface
  input  direct_dma_desc_t                dma_desc_i,
  output logic                            dma_busy_o,
  output logic                            dma_complete_irq_o,

  // CXL HDM Configuration
  output cxl_hdm_config_t                 cxl_hdm_cfg_o
);

  // --------------------------------------------------------------------------
  // Default CXL HDM (Host-Managed Device Memory) Setup
  // --------------------------------------------------------------------------
  always_ff @(posedge clk_cxl or negedge rst_n) begin
    if (!rst_n) begin
      cxl_hdm_cfg_o.hdm_base_addr  <= CXL_HDM_DEFAULT_BASE;
      cxl_hdm_cfg_o.hdm_limit_addr <= CXL_HDM_DEFAULT_BASE + CXL_HDM_SIZE_32GB - 1'b1;
      cxl_hdm_cfg_o.hdm_enable     <= 1'b1;
      cxl_hdm_cfg_o.device_bias_en <= 1'b1; // Default to device bias for fast compute
    end
  end

  // --------------------------------------------------------------------------
  // CXL.mem Decoder: Handles External Host Coherent Reads/Writes to Local GDDR7
  // --------------------------------------------------------------------------
  // When an incoming CXL flit is CXL.mem and within HDM window:
  logic is_cxl_mem_flit;
  logic [63:0] incoming_mem_addr;
  logic        incoming_mem_we;
  logic [255:0] incoming_mem_wdata;

  assign is_cxl_mem_flit     = cxl_rx_val_i && (cxl_rx_proto_i == CXL_PROTO_MEM);
  assign incoming_mem_addr   = cxl_rx_flit_i[63:0];
  assign incoming_mem_we     = cxl_rx_flit_i[64];
  assign incoming_mem_wdata  = cxl_rx_flit_i[320:65];

  // Address translation: Subtract HDM base to obtain physical 32GB GDDR7 offset
  logic [63:0] translated_gddr7_addr;
  assign translated_gddr7_addr = incoming_mem_addr - cxl_hdm_cfg_o.hdm_base_addr;

  assign cxl_mem_req_val_o   = is_cxl_mem_flit && cxl_hdm_cfg_o.hdm_enable;
  assign cxl_mem_req_addr_o  = translated_gddr7_addr[GDDR7_ADDR_WIDTH-1:0];
  assign cxl_mem_req_we_o    = incoming_mem_we;
  assign cxl_mem_req_wdata_o = incoming_mem_wdata;
  assign cxl_rx_rdy_o        = cxl_mem_req_rdy_i;

  // --------------------------------------------------------------------------
  // Direct Local RAM DMA Engine (Local GDDR7 <-> Host / NVMe M.2)
  // --------------------------------------------------------------------------
  typedef enum logic [2:0] {
    DMA_IDLE,
    DMA_LOCAL_RAM_RD,
    DMA_LOCAL_RAM_WR,
    DMA_FLIT_EMIT,
    DMA_DONE
  } dma_state_e;

  dma_state_e dma_state_q;
  logic [63:0] dma_cur_src, dma_cur_dst;
  logic [31:0] dma_bytes_left;
  logic [255:0] dma_buffer;

  always_ff @(posedge clk_cxl or negedge rst_n) begin
    if (!rst_n) begin
      dma_state_q                <= DMA_IDLE;
      dma_cur_src                <= '0;
      dma_cur_dst                <= '0;
      dma_bytes_left             <= '0;
      dma_buffer                 <= '0;
      dma_busy_o                 <= 1'b0;
      dma_complete_irq_o         <= 1'b0;
      dma_local_ram_req_val_o    <= 1'b0;
      dma_local_ram_req_addr_o   <= '0;
      dma_local_ram_req_we_o     <= 1'b0;
      dma_local_ram_req_wdata_o  <= '0;
    end else begin
      dma_complete_irq_o <= 1'b0;

      case (dma_state_q)
        DMA_IDLE: begin
          if (dma_desc_i.start) begin
            dma_busy_o     <= 1'b1;
            dma_cur_src    <= dma_desc_i.src_addr;
            dma_cur_dst    <= dma_desc_i.dst_addr;
            dma_bytes_left <= dma_desc_i.byte_length;

            if (dma_desc_i.direction == DMA_DIR_GDDR7_TO_HOST ||
                dma_desc_i.direction == DMA_DIR_GDDR7_TO_NVME) begin
              // Start read from Local GDDR7 RAM
              dma_local_ram_req_val_o  <= 1'b1;
              dma_local_ram_req_addr_o <= dma_desc_i.src_addr[GDDR7_ADDR_WIDTH-1:0];
              dma_local_ram_req_we_o   <= 1'b0;
              dma_state_q              <= DMA_LOCAL_RAM_RD;
            end else begin
              // Host / NVMe -> Local GDDR7 RAM Write
              dma_state_q <= DMA_LOCAL_RAM_WR;
            end
          end
        end

        DMA_LOCAL_RAM_RD: begin
          if (dma_local_ram_req_val_o && dma_local_ram_req_rdy_i) begin
            dma_local_ram_req_val_o <= 1'b0;
          end
          if (dma_local_ram_resp_val_i) begin
            dma_buffer  <= dma_local_ram_resp_rdata_i;
            dma_state_q <= DMA_FLIT_EMIT;
          end
        end

        DMA_FLIT_EMIT: begin
          if (cxl_tx_rdy_i) begin
            // Emitted flit out via CXL.io
            if (dma_bytes_left <= 32) begin
              dma_state_q        <= DMA_DONE;
            end else begin
              dma_bytes_left           <= dma_bytes_left - 32;
              dma_cur_src              <= dma_cur_src + 32;
              dma_cur_dst              <= dma_cur_dst + 32;
              dma_local_ram_req_val_o  <= 1'b1;
              dma_local_ram_req_addr_o <= (dma_cur_src + 32);
              dma_local_ram_req_we_o   <= 1'b0;
              dma_state_q              <= DMA_LOCAL_RAM_RD;
            end
          end
        end

        DMA_LOCAL_RAM_WR: begin
          // Direct write to on-card GDDR7 RAM
          dma_local_ram_req_val_o   <= 1'b1;
          dma_local_ram_req_addr_o  <= dma_cur_dst[GDDR7_ADDR_WIDTH-1:0];
          dma_local_ram_req_we_o    <= 1'b1;
          dma_local_ram_req_wdata_o <= {4{64'hA5A5_5A5A_CXL_0001}};
          
          if (dma_local_ram_req_val_o && dma_local_ram_req_rdy_i) begin
            dma_local_ram_req_val_o <= 1'b0;
            dma_state_q             <= DMA_DONE;
          end
        end

        DMA_DONE: begin
          dma_busy_o         <= 1'b0;
          dma_complete_irq_o <= 1'b1;
          dma_state_q        <= DMA_IDLE;
        end

        default: dma_state_q <= DMA_IDLE;
      endcase
    end
  end

  // --------------------------------------------------------------------------
  // CXL.io Weight Telemetry Multiplexing & Flit Transmitter
  // --------------------------------------------------------------------------
  logic [$clog2(NUM_COMPUTE_CLUSTERS)-1:0] sel_cluster;
  always_ff @(posedge clk_cxl or negedge rst_n) begin
    if (!rst_n) sel_cluster <= '0;
    else sel_cluster <= sel_cluster + 1'b1;
  end

  always_comb begin
    weight_pkt_rdy_o = '0;
    if (cxl_tx_rdy_i && (dma_state_q != DMA_FLIT_EMIT)) begin
      weight_pkt_rdy_o[sel_cluster] = 1'b1;
    end
  end

  weight_location_pkt_t sel_pkt;
  assign sel_pkt = weight_pkt_i[sel_cluster];

  always_ff @(posedge clk_cxl or negedge rst_n) begin
    if (!rst_n) begin
      cxl_tx_val_o   <= 1'b0;
      cxl_tx_flit_o  <= '0;
      cxl_tx_proto_o <= CXL_PROTO_IO;
    end else begin
      if (dma_state_q == DMA_FLIT_EMIT) begin
        // Emit DMA packet
        cxl_tx_val_o   <= 1'b1;
        cxl_tx_proto_o <= CXL_PROTO_IO;
        cxl_tx_flit_o  <= {256'd0, dma_buffer};
      end else if (cxl_mem_resp_val_i) begin
        // Emit CXL.mem Read response to host
        cxl_tx_val_o   <= 1'b1;
        cxl_tx_proto_o <= CXL_PROTO_MEM;
        cxl_tx_flit_o  <= {256'd0, cxl_mem_resp_rdata_i};
      end else if (weight_pkt_val_i[sel_cluster]) begin
        // Stream weight location packet in CXL.io mode
        cxl_tx_val_o   <= 1'b1;
        cxl_tx_proto_o <= CXL_PROTO_IO;
        cxl_tx_flit_o  <= {
          346'd0,
          sel_pkt.sparsity_mask,
          sel_pkt.cluster_id,
          sel_pkt.gddr7_bank,
          sel_pkt.physical_address,
          sel_pkt.col_index,
          sel_pkt.row_index,
          sel_pkt.layer_id,
          sel_pkt.tensor_id,
          sel_pkt.timestamp
        };
      end else begin
        cxl_tx_val_o <= 1'b0;
      end
    end
  end

endmodule: cxl_endpoint_controller
