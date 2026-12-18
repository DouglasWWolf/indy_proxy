# Indy Proxy FPGA — C++ Host & AI Integration Guide

> **Audience:** C++ engineers and AI coding assistants implementing host software for the `indy_proxy` FPGA bitstream (`xcku15p-ffve1517-3-e`).  
> **Usage in a C++ repository:** Copy this file (e.g., as `FPGA_README.md` if your repo already has a `README.md`) together with [REGISTERS.md](./REGISTERS.md), `fpga_reg.h`, and `runtime/chip_reg.h`, and add one line to your repository's `AGENTS.md` / `CLAUDE.md` (or AI rule file):  
> *"Before writing or modifying code that communicates with the Indy FPGA, read `FPGA_README.md` (this file), `REGISTERS.md`, and `fpga_reg.h`."*  
> **Companion reference:** Exact BAR0 byte offsets, widths, reset values, and ADC/DAC pin tables live in `REGISTERS.md` and `fpga_reg.h`. This guide covers the **behavioral contracts, invariants, binary memory/wire layouts, exact sequences, and hardware gotchas** verified directly against the RTL.

---

## 1. Bundle Files & System Architecture

### Files to Include in the C++ Project
| File (in `indy_proxy`) | Role |
|---|---|
| `README.md` | This document — rules, workflows, binary layouts, C++ helpers, gotchas |
| [REGISTERS.md](./REGISTERS.md) | Complete register map (all 138 BAR0 registers, bitfields, ADC/DAC tables) |
| `fpga_reg.h` | Canonical auto-generated register/bitfield macros (identical to `runtime/fpga_reg.h`) |
| `runtime/chip_reg.h` | Internal B0 sensor-chip SPI register/field macros (accessed indirectly via `REG_CHIPIO_*`) |

**Do NOT use or copy these stale/board-specific files:**
- `runtime/uw/fpga_reg.h` — obsolete copy (2026-11-24).
- `runtime/emulate_frames` line `pcireg 0x3000 0` — address `0x3000` is unmapped in the current design; emulator frames are triggered by `uw_engine` (`rs0`/`rs256`).
- `runtime/uw/test_md_stall` (`REG_MD_STALL`) — debug register no longer exists.
- `runtime/set_bit_23` and `runtime/fixup_abm.sh` — workarounds for specific prototype board/chip defects.

### Hardware Architecture & Clocks
```text
Host CPU / RAM
  ├── PCIe Gen3 x16 (10ee:903f), PF0 BAR0 (1 MiB) ──► M_AXI_B (15 AXI4-Lite slaves, MMIO)
  ├── PCIe S_AXI_B (64-bit DMA master by FPGA) ◄──── uw_fetcher (Q0, Q1) & abm_loader (0, 1)
  └── Dual 100G QSFP (CMAC 0 & 1, RDMX over UDP)
        ├── TX: frame data (4 MiB/frame, ping-ponged) + 128 B metadata + 4 B frame count
        └── RX: 1 MiB Activation Bitmaps (ABM) into ram0 (QSFP 0) & ram1 (QSFP 1)
```

| Domain | Frequency | Subsystems |
|---|---|---|
| PCIe / AXI | `250 MHz` | `xdma:4.1` (AXI Bridge), `M_AXI_B` MMIO, `S_AXI_B` DMA, `fan_tach`, `clock_mgr` ref |
| TEC | `200 MHz` | `tec_controller`, `diff_pwm` (100 kHz PWM, period = 2000), PID (10 Hz) |
| Userwave / LVDS | `192 MHz` | `uw_engine`, `uw_pulse` (`row_pulse` = 256 clks ≈ `1.333 µs`), `uw_ltc2365` |
| Chip Interface | `160 MHz` / `80 MHz` default | `chipif_clk` (runtime-programmable via `0x9008`) & `chipif_clk_div2` |

---

## 2. Non-Negotiable Rules (Invariants)

1. **Aligned 32-bit MMIO only.** `axi4_lite_slave.v` ignores `S_AXI_WSTRB`. **NEVER** issue 8-bit, 16-bit, or single 64-bit MMIO accesses; sub-word writes clobber the entire 32-bit register.
2. **64-bit registers are big-word-order.** Always place bits `[63:32]` (`_H`) at `addr + 0x0` and bits `[31:0]` (`_L`) at `addr + 0x4`.
3. **Respect atomic 64-bit ordering:**
   - `UW_TIMESTAMP` (`0x161C`): **ALWAYS read `_H` first**, then `_L` (reading `_H` latches `_L`).
   - `UW_Q0_UWC_PROVIDED` (`0x1650`) / `UW_Q1_UWC_PROVIDED` (`0x1690`): **ALWAYS write `_H` first**, then `_L` (writing `_L` commits all 64 bits).
   - `LVDS_MISS_HDR_LANES` (`0x142C`): **ALWAYS read `LVDS_MISS_HDR_STATUS` (`0x1424`) first** to pop the FIFO snapshot.
   - All other 64-bit registers are **non-atomic** — update them only while the consumer is idle/suspended.
