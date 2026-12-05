# srr-beam-p1

**Elixir/OTP (`srr_wire`) ↔ Parallax Propeller P1 (`SIDcog`) / local `miniaudio` SID (`sid_emu`).**

A companion demo to [`srr-beam-avr`](https://github.com/octetta/srr-beam-avr) showing the same `SRR.Client` / `SRR.Wire` protocol driving a **MOS 6581 SID synthesizer** instead of GPIO/ADC/PWM — either on real Propeller P1 hardware over UART or locally via `sid_emu` + `miniaudio` over UDP.

Default ports are chosen so **both demos can run side-by-side on the same laptop**:

| Demo | Web UI | Transport |
| :--- | :--- | :--- |
| `srr-beam-avr` | `http://localhost:4000` | `avr_sim` stdio Port or `/dev/ttyACM0` |
| `srr-beam-p1` | `http://localhost:4001` | `sid_emu` UDP `:8888` or `/dev/ttyUSB0` |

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

### 3. Tests

```sh
make test
```
