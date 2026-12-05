defmodule SrrP1.Client do
  @moduledoc """
  MOS 6581/8580 SID client built on `SRR.Client` and `SRR.Wire` (`srr_wire`).

  Uses standard `SRR_SVC_SID` (`0x0050..0x0055`) register operations
  (`WRITE_REG`, `WRITE_BATCH`, `WRITE_DUMP`, `RESET`, `READ_REGS`) so the exact
  same code drives either a real Parallax Propeller P1 (`SIDcog` over UART) or
  the local `miniaudio` emulator (`sid_emu` over UDP).
  """

  use GenServer
  import Bitwise
  alias SRR.Wire

  @svc_sid_base 0x0050
  @op_write_reg 0x0001
  @op_write_batch 0x0002
  @op_write_dump 0x0003
  @op_reset 0x0004
  @op_read_regs 0x0005
  @op_identify 0x0014

  @ntsc_clock 1_022_727.1
  @pal_clock 985_248.4
  @default_timeout 2_000

  @waves %{
    tri: 0x10,
    saw: 0x20,
    pulse: 0x40,
    noise: 0x80
  }

  defstruct [
    :srr,
    :transport,
    chip: 0,
    clock: :ntsc,
    session_id: 1,
    next_tid: 1,
    last_tx: nil,
    last_rx: nil
  ]

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  def start_link(opts \\ []) do
    {gen_opts, init_opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, init_opts, gen_opts)
  end

  def stop(server), do: GenServer.stop(server)

  @spec info(GenServer.server()) :: map()
  def info(server), do: GenServer.call(server, :info)

  @spec last_wire(GenServer.server()) :: map()
  def last_wire(server), do: GenServer.call(server, :last_wire)

  @spec set_clock(GenServer.server(), :ntsc | :pal) :: :ok
  def set_clock(server, clock) when clock in [:ntsc, :pal] do
    GenServer.call(server, {:set_clock, clock})
  end

  @spec write_reg(GenServer.server(), non_neg_integer(), non_neg_integer(), timeout()) ::
          :ok | {:error, term()}
  def write_reg(server, reg, val, timeout \\ @default_timeout)
      when reg in 0..24 and val in 0..255 do
    case GenServer.call(
           server,
           {:request, @op_write_reg, <<reg::8, val::8>>, timeout},
           timeout + 500
         ) do
      {:ok, _} -> :ok
      err -> err
    end
  end

  @spec write_batch(GenServer.server(), [{non_neg_integer(), non_neg_integer()}], timeout()) ::
          :ok | {:error, term()}
  def write_batch(server, pairs, timeout \\ @default_timeout) when is_list(pairs) do
    payload =
      for {reg, val} <- pairs, into: <<>> do
        <<reg::8, val::8>>
      end

    case GenServer.call(server, {:request, @op_write_batch, payload, timeout}, timeout + 500) do
      {:ok, _} -> :ok
      err -> err
    end
  end

  @spec write_dump(GenServer.server(), binary(), timeout()) :: :ok | {:error, term()}
  def write_dump(server, regs25, timeout \\ @default_timeout) when byte_size(regs25) == 25 do
    case GenServer.call(server, {:request, @op_write_dump, regs25, timeout}, timeout + 500) do
      {:ok, _} -> :ok
      err -> err
    end
  end

  @spec reset(GenServer.server(), timeout()) :: :ok | {:error, term()}
  def reset(server, timeout \\ @default_timeout) do
    case GenServer.call(server, {:request, @op_reset, <<>>, timeout}, timeout + 500) do
      {:ok, _} -> :ok
      err -> err
    end
  end

  @spec read_regs(GenServer.server(), timeout()) :: {:ok, binary()} | {:error, term()}
  def read_regs(server, timeout \\ @default_timeout) do
    GenServer.call(server, {:request, @op_read_regs, <<>>, timeout}, timeout + 500)
  end

  @doc "Queries backend capability (`OP_IDENTIFY` `0x0014`): `[backend, chips, voices, ntsc]`."
  @spec identify(GenServer.server(), timeout()) :: {:ok, map()} | {:error, term()}
  def identify(server, timeout \\ @default_timeout) do
    case GenServer.call(server, {:request, @op_identify, <<>>, timeout}, timeout + 500) do
      {:ok, <<backend_id::8, chips::8, voices::8, ntsc::8>>} ->
        backend =
          case backend_id do
            0 -> :headless
            1 -> :emu
            2 -> :p1_uart
            other -> {:unknown, other}
          end

        {:ok,
         %{
           backend: backend,
           chips: chips,
           voices: voices,
           clock: if(ntsc == 1, do: :ntsc, else: :pal)
         }}

      {:ok, other} ->
        {:error, {:unexpected_reply, other}}

      err ->
        err
    end
  end

  @doc "Round-trip health check via `OP_IDENTIFY` (`0x0014`), returning `{:ok, \"PONG\"}`."
  @spec ping(GenServer.server(), timeout()) :: {:ok, binary()} | {:error, term()}
  def ping(server, timeout \\ @default_timeout) do
    with {:ok, _ident} <- identify(server, timeout), do: {:ok, "PONG"}
  end

  @doc """
  Triggers a note on `voice` (`0..2`) at `midi_note` (`0..127`) using `WRITE_BATCH`.

  Options:
    * `:wave` — `:tri | :saw | :pulse | :noise` (default `:pulse`)
    * `:pw` — 12-bit pulse width `0..4095` (default `2048`)
    * `:ad` — Attack/Decay byte (default `0x09`)
    * `:sr` — Sustain/Release byte (default `0xA0`)
    * `:vol` — Master volume `0..15` (if given, updates `$18` preserving filter mode bits or sets `0x00 ||| vol`)
  """
  @spec note_on(GenServer.server(), 0..2, 0..127, keyword()) :: :ok | {:error, term()}
  def note_on(server, voice, midi_note, opts \\ []) when voice in 0..2 and midi_note in 0..127 do
    %{clock: clock} = info(server)
    f_word = midi_to_sid_freq(midi_note, clock)
    wave_bits = wave_to_bits(Keyword.get(opts, :wave, :pulse))
    pw = Keyword.get(opts, :pw, 2048) &&& 0x0FFF
    ad = Keyword.get(opts, :ad, 0x09) &&& 0xFF
    sr = Keyword.get(opts, :sr, 0xA0) &&& 0xFF
    base = voice * 7

    pairs = [
      {base + 0, f_word &&& 0xFF},
      {base + 1, f_word >>> 8 &&& 0xFF},
      {base + 2, pw &&& 0xFF},
      {base + 3, pw >>> 8 &&& 0x0F},
      {base + 5, ad},
      {base + 6, sr},
      {base + 4, wave_bits ||| 0x01}
    ]

    pairs =
      case Keyword.get(opts, :vol) do
        nil -> pairs
        vol -> pairs ++ [{0x18, vol &&& 0x0F}]
      end

    write_batch(server, pairs)
  end

  @spec note_off(GenServer.server(), 0..2, keyword()) :: :ok | {:error, term()}
  def note_off(server, voice, opts \\ []) when voice in 0..2 do
    wave_bits = wave_to_bits(Keyword.get(opts, :wave, :pulse))
    write_reg(server, voice * 7 + 4, wave_bits)
  end

  @spec set_filter(
          GenServer.server(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) ::
          :ok | {:error, term()}
  def set_filter(server, cutoff, res, filt_mask, mode_vol) do
    c = cutoff &&& 0x07FF
    r = (res &&& 0x0F) <<< 4 ||| (filt_mask &&& 0x0F)

    write_batch(server, [
      {0x15, c &&& 0x07},
      {0x16, c >>> 3 &&& 0xFF},
      {0x17, r},
      {0x18, mode_vol &&& 0xFF}
    ])
  end

  @doc "Converts a MIDI note (`0..127`) to a 16-bit SID frequency word."
  @spec midi_to_sid_freq(0..127, :ntsc | :pal) :: non_neg_integer()
  def midi_to_sid_freq(midi_note, clock \\ :ntsc) do
    clock_hz = if(clock == :pal, do: @pal_clock, else: @ntsc_clock)
    hz = 440.0 * :math.pow(2.0, (midi_note - 69) / 12.0)
    round(hz * 16_777_216.0 / clock_hz) |> max(0) |> min(0xFFFF)
  end

  defp wave_to_bits(wave) when is_atom(wave), do: Map.get(@waves, wave, 0x40)
  defp wave_to_bits(wave) when is_integer(wave), do: wave &&& 0xF0

  # ---------------------------------------------------------------------------
  # GenServer Callbacks
  # ---------------------------------------------------------------------------

  @impl true
  def init(opts) do
    transport = Keyword.get(opts, :transport, SrrP1.default_transport())
    chip = Keyword.get(opts, :chip, 0)
    clock = Keyword.get(opts, :clock, :ntsc)
    session_id = Keyword.get(opts, :session_id, 1)

    case SRR.Client.start_link(transport: transport, profile: :full, session_id: session_id) do
      {:ok, srr} ->
        # Ensure master volume is audible on startup
        _ = SRR.Client.request(srr, @svc_sid_base + chip, @op_write_reg, <<0x18, 0x0F>>, 500)

        {:ok,
         %__MODULE__{
           srr: srr,
           transport: transport,
           chip: chip,
           clock: clock,
           session_id: session_id
         }}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_call(:info, _from, state) do
    info =
      state.srr
      |> SRR.Client.info()
      |> Map.put(:pid, inspect(self()))
      |> Map.put(:clock, state.clock)
      |> Map.put(:chip, state.chip)
      |> Map.put(:transport_kind, transport_kind(state.transport))

    {:reply, info, state}
  end

  def handle_call(:last_wire, _from, state) do
    {:reply, %{tx: state.last_tx, rx: state.last_rx}, state}
  end

  def handle_call({:set_clock, clock}, _from, state) do
    {:reply, :ok, %{state | clock: clock}}
  end

  @impl true
  def handle_call({:request, op_id, payload, timeout}, _from, state) do
    svc = @svc_sid_base + state.chip
    tid = state.next_tid

    tx_frame =
      encode_for_transport(state.transport, :request, svc, op_id, tid, payload, state.session_id)

    tx_meta = wire_meta(:request, svc, op_id, tid, payload, tx_frame)

    case SRR.Client.request(state.srr, svc, op_id, payload, timeout) do
      {:ok, reply_payload} ->
        rx_frame =
          encode_for_transport(
            state.transport,
            :reply,
            svc,
            op_id,
            tid,
            reply_payload,
            state.session_id
          )

        rx_meta = wire_meta(:reply, svc, op_id, tid, reply_payload, rx_frame)

        {:reply, {:ok, reply_payload},
         %{state | next_tid: tid + 1, last_tx: tx_meta, last_rx: rx_meta}}

      {:error, {:remote_error, flags}} ->
        rx_frame =
          encode_for_transport(
            state.transport,
            :error,
            svc,
            op_id,
            tid,
            <<>>,
            state.session_id,
            flags
          )

        rx_meta = wire_meta(:error, svc, op_id, tid, <<flags::8>>, rx_frame)

        {:reply, {:error, {:sid_error, flags}},
         %{state | next_tid: tid + 1, last_tx: tx_meta, last_rx: rx_meta}}

      {:error, _reason} = err ->
        {:reply, err, %{state | next_tid: tid + 1, last_tx: tx_meta, last_rx: nil}}
    end
  end

  @impl true
  def terminate(_reason, %{srr: srr}) when is_pid(srr) do
    if Process.alive?(srr), do: SRR.Client.stop(srr)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp transport_kind({:serial, dev, baud}), do: "P1 UART (#{dev} @ #{baud})"
  defp transport_kind({:udp, host, port}), do: "sid_emu UDP (#{format_host(host)}:#{port})"
  defp transport_kind(other), do: inspect(other)

  defp format_host({a, b, c, d}), do: "#{a}.#{b}.#{c}.#{d}"
  defp format_host(h) when is_list(h), do: List.to_string(h)
  defp format_host(h), do: inspect(h)

  defp encode_for_transport(transport, type, svc, op, tid, payload, session_id, flags \\ 0)

  defp encode_for_transport({:udp, _, _}, type, svc, op, tid, payload, session_id, flags) do
    Wire.encode_udp_datagram(type, svc, op, tid, payload, session_id: session_id, flags: flags)
  end

  defp encode_for_transport(_other, type, svc, op, tid, payload, session_id, flags) do
    Wire.encode_frame(type, svc, op, tid, payload,
      profile: :full,
      session_id: session_id,
      flags: flags
    )
  end

  defp wire_meta(type, svc, op, tid, payload, frame) do
    meta = %{
      profile: :full,
      type: type,
      svc: svc,
      op: op,
      tid: tid,
      payload_hex: Base.encode16(payload, case: :lower),
      bytes: byte_size(frame)
    }

    if type == :request,
      do: Map.put(meta, :wire_hex, Base.encode16(frame, case: :lower)),
      else: meta
  end
end