4. **No interrupts — polling only.** `pf0_msi_enabled = false` on the XDMA bridge; do not expect MSI/MSI-X.
5. **Serialize multi-register transactions.** There is no hardware locking on shared indirect registers (`REG_CHIPIO_*`, `UW_DAC_CHANNEL`/`UW_DAC_VALUE`, `LVDS_LANE_SELECT`/`LVDS_CAL_WORD`/`LVDS_FRAMING_BER`, `EEPROM_*`) or 64-bit `_H`/`_L` pairs. Guard each subsystem (or all MMIO) with a mutex in multithreaded C++.
6. **Check for a dead PCIe link.** Reading `0xFFFFFFFF` from a valid register (e.g., `RTL_MAJOR` or `0x1000`) indicates a dropped link / hot-reset is required.
7. **DMA buffers must be physically/IOVA contiguous and 4 KiB-aligned.** The FPGA issues raw 64-bit bus reads on `S_AXI_B` (4 KiB bursts). Pass DMA/physical bus addresses, never virtual addresses. Flush/fence host memory before writing any FPGA doorbell register (`UW_Q*_UWC_PROVIDED`, `REG_LOAD_ABM_VIA_PCI`).
8. **Never read `REG_FORCE_SMEM` (`0x1010`).** It is strictly write-only and returns AXI `DECERR` on read.
9. **Check `EEPROM_IDLE == 1` before writing `EEPROM_CMD`.** Writing while busy returns AXI `SLVERR`.
10. **Watch unreset registers.** The following are **not** cleared on `resetn == 0` and must be written before use: `REG_CHIPIO_{ADDR,DATA,CMD}`, `MC_{RFD,RMD}_{ADDR,SIZE}`, `MC_RFC_ADDR`, `MC_{FRAME,PACKET}_SIZE`, `MC_PACKETS_PER_GROUP`, `UW_DAC_CHANNEL`, `UW_Q{0,1}_UWC_PROVIDED`, `SEMU_SIM_SELECT`, `SEMU_LOAD_F{0,1}`, `SEMU_START`, `SEMU_HARD_STOP`.
11. **Do not confuse the two switch bitmaps.** `UserwaveCommand::analog_flags` (byte 50) puts `vpretop_sw` at bit 0 and `liq_sw` at bit 4; `UW_SWITCH_MASK` / `UW_MANUAL_SWITCHES` put `liq_sw` at bit 0 and `vpretop_sw` at bit 1.
12. **Do not confuse W1C with RW.** For `UW_ERRORS`, `UW_LIQI_FIFO_OVR`, `TEC_TS{0,1}_ERROR`, `CHIP_DETECT.clamp_opened`, and `TEC_STATUS.oc_latched`, write `1` **only** to the bits you want to clear (never read-modify-write and write back unrelated set bits).

---

## 3. MMIO Layer & `fpga_reg.h` Descriptor Helpers

Both `fpga_reg.h` and `runtime/chip_reg.h` encode every register and bitfield as a 64-bit unsigned descriptor (`0xWWPP_0000_0000_AAAA`):
- `bits [63:56]` (`WW`): width in bits (`0x00` = 32-bit whole reg, `0x40` = 64-bit whole reg, `1..32` = bitfield).
- `bits [55:48]` (`PP`): LSB bit offset (`0..31`).
- `bits [47:0]` (`AAAA`): byte offset (relative to BAR0 for `fpga_reg.h`, or SPI address for `chip_reg.h`).

```cpp
#include <atomic>
#include <cstddef>
#include <cstdint>
#include "fpga_reg.h"

struct RegDesc {
    uint8_t  width;
    uint8_t  pos;
    uint32_t addr;

    static constexpr RegDesc decode(uint64_t spec) noexcept {
        return {
            static_cast<uint8_t>((spec >> 56) & 0xFFu),
            static_cast<uint8_t>((spec >> 48) & 0xFFu),
            static_cast<uint32_t>(spec & 0xFFFF'FFFFu),
        };
    }
    constexpr bool is_64bit() const noexcept { return width == 64 && pos == 0; }
    constexpr bool is_field() const noexcept { return width > 0 && width <= 32; }
    constexpr uint32_t mask() const noexcept {
        return (width >= 32) ? 0xFFFF'FFFFu : (((1u << width) - 1u) << pos);
    }
};

class IndyMmio {
public:
    static constexpr size_t kBar0Size = 1u << 20; // 1 MiB

    explicit IndyMmio(void* bar0_base) noexcept
        : base_(static_cast<volatile uint8_t*>(bar0_base)) {}

    uint32_t read32(uint32_t offset) const noexcept {
        // Assert/ensure (offset & 3u) == 0 && offset + 4 <= kBar0Size
        return *reinterpret_cast<volatile uint32_t*>(base_ + offset);
    }

    void write32(uint32_t offset, uint32_t value) const noexcept {
        *reinterpret_cast<volatile uint32_t*>(base_ + offset) = value;
    }

    // Big-word order: _H at +0x0, _L at +0x4 (matches UW_TIMESTAMP & UW_Q*_UWC_PROVIDED atomicity)
    uint64_t read64(uint64_t spec) const noexcept {
        const auto d = RegDesc::decode(spec);
        const uint32_t hi = read32(d.addr);
        const uint32_t lo = read32(d.addr + 4u);
        return (static_cast<uint64_t>(hi) << 32) | lo;
    }

    void write64(uint64_t spec, uint64_t value) const noexcept {
        const auto d = RegDesc::decode(spec);
        write32(d.addr, static_cast<uint32_t>(value >> 32));
        write32(d.addr + 4u, static_cast<uint32_t>(value & 0xFFFF'FFFFu));
    }

    uint32_t read_field(uint64_t spec) const noexcept {
        const auto d = RegDesc::decode(spec);
        const uint32_t raw = read32(d.addr);
        return d.is_field() ? ((raw & d.mask()) >> d.pos) : raw;
    }

    // Do NOT call on registers containing W1C bits; write only the target bit via write32() instead.
    void write_field(uint64_t spec, uint32_t value) const noexcept {
        const auto d = RegDesc::decode(spec);
        if (!d.is_field()) { write32(d.addr, value); return; }
        const uint32_t cur = read32(d.addr);
        write32(d.addr, (cur & ~d.mask()) | ((value << d.pos) & d.mask()));
    }

private:
    volatile uint8_t* base_;
};
```

> **Linux note:** When mapping `/sys/bus/pci/devices/.../resource0` (BAR0) as uncacheable MMIO on x86-64, ordinary `volatile` 32-bit loads/stores are strongly ordered relative to each other; on ARM64 add explicit `dsb`/platform MMIO barriers. Always issue `std::atomic_thread_fence(std::memory_order_release)` (and DMA cache clean if non-coherent) before writing a doorbell register.

---

## 4. Device Discovery & Bitstream Identification

- **PCIe ID:** Vendor `0x10EE` (Xilinx/AMD), Device `0x903F`, PF0 BAR0 = `1 MiB`.
- **Sanity check:** Read `RTL_TYPE` (`0x0014`) and `REG_LOAD_ABM_VIA_PCI` (`0x1000`); if `0xFFFFFFFF`, the PCIe link is down and requires a PCIe hot reset.
- **Version check:** Read `RTL_MAJOR`, `RTL_MINOR`, `RTL_BUILD`, `RTL_RCAND` (`0` for genuine release), `RTL_DATE` (`month=[31:24]`, `day=[23:16]`, `year=[15:0]`, binary integers), `RTL_TIME` (`hour=[23:16]`, `min=[15:8]`, `sec=[7:0]`), and 5 consecutive 32-bit words starting at `RTL_GIT_HASH` (`0x0040` = MSB `[159:128]` ... `0x0050` = LSB `[31:0]`).
- **Expected `RTL_TYPE`:** currently `121426` (`0x0001_DA52`).

