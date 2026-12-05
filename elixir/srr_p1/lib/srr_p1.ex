defmodule SrrP1 do
  @moduledoc """
  Elixir / BEAM host controller for Parallax Propeller P1 (`SIDcog` over UART)
  or the local `miniaudio` SID emulator (`sid_emu` over UDP).

  Default ports (`4001` web, `8888` SID UDP, `/dev/ttyUSB0` UART) are chosen so
  `srr-beam-p1` can run alongside `srr-beam-avr` (`4000`, `/dev/ttyACM0`) on
  the same laptop.
  """

  alias SrrP1.Client

  @doc """
  Resolves transport from `P1_SERIAL` (e.g. `/dev/ttyUSB0`) + `P1_BAUD` (default `115200`),
  falling back to UDP `SID_HOST` (default `127.0.0.1`) : `SID_PORT` (default `8888`).
  """
  def default_transport do
    case System.get_env("P1_SERIAL") do
      nil -> udp_from_env()
      "" -> udp_from_env()
      dev -> {:serial, dev, parse_int(System.get_env("P1_BAUD"), 115_200)}
    end
  end

  defp udp_from_env do
    host =
      case System.get_env("SID_HOST") do
        nil -> {127, 0, 0, 1}
        "" -> {127, 0, 0, 1}
        h -> String.to_charlist(h)
      end

    port = parse_int(System.get_env("SID_PORT"), 8888)
    {:udp, host, port}
  end

  @doc "Resolves default HTTP port from `P1_WEB_PORT` (default `4001`)."
  def default_web_port do
    parse_int(System.get_env("P1_WEB_PORT"), 4001)
  end

  defp parse_int(nil, default), do: default
  defp parse_int("", default), do: default

  defp parse_int(str, default) do
    case Integer.parse(str) do
      {n, _} -> n
      :error -> default
    end
  end

  @doc "Starts the supervised P1 SID Client + Web UI."
  def start_web(opts \\ []) do
    SrrP1.Supervisor.start_link(opts)
  end

  @doc "Starts the supervised P1 SID Client + Web UI and blocks forever (for `mix run`)."
  def run_web(opts \\ []) do
    {:ok, _sup} = start_web(opts)
    Process.sleep(:infinity)
  end

  @doc "Quick CLI smoke test: plays a short C64 arpeggio and resets."
  def demo(opts \\ []) do
    {:ok, sid} = Client.start_link(opts)
    :ok = Client.reset(sid)

    for note <- [60, 64, 67, 72, 67, 64, 60] do
      :ok = Client.note_on(sid, 0, note, wave: :pulse, ad: 0x09, sr: 0x80)
      Process.sleep(110)
    end

    :ok = Client.note_off(sid, 0, wave: :pulse)
    {:ok, regs} = Client.read_regs(sid)
    :ok = Client.reset(sid)
    Client.stop(sid)
    {:ok, %{reg_bytes: byte_size(regs)}}
  end
end
