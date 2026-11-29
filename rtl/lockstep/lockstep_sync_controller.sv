// ============================================================================
// File: lockstep_sync_controller.sv
// Project: 500W PCIe Live-Inference ASIC
// Description: Global Lockstep & Deterministic Timing Controller.
//              Guarantees cycle-accurate sync across all 4 compute clusters,
//              memory controllers, and streaming telemetry. Provides phase-aligned
//              clock throttling when AMS droop/thermal alerts are asserted.
// ============================================================================

`timescale 1ns/1ps

module lockstep_sync_controller
  import asic_config_pkg::*;
(
  input  logic                            clk,
  input  logic                            rst_n,

  // External sync / Genlock trigger (optional multi-card lockstep)
  input  logic                            ext_sync_pulse,
  input  logic                            lockstep_enable,

  // AMS Feedback (from Verilog-AMS power/thermal droop monitor)
  input  ams_power_telemetry_t            ams_telemetry_i,

  // Cluster Arrival Strobes for Barrier Synchronization
  input  logic [NUM_COMPUTE_CLUSTERS-1:0] cluster_barrier_req_i,
  output logic [NUM_COMPUTE_CLUSTERS-1:0] cluster_barrier_ack_o,

  // Global Lockstep State & Timing Broadcast
  output lockstep_state_t                 lockstep_state_o,
  output logic                            cluster_step_valid_o // Strobes high when clusters may step
);

  // --------------------------------------------------------------------------
  // Internal Registers
  // --------------------------------------------------------------------------
  logic [63:0] global_cycle_cnt;
  logic [15:0] epoch_cnt;
  logic [7:0]  epoch_cycle_timer;
  logic [3:0]  pacing_counter;
  logic [3:0]  current_pacing_divider; // 1 = 100% rate, 2 = 50%, 4 = 25% (throttle)
  logic        global_stall;
  logic [NUM_COMPUTE_CLUSTERS-1:0] barrier_latches;

  // --------------------------------------------------------------------------
  // AMS Droop & Power Mitigation Throttle Logic
  // --------------------------------------------------------------------------
  // When close to 500W (or droop event detected by AMS module), dynamically
  // reduce the execution duty cycle uniformly across all clusters in lockstep.
  always_comb begin
    if (ams_telemetry_i.droop_alarm || ams_telemetry_i.thermal_trip_alarm) begin
      current_pacing_divider = 4'd4; // Run 1 cycle out of 4 (25% power)
    end else if (ams_telemetry_i.overpower_alarm) begin
      current_pacing_divider = 4'd2; // Run 1 cycle out of 2 (50% power)
    end else begin
      current_pacing_divider = 4'd1; // Full 100% throughput
    end
  end

  // --------------------------------------------------------------------------
  // Deterministic Step Generator (Clock Pacing)
  // --------------------------------------------------------------------------
  logic step_pulse;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      pacing_counter <= 4'd0;
      step_pulse     <= 1'b0;
    end else if (lockstep_enable) begin
      if (pacing_counter >= (current_pacing_divider - 1'b1)) begin
        pacing_counter <= 4'd0;
        step_pulse     <= 1'b1;
      end else begin
        pacing_counter <= pacing_counter + 1'b1;
        step_pulse     <= 1'b0;
      end
    end else begin
      step_pulse <= 1'b1; // Free-running if lockstep disabled
    end
  end

  // --------------------------------------------------------------------------
  // Barrier Synchronization Engine
  // --------------------------------------------------------------------------
  // Ensures that every cluster finishes its matrix tile within the epoch
  // before advancing to the next epoch in locked unison.
  logic all_clusters_arrived;
  assign all_clusters_arrived = (&barrier_latches) || (&cluster_barrier_req_i);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      barrier_latches       <= '0;
      cluster_barrier_ack_o <= '0;
      global_stall          <= 1'b0;
    end else begin
      // Latch individual cluster arrivals
      for (int i = 0; i < NUM_COMPUTE_CLUSTERS; i++) begin
        if (cluster_barrier_req_i[i]) begin
          barrier_latches[i] <= 1'b1;
        end
      end

      // If epoch completes or barriers arrive
      if (all_clusters_arrived) begin
        cluster_barrier_ack_o <= {NUM_COMPUTE_CLUSTERS{1'b1}};
        barrier_latches       <= '0;
        global_stall          <= 1'b0;
      end else if (|barrier_latches) begin
        // Some clusters arrived, waiting on the rest -> enter lockstep stall
        cluster_barrier_ack_o <= '0;
        global_stall          <= 1'b1;
      end else begin
        cluster_barrier_ack_o <= '0;
        global_stall          <= 1'b0;
      end
    end
  end

  // --------------------------------------------------------------------------
  // Cycle & Epoch Monotonic Counters
  // --------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      global_cycle_cnt  <= 64'd0;
      epoch_cnt         <= 16'd0;
      epoch_cycle_timer <= 8'd0;
    end else if (ext_sync_pulse) begin
      // Optional external genlock reset/alignment
      global_cycle_cnt  <= 64'd0;
      epoch_cnt         <= 16'd0;
      epoch_cycle_timer <= 8'd0;
    end else if (step_pulse && !global_stall) begin
      global_cycle_cnt <= global_cycle_cnt + 64'd1;
      
      if (epoch_cycle_timer == (LOCKSTEP_EPOCH_CYCLES - 1)) begin
        epoch_cycle_timer <= 8'd0;
        epoch_cnt         <= epoch_cnt + 16'd1;
      end else begin
        epoch_cycle_timer <= epoch_cycle_timer + 8'd1;
      end
    end
  end

  // --------------------------------------------------------------------------
  // Broadcast Outputs
  // --------------------------------------------------------------------------
  assign cluster_step_valid_o = step_pulse && !global_stall;

  always_comb begin
    lockstep_state_o.global_cycle_timestamp = global_cycle_cnt;
    lockstep_state_o.epoch_id               = epoch_cnt;
    lockstep_state_o.barrier_ready          = barrier_latches | cluster_barrier_req_i;
    lockstep_state_o.lockstep_stalled       = global_stall;
    lockstep_state_o.throttle_phase_step    = current_pacing_divider;
  end

endmodule: lockstep_sync_controller