---

## 5. Userwave Engine, DACs, Switches & LIQI (`0x1600`)

### 5.1 Timing & 1-Command DAC Pipeline
- `uw_engine` runs at **192 MHz** and steps on rising edges of `row_pulse` (generated by `uw_pulse.v` every **256 clocks ≈ `1.333 µs`**, 50% duty cycle).
- When `pa_sync` is present, `uw_pulse` phase-locks `row_pulse` to rise ~2 clocks before `pa_sync` (suppressing one pulse on a resync jump). **When `pa_sync` is absent, `row_pulse` still free-runs every 256 clocks**; a 9-bit watchdog (512 clocks ≈ `2.67 µs`) clears `UW_PA_SYNC_ALIVE` and latches `UW_ERRORS.pa_sync_fail` if `!halted`.
- **Two-stage pipeline (`uwc[0]`, `uwc[1]`):**
  - `uwc[0]` supplies the **16-bit DAC voltages**, which are shifted into the LTC2656 input registers during the preceding UWC (`pgm_dacs_stb` at `tick_count == 0`) and latched onto the DAC pins on the *next* `pgm_dacs_stb` (the start of the following UWC).
  - `uwc[1]` supplies **everything else** (switches, delays, precharge, reads, LIQI capture trigger, `cmd_duration`, metadata).
  - Because SPI programming of all 8 channels on both DACs takes up to 4 ticks, **`cmd_duration` MUST be `>= 4`**. If `< 4`, `UW_ERRORS.short_uwc` latches and hardware clamps duration to `4`.
- **Signal update edges within a UWC:**
  - `pre0`, `pre256`, `rs0`, `rs256` assert **before** the rising edge of `row_pulse` (so the sensor chip can sample them on the rising edge) and clear on the falling edge (128 clocks later).
  - `liq_sw`, `vpretop_sw`, `vprebot_sw`, `refp_sw`, `refn_sw`, `glb_pre_sw`, `liqi_capture_stb`, and `pgm_dacs_stb` update **on** the rising edge of `row_pulse`.
  - Precharge windows assert at `*_start` and de-assert at `*_start + *_duration` (when `*_duration != 0`).
  - `rs0` / `rs256` fires at `tick_count == read_start_time` when `read_en == 1` (`read_phase == 0` → `rs0`, `1` → `rs256`), emitting one 128-byte metadata record and suppressing SMEM writes for **257 `row_pulse` ticks** (`~343 µs`).
- **Halt & underflow behavior:** Both insert internal `uwc_nop` commands (`cmd_duration = 4`, `*_sw_delay = 0xFFFF`, `read_generated_flag = 1`, `read_safe_halting_point = 1`) that **hold the previous DAC voltages and switch states steady** (they do **not** drop outputs to zero). Only hardware reset (`resetn == 0`) zeroes them. `UW_TIMESTAMP` resets to and holds `0` while halted.

### 5.2 Exact 64-Byte `UserwaveCommand` & 128-Byte `MetadataRecord` (Little-Endian)
Derived directly from `uw_decode_uwc.v` and `uw_engine.v:443-455`. Every field is naturally aligned (zero padding; do **not** put `alignas(64)` on `UserwaveCommand` itself or embedding it inside `MetadataRecord` will shift offset 8).

```cpp
// Bit masks for UserwaveCommand::read_flags (byte 6)
constexpr uint8_t kUwcReadEn            = 1u << 0;
constexpr uint8_t kUwcReadPhase         = 1u << 1; // 0 = rs0, 1 = rs256
constexpr uint8_t kUwcReadBright        = 1u << 2;
constexpr uint8_t kUwcReadSafeHaltPoint = 1u << 3;
constexpr uint8_t kUwcReadGenerated     = 1u << 4; // set by FPGA on uwc_nop; set 0 from host

// Bit mask for UserwaveCommand::liqi_flags (byte 14)
constexpr uint8_t kUwcLiqiCaptureEn     = 1u << 0;

// Bit masks for UserwaveCommand::analog_flags (byte 50)
// WARNING: DIFFERENT BIT ORDER from UW_SWITCH_MASK / UW_MANUAL_SWITCHES!
constexpr uint8_t kUwcSwVpretop         = 1u << 0;
constexpr uint8_t kUwcSwVprebot         = 1u << 1;
constexpr uint8_t kUwcSwRefp            = 1u << 2;
constexpr uint8_t kUwcSwRefn            = 1u << 3;
constexpr uint8_t kUwcSwLiq             = 1u << 4;

struct UserwaveCommand {
    uint32_t cmd_index;                 // byte  0
    uint16_t cmd_duration;              // byte  4 (MUST be >= 4)
    uint8_t  read_flags;                // byte  6
    uint8_t  read_reserved1;            // byte  7 (0)
    uint16_t read_start_time;           // byte  8
    uint16_t read_characterization_id;  // byte 10
    uint16_t read_data_type;            // byte 12
    uint8_t  liqi_flags;                // byte 14
    uint8_t  liqi_reserved1;            // byte 15 (0)
    uint16_t liqi_capture_delay;        // byte 16
    uint16_t nsa_cmd_index;             // byte 18
    uint16_t vpretop_a;                 // byte 20
    uint16_t vpretop_b;                 // byte 22
    uint16_t vpretop_sw_delay;          // byte 24 (set 0xFFFF to leave unchanged)
    uint16_t vprebot_a;                 // byte 26
    uint16_t vprebot_b;                 // byte 28
    uint16_t vprebot_sw_delay;          // byte 30
    uint16_t refp_a;                    // byte 32
    uint16_t refp_b;                    // byte 34
    uint16_t refp_sw_delay;             // byte 36
    uint16_t refn_a;                    // byte 38
    uint16_t refn_b;                    // byte 40
    uint16_t refn_sw_delay;             // byte 42
    uint16_t liq_a;                     // byte 44
    uint16_t liq_b;                     // byte 46
    uint16_t liq_sw_delay;              // byte 48
    uint8_t  analog_flags;              // byte 50
    uint8_t  analog_reserved1;          // byte 51 (0)
    uint16_t roll_pre_top_duration;     // byte 52
    uint16_t roll_pre_top_start;        // byte 54
    uint16_t roll_pre_bot_duration;     // byte 56
    uint16_t roll_pre_bot_start;        // byte 58
    uint16_t glb_pre_duration;          // byte 60
    uint16_t glb_pre_start;             // byte 62
};
static_assert(sizeof(UserwaveCommand) == 64);

struct MetadataRecord {
    uint64_t        timestamp_192mhz;   // byte  0 (0 if emitted while halted)
    UserwaveCommand uwc;                // byte  8 (snapshot of uwc[1])
    uint8_t         reserved[56];       // byte 72 (always 0)
};
static_assert(sizeof(MetadataRecord) == 128);
static_assert(offsetof(MetadataRecord, uwc) == 8);
```

