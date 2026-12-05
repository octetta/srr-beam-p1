# srr-beam-p1

**Elixir/OTP (`srr_wire`) ↔ Parallax Propeller P1 (`SIDcog`) / local `miniaudio` SID (`sid_emu`).**

A companion demo to [`srr-beam-avr`](https://github.com/octetta/srr-beam-avr) showing the same `SRR.Client` / `SRR.Wire` protocol driving a **MOS 6581 SID synthesizer** instead of GPIO/ADC/PWM — either on real Propeller P1 hardware over UART or locally via `sid_emu` + `miniaudio` over UDP.

Default ports are chosen so **both demos can run side-by-side on the same laptop**:

| Demo | Web UI | Transport |
| :--- | :--- | :--- |
| `srr-beam-avr` | `http://localhost:4000` | `avr_sim` stdio Port or `/dev/ttyACM0` |
| `srr-beam-p1` | `http://localhost:4001` | `sid_emu` UDP `:8888` or `/dev/ttyUSB0` |

## Layering & Boundaries

| Layer | Repo / Module | Responsibility |
| :--- | :--- | :--- |
| **Wire & Transport (BEAM)** | [`srr_wire`](https://github.com/octetta/srr_wire) (`SRR.Wire`, `SRR.Client`) | Framing, COBS, CRC-16-CCITT, UDP/Serial/Port transports, TIDs & timeouts (knows nothing about SID) |
| **Wire & Transport (C)** | [`srr`](https://github.com/octetta/srr) (`emu/vendor/srr/`) | C99 `srr_wire`, `srr_udp`, `srr_serial`, and `srr_sid.h` service constants |
| **Hardware / DSP (Target)** | `firmware/p1_spin/` (`SRR_MultiSID_Server.spin`, `SIDcog.spin`) & `emu/` (`sid_dsp.c`, `sid_emu.c`) | MOS 6581/8580 register bank (`$D400–$D418`) & 48 kHz / PASM audio synthesis |
| **Project App (Elixir)** | `elixir/srr_p1` (`SrrP1.Client`, `SrrP1.Supervisor`, `SrrP1.Web`) | Typed SID operations (`note_on`, `set_filter`, `write_reg`) + conference Web UI |

## Quick Start

### 1. Local `miniaudio` SID Emulator + Web UI (one command)

```sh
cd elixir/srr_p1 && mix deps.get && cd ../..
make web-emu
```

Open `http://localhost:4001` and play notes with your mouse or keyboard (`Z–M`, `Q–U`), trigger C64 riffs, tweak ADSR/filter sliders, inspect live `$D400–$D418` registers + SRR Wire packets, and test OTP `:one_for_one` crash recovery.

### 2. Real Parallax Propeller P1 Hardware (UART)

Flash `firmware/p1_spin/SRR_MultiSID_Server.spin` (with `SIDcog.spin` and `FullDuplexSerial.spin`) to your P1, then:

```sh
make web-serial PORT=/dev/ttyUSB0
```

Or run `sid_emu` as a UDP-to-P1 bridge (with automatic local DSP fallback if unplugged):

```sh
make sid-emu-p1 PORT=/dev/ttyUSB0
make web
```

### 3. Try It from `iex` (`Mix.install`)

Once `make sid-emu` is running (or a Propeller P1 is connected on `/dev/ttyUSB0`), you can drive it live from `iex` in **any** directory without creating a Mix project:

```elixir
Mix.install([{:srr_p1, github: "octetta/srr-beam-p1", subdir: "elixir/srr_p1"}])

{:ok, sid} = SrrP1.Client.start_link(transport: {:udp, {127, 0, 0, 1}, 8888})
# Or directly to a real Propeller P1 over UART:
# {:ok, sid} = SrrP1.Client.start_link(transport: {:serial, "/dev/ttyUSB0", 115_200})

for note <- [60, 64, 67, 72, 67, 64, 60] do
  :ok = SrrP1.Client.note_on(sid, 0, note, wave: :pulse, ad: 0x09, sr: 0x80)
  Process.sleep(110)
end

:ok = SrrP1.Client.note_off(sid, 0, wave: :pulse)
SrrP1.Client.stop(sid)
```

Or use `srr_wire` directly (`Mix.install([{:srr_wire, github: "octetta/srr_wire"}])`) and send raw `SRR.Client.request/4` register writes to service `0x0050`.

### 4. Tests

```sh
make test
```

See also the [ElixirConf talk slides](https://github.com/octetta/srr-beam-avr/tree/main/slides) in `srr-beam-avr`.
