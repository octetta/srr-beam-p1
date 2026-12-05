defmodule SrrP1.Client do
  @moduledoc """
  Thin functional MOS 6581/8580 SID client over `SRR.Client`.

  Uses standard `SRR_SVC_SID` (`0x0050..0x0055`) register operations
  (`WRITE_REG`, `WRITE_BATCH`, `WRITE_DUMP`, `RESET`, `READ_REGS`, `IDENTIFY`)
  so the exact same code drives either a real Parallax Propeller P1 (`SIDcog`
  over UART) or the local `miniaudio` emulator (`sid_emu` over UDP).
  """

  import Bitwise
  alias SRR.Client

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

  @waves %{tri: 0x10, saw: 0x20, pulse: 0x40, noise: 0x80}

  def start_link(opts \\ []) do
    defaults = [transport: SrrP1.default_transport(), profile: :full, wire_tap: true]

    with {:ok, pid} <- Client.start_link(Keyword.merge(defaults, opts)) do
      _ = write_reg(pid, 0x18, 0x0F, 500)
      {:ok, pid}
    end
  end

  defdelegate stop(server), to: Client
  defdelegate last_wire(server), to: Client

  @spec info(GenServer.server()) :: map()
  def info(server) do
    info = Client.info(server)
    Map.merge(info, %{clock: :ntsc, transport_kind: info.transport})
  end

  @spec write_reg(GenServer.server(), non_neg_integer(), non_neg_integer(), timeout()) ::
          :ok | {:error, term()}
  def write_reg(server, reg, val, timeout \\ @default_timeout)
      when reg in 0..24 and val in 0..255 do
    with {:ok, _} <-
           Client.request(server, @svc_sid_base, @op_write_reg, <<reg::8, val::8>>, timeout),
         do: :ok
  end

  @spec write_batch(GenServer.server(), [{non_neg_integer(), non_neg_integer()}], timeout()) ::
          :ok | {:error, term()}
  def write_batch(server, pairs, timeout \\ @default_timeout) when is_list(pairs) do
    payload = for {reg, val} <- pairs, into: <<>>, do: <<reg::8, val::8>>

    with {:ok, _} <- Client.request(server, @svc_sid_base, @op_write_batch, payload, timeout),
         do: :ok
  end

  @spec write_dump(GenServer.server(), binary(), timeout()) :: :ok | {:error, term()}
  def write_dump(server, regs25, timeout \\ @default_timeout) when byte_size(regs25) == 25 do
    with {:ok, _} <- Client.request(server, @svc_sid_base, @op_write_dump, regs25, timeout),
         do: :ok
  end

  @spec reset(GenServer.server(), timeout()) :: :ok | {:error, term()}
  def reset(server, timeout \\ @default_timeout) do
    with {:ok, _} <- Client.request(server, @svc_sid_base, @op_reset, <<>>, timeout), do: :ok
  end

  @spec read_regs(GenServer.server(), timeout()) :: {:ok, binary()} | {:error, term()}
  def read_regs(server, timeout \\ @default_timeout) do
    Client.request(server, @svc_sid_base, @op_read_regs, <<>>, timeout)
  end

  @doc "Queries backend capability (`OP_IDENTIFY` `0x0014`): `[backend, chips, voices, ntsc]`."
  @spec identify(GenServer.server(), timeout()) :: {:ok, map()} | {:error, term()}
  def identify(server, timeout \\ @default_timeout) do
    case Client.request(server, @svc_sid_base, @op_identify, <<>>, timeout) do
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
  """
  @spec note_on(GenServer.server(), 0..2, 0..127, keyword()) :: :ok | {:error, term()}
  def note_on(server, voice, midi_note, opts \\ []) when voice in 0..2 and midi_note in 0..127 do
    clock = Keyword.get(opts, :clock, :ntsc)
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
end