### 5.3 Queue Fetcher (`uw_fetcher`) & 4 KiB Alignment Contract
- `UWC_BLOCK = 64` UWCs (`4096` bytes); internal FIFO depth = `128` UWCs (2 blocks).
- `UW_Q{0,1}_HOST_ADDR` **MUST be 4096-byte aligned** (`addr & 0xFFF == 0`).
- `UW_Q{0,1}_HOST_CAPACITY` **MUST be a power of 2** (in UWCs, recommended `>= 64`). Its reset value is `0x8000_0000` (128 GiB) — **always overwrite it** with your actual buffer capacity in UWCs.
- `UW_Q{0,1}_HOST_ADDR` and `UW_Q{0,1}_HOST_CAPACITY` are **silently ignored (`OKAY`)** if written while `UW_Q{0,1}_SUSPEND == 0`.
- **Multiple-of-64 streaming rule (`uw_fetcher.v:236-254`):** Whenever `0 < uwc_unfetched < 64` and the FIFO has `>= 64` free slots, the fetcher immediately issues a short burst for the remainder. Because it checks `M_AXI_ARADDR[11:0] != 0` on every burst start, **every intermediate increment of `UW_Q{0,1}_UWC_PROVIDED` MUST leave it a multiple of 64**. Only the **final** update of a finite waveform (before suspending and resetting the queue) may be a non-multiple of 64.
  - *Example:* `0 → 128 → 130` succeeds (2-UWC tail), but a subsequent `130 → 132` starts at offset `130 * 64 = 0x2080` and trips `UW_ERRORS.q{0,1}_alignment`!
- **`UW_Q{0,1}_UWC_PROVIDED` is a monotonic 64-bit cumulative count** (not a delta and not wrapped to `capacity`). The FPGA computes `index = uwc_fetched & (capacity - 1)`. Always ensure `new_provided - old_provided <= read32(UW_Q{0,1}_UWC_HOST_FREE)` and write `_H` then `_L`.
- **`q_active` semantics:** Asserts once `uwc_provided > 0` **and** (`uwc_fetched == uwc_provided` or `uwc_fetched >= 128`). Once set, `q_active` **stays `1` until `UW_Q{0,1}_SUSPEND = 1`** (even after an underflow).

### 5.4 Exact Userwave Sequences
**Initialize & start queue `q` (`0` or `1`):**
1. `write32(UW_CTL_COMMAND, 0)` (unsafe halt); poll until `read_field(UW_STATUS_halted) == 1`.
2. Suspend both queues: `write32(UW_Q0_SUSPEND, 1)`, `write32(UW_Q1_SUSPEND, 1)`.
3. For each queue: `write64(UW_Q{q}_UWC_PROVIDED, 0)`, `write64(UW_Q{q}_HOST_ADDR, dma_addr)`, `write32(UW_Q{q}_HOST_CAPACITY, cap_uwcs)`.
4. Release manual overrides if using UWC control: `write32(UW_DAC_MASK, 0)`, `write32(UW_SWITCH_MASK, 0)`.
5. Clear sticky errors: `write32(UW_ERRORS, 0x3F)`.
6. Copy initial `N` UWCs into the DMA buffer (ring offset `0..N-1`); **memory fence / cache flush**.
7. `write64(UW_Q{q}_UWC_PROVIDED, N)` (`_H` then `_L`).
8. Un-suspend queue: `write32(UW_Q{q}_SUSPEND, 0)`.
9. Optionally wait until `UW_STATUS.q{q}_active == 1`. (If you issue a run command earlier while halted, `uw_engine` waits halted until `q_active` asserts; if running on the other queue, it stays on that queue until `q_active` asserts.)
10. Start: `write32(UW_CTL_COMMAND, q == 0 ? 2 : 3)` (safe run) or `4`/`5` (unsafe run).

**Seamless queue switch (e.g., Q0 → Q1):**
1. While Q0 runs, ensure `UW_Q1_SUSPEND == 1`, load Q1's buffer, fence, set `UW_Q1_UWC_PROVIDED = N1`, set `UW_Q1_SUSPEND = 0`.
2. Wait for `UW_STATUS.q1_active == 1` (optional).
3. Write `UW_CTL_COMMAND = 3` (safe switch — transitions at the end of a UWC with `read_safe_halting_point == 1`) or `5` (unsafe switch — transitions at the end of the current UWC).
4. Poll until `read_field(UW_STATUS_queue) == 1`. Only then suspend/re-use Q0.

**Safe vs. unsafe halt:**
- Write `UW_CTL_COMMAND = 1` (safe halt) or `0` (unsafe halt); poll until `UW_STATUS.halted == 1`.
- *Caution:* Safe halt/switch waits indefinitely if no upcoming UWC has `read_safe_halting_point == 1` (unless an underflow occurs, since `uwc_nop` has it set).

### 5.5 Manual DAC & Switch Overrides
- **DACs (two LTC2656-16, 16 channels total, `0x0000`–`0xFFFF`):**
  - `write32(UW_DAC_CHANNEL, ch)` then `write32(UW_DAC_VALUE, code)`. Writing `UW_DAC_VALUE` **automatically sets bit `ch` in `UW_DAC_MASK` to `1`**.
  - Because `uw_dual_ltc2656` updates at `tick_count == 0` and latches on the *next* update, a manual write while halted takes up to **2 `uwc_nop` cycles (8 `row_pulse` ticks ≈ `10.7 µs`)** to appear on the physical pin.
  - `uw_dual_ltc2656` selects the **external** DAC voltage reference on `U58`/`U61` — confirm the exact board `VREF` from schematic `752-00063-0001` Rev A before converting codes to volts.
  - Channel 8 (`VB`) has no UWC source (manual-only; reads `0` when unmasked). Channels 4–7 and 13 are unused.
