# 750W Multi-Card CXL ASIC with Real-Time Meta-Model Live Synthesis & Editing

Synthesizable SystemVerilog and Verilog-AMS architecture for an enterprise AI accelerator supporting:
- **Multi-Card Meta-Model System**: Card B (Writer GPU) generates Card A's model from scratch and live-edits weights in Card A while Card A is actively running inference in lockstep!
- **Flexible Writer Topologies**:
  1. **Top High-Bandwidth Direct Bridge** (~200 GB/s card-to-card top connector).
  2. **Remote Network RDMA** (RoCEv2 / Ultra Ethernet / CXL Fabric).
  3. **Local Host CPU / APU** (via CXL.mem / CXL.cache).
- **Non-Intrusive Live Model Surgery Engine**: Hot-patches GDDR7 weights at lockstep epoch edges with zero pipeline stalls.
- **750 Watt Zero-Droop Power Circuitry**: 24-phase interleaved GaN VRM with 1500uF decoupling maintaining $V_{core} \ge 727\,\text{mV}$ under 920A peak loads.
- **CXL 3.0 Subsystem & Direct Local GDDR7 RAM DMA**: Coherent Host-Managed Device Memory (HDM) access.
- **On-Board M.2 NVMe Gen5 x4 Write-Ahead Logging (WAL)**: Real-time 16 GB/s differential persistence.
- **Dolt Git-Style Merkle/Prolly Tree Versioning**: Content-addressed commits, branches, and 1-cycle instant rollbacks.
- **32GB GDDR7 PAM3 Memory Subsystem**: 8 channels x 32-bit (16 pseudo-channels) delivering up to 1.28 TB/s.

---

## Directory Layout

```
AmorpheousModel/
├── rtl/
│   ├── pkg/asic_config_pkg.sv         # Parameters, multi-card roles, Top Bridge & network structs
│   ├── lockstep/lockstep_sync_controller.sv # Monotonic 64-bit cycle clock, barrier sync, pacing
│   ├── compute/
│   │   ├── inference_core.sv          # Systolic GEMM, live model correction & delta generator
│   │   ├── weight_tracker.sv          # Real-time weight coordinate & location extraction engine
│   │   └── live_model_patch_engine.sv # Non-intrusive weight hot-patching & surgery engine
│   ├── bridge/
│   │   └── inter_card_bridge_controller.sv # Top High-Bandwidth Bridge Controller (~200 GB/s)
│   ├── network/
│   │   └── remote_fabric_shim.sv      # Remote Network RDMA (RoCEv2) & CPU/APU writer shim
│   ├── mem/gddr7_controller.sv        # 32GB GDDR7 multi-port controller (Compute, CXL.mem, DMA, NVMe, Patch)
│   ├── cxl/cxl_endpoint_controller.sv # CXL 3.0 (CXL.io/cache/mem) + Direct Local RAM DMA Engine
│   ├── nvme/nvme_m2_wal_engine.sv      # On-card M.2 Gen5 x4 Write-Ahead Logging (WAL) engine
│   ├── versioning/dolt_merkle_tree_engine.sv # Dolt Git-style Merkle tree & rollback unit
│   └── top/asic_top.sv                # Full SoC top-level integrating all subsystems
├── ams/
│   ├── gddr7_pam3_phy.vams            # Verilog-AMS continuous-time PAM3 driver, slicers & PLL
│   └── power_thermal_monitor.vams     # Verilog-AMS 750W 24-phase zero-droop PDN (<25 uOhm)
├── tb/tb_asic_top.sv                  # Multi-Card Dual-GPU verification testbench
├── docs/ARCHITECTURE.md               # Detailed architectural specification & schematics
└── scripts/simulate_asic.py           # Multi-Card cycle-accurate simulator
```

---

## Running the Simulation

Run the multi-card meta-model live synthesis simulator:
```bash
python3 scripts/simulate_asic.py
```

Run with standard EDA mixed-signal simulators (Cadence Xcelium / AMS Designer, Synopsys VCS-AMS, Siemens Symphony):
```bash
xrun -ams ams/*.vams rtl/pkg/asic_config_pkg.sv rtl/**/*.sv tb/tb_asic_top.sv
```
