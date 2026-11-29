# MultiModelPrinterCard: 750W CXL-Enabled AI Accelerator with In-RAM Live Surgery & Git Version Control

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
[![SystemVerilog](https://img.shields.io/badge/Language-SystemVerilog-orange.svg)]()
[![Verilog-AMS](https://img.shields.io/badge/Analog-Verilog--AMS-purple.svg)]()
[![Power](https://img.shields.io/badge/TDP-750W_Zero--Droop-red.svg)]()
[![Memory](https://img.shields.io/badge/Memory-32GB_GDDR7_PAM3-green.svg)]()
[![Interconnect](https://img.shields.io/badge/Interconnect-CXL_3.0_%7C_Top_Bridge_200GB%2Fs-blue.svg)]()

Synthesizable SystemVerilog and Verilog-AMS mixed-signal framework for a 750-watt enterprise AI training & live-inference ASIC. The system features a **Target-Writer meta-model architecture** where an external Writer GPU (or network node / CPU-APU) writes the target model from scratch and mutates weights live directly in the accelerator's **32GB GDDR7 RAM**, backed by a **Dolt-style Git Merkle/Prolly-tree versioning system** and an on-card **M.2 NVMe Gen5 Write-Ahead Log (WAL)**.

---

## 1. Core Architectural Pillars

```
                                  IN-RAM PATCHING & GIT VERSION CONTROL FLOW

  +-------------------------------------+
  | Writer GPU / Network Node / Host APU|
  +-------------------------------------+
                     |
                     | Weight Patch Command: {Physical_Addr, New_Weight_FP32, Old_Weight_Verify}
                     v
  +--------------------------------------------------------------------------------------------------+
  | ASIC MEMORY CONTROLLER & IN-RAM PATCH ENGINE (Target Card)                                       |
  |                                                                                                  |
  |  1. IN-RAM MUTATION:                                                                             |
  |     - Direct atomic write to Physical GDDR7 RAM address via Port 4 (Highest Priority).          |
  |     - Live compute clusters immediately read new weight values from RAM on next cycle (zero pause).|
  |                                                                                                  |
  |  2. GIT-STYLE VERSION SYSTEM REGISTRATION:                                                       |
  |     - Captures in-RAM diff: Δ = {t, Physical_Addr, Tensor, Layer, Coord, W_old, W_new}.           |
  |     - Computes 128-bit cryptographic content hash: H_node = Hash(Δ).                             |
  |     - Appends entry to On-Board M.2 NVMe Gen5 SSD Write-Ahead Log (WAL).                         |
  |     - Commits diff into Dolt Merkle/Prolly tree (forging new Commit ID & updating branch ref).   |
  |                                                                                                  |
  |  3. PHYSICAL IN-RAM GIT ROLLBACK:                                                                |
  |     - `git rollback <commit_hash>` reads reverse delta log.                                      |
  |     - Dispatches physical reverse-write into GDDR7 RAM: restoring W_old in 1 clock cycle!        |
  +--------------------------------------------------------------------------------------------------+
                     |                                              |
                     v                                              v
          +-----------------------+                      +-----------------------+
          | 32GB GDDR7 RAM        |                      | On-Board M.2 NVMe SSD |
          | (Mutated / Restored)  |                      | (Non-Volatile WAL Log)|
          +-----------------------+                      +-----------------------+
```

### 1. In-RAM Weight Patching (Zero-Stall Live Surgery)
- **Direct RAM Overwrite**: Incoming patches bypass intermediate disk staging and directly overwrite target weights in the on-card **32GB GDDR7 RAM** via high-priority Port 4 of the memory crossbar.
- **Lockstep Wavefront Alignment**: The `live_model_patch_engine` synchronizes updates at epoch boundaries (`epoch_sync_edge`), enabling live inference compute clusters to consume new weights on the subsequent clock cycle with **zero pipeline flushes or inference restarts**.

### 2. Dolt-Style Git Merkle/Prolly-Tree System
- Inspired by [Dolt](https://github.com/dolthub/dolt), weight updates are content-addressed and organized into Merkle/Prolly trees.
- Every RAM mutation generates a differential record with a 128-bit cryptographic content hash ($H_{\text{node}}$), parent commit chaining, branch tagging (`main`, `meta_synth_v01`), and timestamps.
- **Physical In-RAM Git Rollback**: Issuing `git rollback <commit_hash>` reads the reverse delta log and **physically overwrites the GDDR7 RAM** with the pre-patch weights ($W_{\text{old}}$) in **1 clock cycle**, instantaneously reverting the active neural network in physical memory.

### 3. On-Board M.2 NVMe Gen5 x4 Write-Ahead Logging (WAL)
- Directly connects an on-board M.2 2280/22110 NVMe SSD via a dedicated PCIe Gen5 x4 interface (~16 GB/s full duplex).
- Implements a hardware Write-Ahead Log ring buffer that commits differentials to non-volatile flash before RAM write confirmation, guaranteeing crash consistency.

### 4. Three Writer Model Interconnect Topologies
- **Top High-Bandwidth Direct Bridge (`~200 GB/s`)**: A 512-bit differential card-to-card bridge linking adjacent cards (Card A = Target, Card B = Writer) with hardware genlock synchronization.
- **Remote Network RDMA**: Dedicated shim supporting RoCEv2 / Ultra Ethernet / CXL Fabric 400G/800G frames for remote cluster writer models.
- **Host CPU / APU over CXL 3.0**: Maps the 32GB GDDR7 into the system memory map as **Host-Managed Device Memory (HDM)**, allowing local APUs to directly author weights.

### 5. 750W Zero-Droop Power Delivery Network (PDN)
- Modeled in **Verilog-AMS** with a 24-phase interleaved digital GaN VRM delivering up to **920A peak current** across dual 12V-2x6 power connectors.
- Deep on-package decoupling ($1500\,\mu\text{F}$ MLCCs) and $25\,\mu\Omega$ effective PDN impedance keep core voltage strictly above $727\,\text{mV}$ (nominal 750 mV), completely eliminating voltage droop under severe training bursts.

---

## 2. Directory Layout

```
MultiModelPrinterCard/
├── rtl/
│   ├── pkg/
│   │   └── asic_config_pkg.sv         # System parameters, multi-card roles, Top Bridge & WAL structs
│   ├── lockstep/
│   │   └── lockstep_sync_controller.sv# Monotonic 64-bit cycle clock, barrier sync, pacing
│   ├── compute/
│   │   ├── inference_core.sv          # Systolic GEMM, live model correction & delta generator
│   │   ├── weight_tracker.sv          # Real-time weight coordinate & location extraction engine
│   │   └── live_model_patch_engine.sv # Non-intrusive in-RAM weight hot-patching engine
│   ├── bridge/
│   │   └── inter_card_bridge_controller.sv # Top High-Bandwidth Bridge Controller (~200 GB/s)
│   ├── network/
│   │   └── remote_fabric_shim.sv      # Remote Network RDMA (RoCEv2) & CPU/APU writer shim
│   ├── mem/
│   │   └── gddr7_controller.sv        # 32GB GDDR7 multi-port controller (Compute, CXL.mem, DMA, NVMe, Patch)
│   ├── cxl/
│   │   └── cxl_endpoint_controller.sv # CXL 3.0 (CXL.io/cache/mem) + Direct Local RAM DMA Engine
│   ├── nvme/
│   │   └── nvme_m2_wal_engine.sv      # On-card M.2 Gen5 x4 Write-Ahead Logging (WAL) engine
│   ├── versioning/
│   │   └── dolt_merkle_tree_engine.sv # Dolt Git-style Merkle tree, commits & physical RAM rollback
│   └── top/
│       └── asic_top.sv                # Full SoC top-level integrating all subsystems
├── ams/
│   ├── gddr7_pam3_phy.vams            # Verilog-AMS continuous-time PAM3 driver, slicers & PLL
│   └── power_thermal_monitor.vams     # Verilog-AMS 750W 24-phase zero-droop PDN (<25 uOhm)
├── tb/
│   └── tb_asic_top.sv                 # Multi-Card Dual-GPU verification testbench
├── docs/
│   └── ARCHITECTURE.md                # Detailed architectural specification & schematics
└── scripts/
    └── simulate_asic.py               # Cycle-accurate in-RAM patching & Git rollback simulator
```

---

## 3. Quickstart & Simulation

### Running the Python Cycle-Accurate Simulator
The included cycle-accurate Python simulation script models physical GDDR7 RAM mutations, Git Merkle commit forging, on-board NVMe WAL sector writes, and 1-cycle physical RAM rollbacks:

```bash
python3 scripts/simulate_asic.py
```

**Sample Output**:
```
=====================================================================================
  IN-RAM MODEL PATCHING & GIT-STYLE VERSION CONTROL SIMULATION
=====================================================================================

  STEP 1: INSPECT INITIAL WEIGHT VALUES IN GDDR7 RAM
    Physical GDDR7 Address 0x00000100 = 1.000000 (Initial)
    Physical GDDR7 Address 0x00000140 = 1.000000 (Initial)

  STEP 2: PERFORM LIVE IN-PLACE RAM SURGERY & LOG TO GIT TREE
    [RAM Patch Executed] Address 0x00000100 overwritten in GDDR7 RAM:
      -> Old RAM Value : 1.000000
      -> New RAM Value : 3.141592 (Kernel Weight Pi)
      -> Git Delta Hash: 2bd4fac0d45d2de7...
      -> NVMe WAL Log  : Sector written @ LBA 0x00010000
    [RAM Patch Executed] Address 0x00000140 overwritten in GDDR7 RAM:
      -> Old RAM Value : 1.000000
      -> New RAM Value : 2.718281 (Activation Euler)
      -> Git Delta Hash: faf04add1654ca8b...
      -> NVMe WAL Log  : Sector written @ LBA 0x00010001

    [RAM Verification] Reading live mutated weights directly from GDDR7 RAM:
      GDDR7 Address 0x00000100 NOW CONTAINS: 3.141592
      GDDR7 Address 0x00000140 NOW CONTAINS: 2.718281

  STEP 3: FORGE GIT COMMIT IN DOLT MERKLE TREE
    [Git Commit Success] Commit #2
      Branch       : meta_synth_v01
      Commit Hash  : 09AE15C9AF8CA55217D016D667E4B044
      Parent Hash  : 0123456789ABCDEF0000000000000001

  STEP 4: EXECUTE GIT ROLLBACK & PHYSICALLY REVERT GDDR7 RAM
    Issuing: `git rollback 09AE15C9AF8CA55217D016D667E4B044` ...
    [Git Rollback Triggered] Reverted 2 weights in GDDR7 RAM back to parent state!

    [RAM Verification After Rollback] Reading live weights from GDDR7 RAM:
      GDDR7 Address 0x00000100 RESTORED TO: 1.000000 (Matches Initial 1.0f!)
      GDDR7 Address 0x00000140 RESTORED TO: 1.000000 (Matches Initial 1.0f!)

  STEP 5: 750W ZERO-DROOP PDN TELEMETRY DURING IN-RAM SURGERY
    Core Voltage   : 729.9 mV (Nominal: 750 mV, Safe: >= 710 mV)
    Dynamic Current: 805.0 Amperes (Across 24 Active GaN Phases)
    Card Power     : 631.8 Watts (Envelope: 750 Watts)
    Droop Alarm    : False (NO VOLTAGE DROOP DETECTED)

=====================================================================================
  IN-RAM PATCHING WITH GIT-STYLE VERSIONING: ALL CHECKS PASSED!
=====================================================================================
```

---

### Running Commercial Mixed-Signal EDA Simulators

Execute with Cadence Xcelium / AMS Designer, Synopsys VCS-AMS, or Siemens Symphony:

```bash
# Mixed-Signal Verilog-AMS + SystemVerilog Simulation
xrun -ams ams/*.vams rtl/pkg/asic_config_pkg.sv rtl/**/*.sv tb/tb_asic_top.sv -timescale 1ns/1ps
```

---

## 4. Git Remote Repository

- **Repository**: [https://github.com/TheMapleseed/MultiModelPrinterCard](https://github.com/TheMapleseed/MultiModelPrinterCard)
- **Branch**: `main`
- **Pushing upstream**:
  ```bash
  git push -u origin main
  ```