- **Switches (6 bits in `UW_SWITCH_MASK` / `UW_MANUAL_SWITCHES`):**
  - Bit map: `0 = liq_sw`, `1 = vpretop_sw`, `2 = vprebot_sw`, `3 = refp_sw`, `4 = refn_sw`, `5 = glb_pre_sw`.
  - **Write `UW_MANUAL_SWITCHES` *before* setting the corresponding bit in `UW_SWITCH_MASK`** so the pin doesn't glitch to a stale state. Overrides take effect on the **very next 192 MHz clock** (not gated by `row_pulse`).

### 5.6 LIQI Capture (`0x16C0`–`0x16D4`, LTC2365 12-bit)
- Configure `UW_LIQI_MAX_SAMPLES` (FIFO depth is **8192**) and `UW_LIQI_SAMPLE_PERIOD` (in µs; hardware clamps values `< 2` to **`2` µs** = 500 kSPS max) before triggering.
- Clear `UW_LIQI_FIFO_OVR` by writing `1` (not cleared automatically by retriggering).
- Triggering via a UWC with `liqi_capture_en = 1` **resets the FIFO (16 clocks) and discards any unread samples**.
- Drain after capture by reading `UW_LIQI_FIFO_COUNT` and popping `UW_LIQI_FIFO` (or looping until it returns `0xFFFF`). Valid samples occupy bits `[11:0]`.

---

## 6. 100G Ethernet / Mindy Core RDMX Streaming (`0x1100`, `0x1700`)

### 6.1 Dual-QSFP Architecture & Hardcoded Network Headers
- Poll `ETH_LINK_STATUS` (`0x1700`): bit `0` = QSFP 0 link up, bit `1` = QSFP 1 link up.
- `ping_ponger` alternates groups of `MC_PACKETS_PER_GROUP` packets (each `MC_PACKET_SIZE` bytes) between QSFP 0 (`rdmx_shim_0`) and QSFP 1 (`rdmx_shim_1`). Each port therefore transmits **half** of every frame (`MC_FRAME_SIZE / 2` bytes), writing sequentially starting at `MC_RFD_ADDR` on its own destination receiver.
- After all packets of a frame's half are sent, **each** `rdmx_shim` emits:
  1. One **128-byte** metadata packet (`MetadataRecord`) to `MC_RMD_ADDR + md_ptr` on `MC_MD_UDP_PORT` (`flags = 0x00`).
  2. One **4-byte** little-endian `uint32_t` **1-based** frame counter (`FRAME_COUNT + 1`) to `MC_RFC_ADDR` on `MC_FC_UDP_PORT` (`flags = 0x01`, requesting a receiver memory fence before writing the counter).
- **Hardcoded TX Ethernet/IP/UDP fields (`rdmx_xmit_be.v`):**
  - `DST_MAC = FF:FF:FF:FF:FF:FF`
  - `SRC_MAC = C4:00:AD:00:00:00` (QSFP 0), `C4:00:AD:00:00:01` (QSFP 1)
  - `SRC_IP = 10.1.1.2`, `DST_IP = 10.1.1.255`, `IP ID = 0xDEAD`, `TTL = 64`, `DF = 1`
  - `UDP src port = 1000`, `UDP checksum = 0`

### 6.2 Configuration Constraints
- **Valid `MC_PACKET_SIZE` values:** **MUST** be in `{64, 128, 256, 512, 1024, 2048, 4096, 8192}` (typically `0x1000` = 4096). Any other value silently sets `packets_per_frame = 1`.
- **Typical values:** `MC_FRAME_SIZE = 0x0040_0000` (4 MiB), `MC_PACKET_SIZE = 0x1000`, `MC_PACKETS_PER_GROUP = 4`.
- **Ring wrap:** `fd_ptr` advances by `MC_PACKET_SIZE` and wraps to `0` when `fd_ptr + MC_PACKET_SIZE >= MC_RFD_SIZE`. `md_ptr` advances by `128` and wraps to `0` when `md_ptr + 128 >= MC_RMD_SIZE`. Make both ring sizes exact multiples of their step sizes (and `MC_RFD_SIZE` a multiple of `MC_FRAME_SIZE / 2`).
- **UDP port steering (buckets):** `dst_port = MC_FD_UDP_PORT_BASE + fd_bucket`. `MC_FD_BUCKET_COUNT` **MUST be a power of 2**. `fd_bucket` advances `(fd_bucket + 1) & (MC_FD_BUCKET_COUNT - 1)` when `MC_FD_BUCKET_SIZE` frames have been placed in it **or** when a period of `MC_FRAMES_PER_PERIOD` frames finishes (no bucket spans two periods).
- **No soft reset:** `MC_FRAME_COUNT_{0,1}`, `fd_ptr`, and `md_ptr` only reset on FPGA `resetn == 0`. Configure all `MC_*` registers before enabling sensor/emulator reads.

### 6.3 64-Byte RDMX Wire Header (Big-Endian / Network Byte Order)
All 64 bytes of the header (42 B Eth/IPv4/UDP + 22 B RDMX) are transmitted big-endian. Payload bytes immediately follow in native (little-endian) order with **no** byte swap.

| UDP Payload Offset | Size | Field | Endian | Value / Meaning |
|---|---|---|---|---|
| `0` | 2 B | `magic` | BE | `0x0122` |
| `2` | 8 B | `target_addr` | BE | Remote 64-bit byte address |
| `10` | 2 B | `seq_num` | BE | Incrementing 16-bit packet sequence number |
| `12` | 4 B | `user_field` | BE | 1-based `frame_count` (`FRAME_COUNT + 1`) |
| `16` | 1 B | `flags` | — | `0x01` = memory fence (set on frame-counter packet); `0x00` otherwise |
| `17` | 5 B | `reserved` | — | Always `0` |
| `22` | `N` B | `payload` | LE | Raw frame data, 128 B `MetadataRecord`, or 4 B `uint32_t` frame count |

---

## 7. Activation Bitmap (ABM) & SMEM Loading (`0x1000`)

- **Size & layout:** Exactly **`1 MiB` (`0x10_0000` = 1,048,576 bytes)** = 512 rows × 8 banks × 256-byte chunks (4,096 chunks, 1 bit per cell). Ordered **row-major**:
  ```text
  chunk_index = (row << 3) | bank     // row: 0..511, bank: 0..7
  byte_offset = chunk_index * 256     // 64 little-endian uint32_t words per chunk
  ```
- **Dual-buffer bitwise-OR (`abm_manager_if.v`, `abm_notifier.v`):** The FPGA holds two 1 MiB ABM RAMs (`ram0`, `ram1`) and reads their **bitwise OR (`ram0 | ram1`)**. An SMEM update starts **only when both buffers have been updated equally often** (`abm0_counter == abm1_counter != abmx_counter`).
- **Diff cache (`SMC`):** Hardware compares each 256-byte chunk against its internal SMEM cache and only writes differing chunks (or all 4,096 chunks if `REG_FORCE_SMEM = 1` was pulsed before the ABM arrives). HSI writes whole 256-byte chunks; SPI writes only differing 32-bit words.
- **Automatic pause during reads:** SMEM writes automatically stall during the 257-tick (`~343 µs`) readout window after each UWC `rs0`/`rs256`.

### Loading a Full 1 MiB ABM Over PCIe (Race-Free Sequence)
1. Ensure sensor chip is powered on (`CHIP_POWER_STATE == 1`).
2. Populate a **1 MiB, 4 KiB-aligned, contiguous, non-zero** DMA buffer (`REG_ABM_HOST_ADDR == 0` is silently ignored by `abm_loader.v:145`). Memory fence / cache flush.
3. Configure transport: `write32(REG_SELECT_HSI, 1)` (HSI; `0` for SPI).
4. Optional full flush (recommended on first load after power-on): `write32(REG_FORCE_SMEM, 1)`. **Do not read `REG_FORCE_SMEM`.**
5. Snapshot `const uint32_t prev_abm = read32(REG_ABM_COUNT);`.
6. `write64(REG_ABM_HOST_ADDR, dma_addr)`.
7. `write32(REG_LOAD_ABM_VIA_PCI, 3)` — loads **both** `ram0` and `ram1` (so `X | X = X` and both counters increment).
8. Poll until `read32(REG_LOAD_ABM_VIA_PCI) == 0` **AND** `read32(REG_ABM_COUNT) != prev_abm`.
9. Poll until `read32(REG_SMEM_BUSY) == 0`. *(Skipping step 8 races ahead of the 1 MiB DMA while `REG_SMEM_BUSY` is still `0`!)*
10. Optionally inspect `REG_SMEM_ROWS_UPD` and `REG_SMEM_WORDS_UPD`.

### Loading an ABM Over 100G RDMX
- Send RDMX UDP packets (`magic = 0x0122`, destination port **`11111` or `32002`**, `target_addr` in `0x00000..0xFFFFF`) into QSFP 0 (`ram0`) and QSFP 1 (`ram1`) with the other half's unowned bits set to `0`.
- Each buffer's update trigger (`abm{0,1}_updated`) fires on `last_word_written` (the final 64-byte word of the 1 MiB RAM, `0x0F_FFC0`). Ensure that final packet is delivered last so `abm_ready` does not fire on a partial buffer.

---

## 8. Sensor-Chip Power & Indirect SPI (`0x1200`, `0x1014`–`0x101C`)

### Power & Reset Sequence
- **Power on:** Optionally check/clear `CHIP_DETECT` (`clamp_opened` W1C via `write32(CHIP_DETECT, 1u << 1)`), configure `CHIP_DETECT_CTL` (`0` = enforce clamp & chip interlocks; `3` = bypass both for bench testing), write `CHIP_POWER_CTL = 1`, poll `CHIP_POWER_STATE == 1`, then sleep ~1 s before SPI/readout bring-up.
  - Default auto power-up delays: `10 ms` each (`VDDIO → VDD → VDDLVDS → VDDA`, then level shifters + `CHIP_RESET` release).
- **Power off:** Write `CHIP_POWER_CTL = 0`, poll `CHIP_POWER_STATE == 0` (default fall delays sum to `1600 ms`: `50 + 50 + 1000 + 500 ms`).
- **Reset pulse:** `write32(CHIP_RESET, 1)` (any non-zero asserts), sleep `100 ms`, `write32(CHIP_RESET, 0)`.
- **Manual mode hazard:** In `CHIP_POWER_CTL`, `CHIP_POWER_STATE` stays `0` when rails are enabled manually, and clearing `manual` (`1 → 0`) immediately cuts all rails and clears `power_ctl`.

### Indirect SPI Register Access (`runtime/chip_reg.h`)
The FPGA automatically calls `byte_swap()` on `REG_CHIPIO_DATA` — pass and read normal host-endian `uint32_t` values. Bit 0 (read) takes priority over bit 1 (write) if both are set.

```cpp
// Caller MUST hold the chip-SPI mutex across the entire call.
uint32_t chip_read32(const IndyMmio& mmio, uint32_t chip_addr) {
    mmio.write32(REG_CHIPIO_ADDR, chip_addr);
    mmio.write32(REG_CHIPIO_CMD, 1u); // 1 = read (use 5 to auto-inc addr by 4)
    while (mmio.read32(REG_CHIPIO_CMD) != 0u) { /* yield/sleep with timeout */ }
    return mmio.read32(REG_CHIPIO_DATA);
}

void chip_write32(const IndyMmio& mmio, uint32_t chip_addr, uint32_t value) {
    mmio.write32(REG_CHIPIO_ADDR, chip_addr);
    mmio.write32(REG_CHIPIO_DATA, value);
    mmio.write32(REG_CHIPIO_CMD, 2u); // 2 = write (use 6 to auto-inc addr by 4)
    while (mmio.read32(REG_CHIPIO_CMD) != 0u) { /* yield/sleep with timeout */ }
}

void chip_write_field(const IndyMmio& mmio, uint64_t chip_spec, uint32_t value) {
    const auto d = RegDesc::decode(chip_spec);
    if (!d.is_field()) { chip_write32(mmio, d.addr, value); return; }
    const uint32_t cur = chip_read32(mmio, d.addr);
    chip_write32(mmio, d.addr, (cur & ~d.mask()) | ((value << d.pos) & d.mask()));
}
```

### Chip Readout Bring-Up Note (`runtime/enable_capture`)
- **Critical ordering:** Power up all 8 LVDS banks (`LVDSIF_IOCTRL_data_pd = 0`) **before** enabling `pa_sync` (`SRDWR_PA_MODE_*`); otherwise the `pa_sync` waveform is corrupted.
- Refer to `runtime/enable_capture` for the full bench sequence (`B{0..7}_LVDSIF_CTRL = 0xFF`, `B{0..7}_SRDWR_BANK1M_PD = 4`, `GPIO_CTRL_*`, `SRDWR_PA_MODE_*`, `SRDWR_HEADER_PATTERN = 0x0FAA0FAA`, `SRDWR_FRAME_WINDOW`, `SRDWR_READ_ENABLE = 1`).
- *Verify on silicon:* `runtime/enable_capture` writes `SRDWR_READ_CONTROL0_header_dis = 1` with the comment *"Enable headers in all lanes"*, while `runtime/chip_reg.h` documents `1` as disabling header/footer insertion. Confirm expected polarity against B0 chip documentation.

---

## 9. LVDS Calibration, PRBS & Framing (`0x1400`)

- **Calibration write:** Verify `read32(LVDS_CAL_WEN) != 0` (3 bits, 1 per HSSIO bank), write 64-bit `LVDS_CAL_MASK`, then write `LVDS_CAL_WORD` (`(bitslip << 9) | delay`, `bitslip ∈ [0, 7]`, `delay ∈ [0, 511]`). Read back a single lane via `LVDS_LANE_SELECT = 0..63` then `LVDS_CAL_WORD`.
- **Idle alignment (`LVDS_ALIGN_ERR`):** `lvds_align_detect.v` checks each lane for alternating `0xF0`, `0x55`. `LVDS_ALIGN_ERR` **is sticky** and cleared by `write32(LVDS_CLEAR_ERRORS, 1)`.
- **PRBS-15 (`LVDS_PRBS_ERR`) — RTL gotcha:** Enable PRBS on the chip with `B{0..7}_LVDSIF_CTRL = 0x00FF00FF` (normal: `0x000000FF`). Note `lvds_prbs_check.v:51` writes `prbs_err[lane] <= clear_errors ? 0 : data[lane] != lfsr[lane][7:0];` — it is **NOT OR-latched** (it reflects only the single most recent clock cycle, so infrequent bit errors can be missed when polling `LVDS_PRBS_ERR`).
- **Missing-header FIFO:** Loop `while (read32(LVDS_MISS_HDR_STATUS) == 1) { frame = read32(LVDS_MISS_HDR_FRAME); lanes = read64(LVDS_MISS_HDR_LANES); }`.
- **Framing BER:** Write **any** value to `LVDS_FRAMING_BER` to snapshot counters, then iterate `LVDS_LANE_SELECT = 0..63` reading `LVDS_FRAMING_BER`.

---

## 10. Sensor Emulator (`0x1500`)

- Two looping **16,384 × 32-bit** pattern FIFOs (`SEMU_PATTERN_WIDTH` returns `4` bytes). Each popped word is written back into the FIFO automatically so patterns repeat continuously.
- Each emulated frame is `65,536` cycles × 64 bytes = **4 MiB** (16-cycle header, payload with each 4-byte pattern replicated to 8 bytes and cell-interleaved, 4-cycle footer).
- Setting `SEMU_SIM_SELECT = 1` switches **both** the 64 LVDS lanes **and** `pa_sync` to the emulator.

**Sequence:**
1. `write32(SEMU_HARD_STOP, 1)`; wait until `read32(SEMU_ACTIVE_FIFO) == 0`.
2. Reset FIFOs: `write32(SEMU_FIFO_CTL, 3)`, `write32(SEMU_FIFO_CTL, 0)` (cannot reset an active FIFO).
3. Poll until `(read32(SEMU_FIFO_STAT) & 0x3u) == 0x3u` (**always mask `0x3`**; upper bits are unassigned).
4. Push 32-bit words to `SEMU_LOAD_F0` (and/or `F1`); verify `SEMU_F0_COUNT`.
5. Configure `MC_*` registers, write `SEMU_START = 1` (FIFO 0) or `2` (FIFO 1), write `SEMU_SIM_SELECT = 1`.
6. Trigger frames via `uw_engine` (`rs0`/`rs256`). Write `SEMU_START = 0` for graceful stop after the active FIFO finishes, or `SEMU_HARD_STOP = 1` to stop after the current frame. *(Only `0..2` are valid in `SEMU_START`; RTL uses bits `[1:0]`, so `3` is a no-op and `>= 4` wraps modulo 4.)*

---

## 11. TEC & Temperature Sensors (`0x1C00`)

- **Fixed-point conversions:**
  ```cpp
  // Requires <algorithm>, <cmath>, <cstdint>
  // External diode temp (Q8.2 signed °C, -64.00..+191.75 °C, 0.25 °C/LSB)
  // Always check TEC_TS{n}_ERROR == 0 first (hardware returns 0 on error!).
  double q8_2_to_celsius(uint32_t raw) noexcept {
      return static_cast<double>(static_cast<int32_t>(raw)) / 4.0;
  }
  // Internal temp (signed °C, -64..+191 °C); check (TEC_TS{n}_ERROR & 1) == 0 first.
  int32_t int_temp_celsius(uint32_t raw) noexcept {
      return static_cast<int32_t>(raw);
  }
  // Q12.6 signed (18-bit, [-2048.0, +2047.984375], LSB = 1/64) for SETPOINT, KP, KI, KD
  uint32_t to_q12_6(double v) noexcept {
      const int32_t q = static_cast<int32_t>(std::llround(v * 64.0));
      return static_cast<uint32_t>(std::clamp(q, -(1 << 17), (1 << 17) - 1)) & 0x3'FFFFu;
  }
  ```
- **Duty cycle scale:** `0..2000` (100 kHz differential PWM at 200 MHz); **`1000` = neutral**, **`> 1000` = heat**, **`< 1000` = cool**. Hardware clamps output to **`[100, 1900]`** (5%–95%).
- **Soft ramp & faults (`tec_driver.v`, `diff_pwm.v`):**
  - Enabling ramps both `pwm_a` and `pwm_b` from `1` to `1000` over **10 ms** before applying manual/PID control.
  - Overcurrent trips after `async_oc` stays continuously high for **6 µs**; `TEC_STATUS.oc_fault` remains high for **3 s** after it clears.
  - Any of `oc_latched`, `TEC_ENABLE == 0`, or (in PID mode) a sensor error / `TEC_TEMP_SOURCE == 0` immediately disables the TEC (`TEC_STATUS.tec_powerdown == 1`).
  - **Rising-edge enable rule:** Clearing a fault does **not** re-enable the TEC. You **must** write `TEC_ENABLE = 0`, clear faults (`TEC_STATUS = 1` for `oc_latched`, `TEC_TS{0,1}_ERROR = 3`), then write `TEC_ENABLE = 1`.
- **PID enable sequence:**
  1. `write32(TEC_ENABLE, 0)`.
  2. Clear `TEC_TS0_ERROR = 3`, `TEC_TS1_ERROR = 3`, `TEC_STATUS = 1`.
  3. Set `TEC_TEMP_SOURCE` (`1` = TS0, `2` = TS1, `3` = avg; default `3`), `TEC_MIN_DUTY_CYCLE` (`100..1000`, default `320`), `TEC_MAX_DUTY_CYCLE` (`1000..1900`, default `1680`), `TEC_SETPOINT`, `TEC_KP`, `TEC_KI`, `TEC_KD`. *(Bench-test example gains in `runtime/cool`: `Kp=512, Ki=1.3125, Kd=0.375`; `runtime/heat`: `Kp=80.0625, Ki=1.0, Kd=0.015625` — tune for your thermal load.)*
  4. `write32(TEC_ENABLE, 1)`, `write32(TEC_MODE, 2)` (`1` = manual, `0`/`3` = idle). Verify `TEC_STATUS.tec_powerdown == 0`.

---

## 12. ADCs, Fans, EEPROM & HSI Clock Manager

- **ADCs (`UCI_ADC` `0x1300`, `DIG_ADC` `0x1800`, `AUX_ADC` `0x1A00`):**
  - LTC1867L 16-bit unipolar, `0–2.50 V` full scale at the ADC pin (1.25 V ref).
  - Read `uint16_t raw = mmio.read32(base + adc * 0x20u + ch * 0x04u) & 0xFFFFu; double v_pin = raw * (2.5 / 65536.0);`.
  - Apply board dividers / current-sense gains from `REGISTERS.md` Sections 7, 12, and 14.
- **Fans (`0x1900`, `0x1904`):** Rising edges per second (updated every ~1 s). For a standard 2-PPR fan, `rpm = count * 30`.
- **EEPROM (`0x1B00`, 512-byte M24C04):**
  - 4-byte aligned (bits `[1:0]` masked to `0`); bit `[8]` selects I2C address `0x50` (`0`) vs `0x51` (`1`).
  - **Always** poll `EEPROM_IDLE == 1` before issuing `EEPROM_CMD` (else `SLVERR`).
  - Commands: `0` = read LE, `1` = write LE, `2` = read BE, `3` = write BE.
  - Writes automatically hold `EEPROM_IDLE == 0` for a **6 ms** internal write cycle. After `EEPROM_IDLE == 1`, check `EEPROM_ERROR` (`0` = OK, `1` = arb lost, `2` = NACK, `3` = 20 ms timeout).
- **HSI Clock Manager (`0x9000`):**
  - Default: `REF = 250 MHz`, `VCO = 1200 MHz` (`divclk=5, mult=24, frac=0`), `chipif_clk = 160 MHz` (`div=7, frac=500`), `chipif_clk_div2 = 80 MHz`.
  - To reprogram: `uint32_t div_reg = (div_int & 0xFFu) | ((div_frac & 0x3FFu) << 8); write32(CHIP_CLOCK_DIV, div_reg);` (`div_frac` is thousandths, `0..999`, per Xilinx PG065 CCR2). Reprogram only while SMEM/HSI is idle.
  - `CHIP_FREQ_OUT` measures `chipif_clk` (`div1`) and updates every **100 ms** with **10 kHz** resolution.

---

## 13. Quick Debugging / Failure-Mode Index

| Symptom | Likely Cause | Fix |
|---|---|---|
| Reads return `0xFFFFFFFF` | PCIe link dropped / post-JTAG program | Perform PCIe hot reset |
| `UW_ERRORS.q{0,1}_alignment` | Unaligned `HOST_ADDR`, or incremental `UWC_PROVIDED` was not a multiple of 64 before a later batch | 4 KiB-align `HOST_ADDR`; keep all non-final `UWC_PROVIDED` values multiples of 64 |
| `UW_Q*_HOST_ADDR`/`CAPACITY` writes ignored | Queue not suspended (`UW_Q*_SUSPEND == 0`) | Set `SUSPEND = 1` first |
| `UW_STATUS.halted` stays `1` after run cmd | Queue suspended or `q_active == 0` | Set `UWC_PROVIDED > 0`, then `SUSPEND = 0` |
| Safe halt / switch hangs | No upcoming UWC has `read_safe_halting_point == 1` | Set the flag on halt-safe UWCs or issue unsafe halt (`0`) |
| Wrong switches toggle in UWC vs manual | Different bit ordering (byte 50 vs `0x1624`/`0x1628`) | Use separate bitmask constants (Section 5.2 vs 5.5) |
| `UW_ERRORS.pa_sync_fail` | Chip `pa_sync` missing/corrupted | Power up `LVDSIF_IOCTRL_data_pd = 0` before enabling `pa_sync`, or set `SEMU_SIM_SELECT = 1` |
| PCIe ABM load never updates SMEM | `REG_ABM_HOST_ADDR == 0`, or wrote `1` instead of `3` | Use non-zero 4 KiB-aligned addr; write `REG_LOAD_ABM_VIA_PCI = 3` |
| `REG_SMEM_BUSY` reads `0` immediately after ABM load | Polled before 1 MiB PCIe DMA completed | Wait for `REG_LOAD_ABM_VIA_PCI == 0` **and** `REG_ABM_COUNT` increment first |
| `DECERR` reading `0x1010` | `REG_FORCE_SMEM` is write-only | Never read `REG_FORCE_SMEM` |
| `SLVERR` writing `EEPROM_CMD` | Previous op / 6 ms write delay still active | Poll `EEPROM_IDLE == 1` before every command |
| TEC stays off after clearing fault | `TEC_ENABLE` is rising-edge triggered | Write `TEC_ENABLE = 0`, clear faults, then `TEC_ENABLE = 1` |
| `SEMU_FIFO_STAT` never equals `3` | Unassigned upper bits `[31:2]` non-zero | Mask with `& 0x3` |
| `LVDS_PRBS_ERR` reads `0` despite bad link | `lvds_prbs_check.v:51` is not sticky (single-cycle) | Poll repeatedly over time or use `LVDS_ALIGN_ERR` (sticky) / `LVDS_FRAMING_BER` |
