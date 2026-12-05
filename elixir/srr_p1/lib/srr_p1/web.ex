defmodule SrrP1.Web do
  @moduledoc """
  Zero-dependency OTP `:gen_tcp` HTTP server + single-page HTML/JS UI
  for playing and inspecting the Propeller P1 (`SIDcog`) / `sid_emu` live.
  """

  use GenServer
  import Bitwise
  require Logger
  alias SrrP1.Client

  defstruct [:listen_socket, :port, :client, :acceptor]

  def start_link(opts \\ []) do
    {gen_opts, init_opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, init_opts, gen_opts)
  end

  def port(server), do: GenServer.call(server, :port)

  @impl true
  def init(opts) do
    port = Keyword.get(opts, :port, SrrP1.default_web_port())
    client = Keyword.get(opts, :client, SrrP1.Client)
    _ = Client.write_reg(client, 0x18, 0x0F, 500)

    case :gen_tcp.listen(port, [:binary, packet: :raw, active: false, reuseaddr: true]) do
      {:ok, listen_socket} ->
        {:ok, actual_port} = :inet.port(listen_socket)
        parent = self()
        acceptor = spawn_link(fn -> accept_loop(listen_socket, client, parent) end)

        Logger.info("SrrP1.Web listening on http://localhost:#{actual_port}")

        {:ok,
         %__MODULE__{
           listen_socket: listen_socket,
           port: actual_port,
           client: client,
           acceptor: acceptor
         }}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, state.port, state}

  @impl true
  def terminate(_reason, %{listen_socket: sock}) when is_port(sock) do
    :gen_tcp.close(sock)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  # ---------------------------------------------------------------------------
  # TCP Accept & Minimal HTTP/1.1 Parser
  # ---------------------------------------------------------------------------

  defp accept_loop(listen_socket, client, parent) do
    case :gen_tcp.accept(listen_socket) do
      {:ok, sock} ->
        spawn(fn -> serve_connection(sock, client) end)
        accept_loop(listen_socket, client, parent)

      {:error, :closed} ->
        :ok

      {:error, _reason} ->
        accept_loop(listen_socket, client, parent)
    end
  end

  defp serve_connection(sock, client) do
    case read_http_request(sock, <<>>) do
      {:ok, method, path, query} ->
        {status, content_type, body} = route(method, path, query, client)
        send_response(sock, status, content_type, body)

      :error ->
        :ok
    end

    :gen_tcp.close(sock)
  end

  defp read_http_request(sock, acc) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, chunk} ->
        buf = acc <> chunk

        case :binary.split(buf, "\r\n\r\n") do
          [head, _rest] ->
            [request_line | _headers] = String.split(head, "\r\n")

            case String.split(request_line, " ") do
              [method, target | _] ->
                {path, query} = parse_target(target)
                {:ok, method, path, query}

              _ ->
                :error
            end

          [_incomplete] when byte_size(buf) < 8_192 ->
            read_http_request(sock, buf)

          _ ->
            :error
        end

      {:error, _} ->
        :error
    end
  end

  defp parse_target(target) do
    case String.split(target, "?", parts: 2) do
      [path, qs] -> {path, URI.decode_query(qs)}
      [path] -> {path, %{}}
    end
  end

  defp send_response(sock, status, content_type, body) do
    reason =
      case status do
        200 -> "OK"
        400 -> "Bad Request"
        404 -> "Not Found"
        500 -> "Internal Server Error"
      end

    headers =
      "HTTP/1.1 #{status} #{reason}\r\n" <>
        "Content-Type: #{content_type}; charset=utf-8\r\n" <>
        "Content-Length: #{byte_size(body)}\r\n" <>
        "Connection: close\r\n" <>
        "Cache-Control: no-store\r\n\r\n"

    :gen_tcp.send(sock, headers <> body)
  end

  # ---------------------------------------------------------------------------
  # Routes
  # ---------------------------------------------------------------------------

  defp route("GET", "/", _q, _client) do
    {200, "text/html", html_page()}
  end

  defp route("GET", "/api/status", _q, client) do
    with {:ok, regs_bin} <- Client.read_regs(client) do
      regs = :binary.bin_to_list(regs_bin)

      json(200, %{
        ok: true,
        client: Client.info(client),
        regs: regs,
        wire: Client.last_wire(client)
      })
    else
      err -> json(500, %{ok: false, error: inspect(err)})
    end
  end

  defp route("GET", "/api/code", _q, _client) do
    root = Path.expand("../../../..", __DIR__)

    sources = [
      {"spin_multi", "P1 Multi-SID Spin", "firmware/p1_spin/SRR_MultiSID_Server.spin", "spin"},
      {"sidcog", "SIDcog PASM", "firmware/p1_spin/SIDcog.spin", "spin"},
      {"sid_dsp", "sid_dsp.c", "emu/sid_dsp.c", "c"},
      {"sid_emu", "sid_emu.c", "emu/sid_emu.c", "c"},
      {"wire_ex", "SRR.Wire", "elixir/srr_p1/deps/srr_wire/lib/srr/wire.ex", "ex"},
      {"client_ex", "Elixir Client", "elixir/srr_p1/lib/srr_p1/client.ex", "ex"},
      {"sup_ex", "OTP Supervisor", "elixir/srr_p1/lib/srr_p1/supervisor.ex", "ex"},
      {"web_ex", "Web Server", "elixir/srr_p1/lib/srr_p1/web.ex", "ex"}
    ]

    files =
      for {id, label, rel_path, lang} <- sources do
        abs = Path.join(root, rel_path)
        content = File.read!(abs)
        lines = length(String.split(content, "\n"))

        %{
          id: id,
          label: label,
          path: rel_path,
          lang: lang,
          lines: lines,
          bytes: byte_size(content),
          code: content
        }
      end

    json(200, %{ok: true, files: files})
  end

  defp route("POST", "/api/note_on", q, client) do
    with {:ok, voice} <- parse_int(q["voice"] || "0", 0..2),
         {:ok, note} <- parse_int(q["note"], 0..127),
         {:ok, wave} <- parse_wave(q["wave"] || "pulse"),
         {:ok, ad} <- parse_int(q["ad"] || "9", 0..255),
         {:ok, sr} <- parse_int(q["sr"] || "160", 0..255),
         {:ok, pw} <- parse_int(q["pw"] || "2048", 0..4095),
         :ok <- Client.note_on(client, voice, note, wave: wave, ad: ad, sr: sr, pw: pw) do
      json(200, %{ok: true, voice: voice, note: note, wave: wave, wire: Client.last_wire(client)})
    else
      err -> json(400, %{ok: false, error: inspect(err)})
    end
  end

  defp route("POST", "/api/note_off", q, client) do
    with {:ok, voice} <- parse_int(q["voice"] || "0", 0..2),
         {:ok, wave} <- parse_wave(q["wave"] || "pulse"),
         :ok <- Client.note_off(client, voice, wave: wave) do
      json(200, %{ok: true, voice: voice, wire: Client.last_wire(client)})
    else
      err -> json(400, %{ok: false, error: inspect(err)})
    end
  end

  defp route("POST", "/api/reg", q, client) do
    with {:ok, reg} <- parse_int(q["reg"], 0..24),
         {:ok, val} <- parse_int(q["val"], 0..255),
         :ok <- Client.write_reg(client, reg, val) do
      json(200, %{ok: true, reg: reg, val: val, wire: Client.last_wire(client)})
    else
      err -> json(400, %{ok: false, error: inspect(err)})
    end
  end

  defp route("POST", "/api/pw", q, client) do
    with {:ok, voice} <- parse_int(q["voice"] || "0", 0..2),
         {:ok, pw} <- parse_int(q["pw"] || "2048", 0..4095),
         base = voice * 7,
         :ok <-
           Client.write_batch(client, [{base + 2, pw &&& 0xFF}, {base + 3, pw >>> 8 &&& 0x0F}]) do
      json(200, %{ok: true, voice: voice, pw: pw, wire: Client.last_wire(client)})
    else
      err -> json(400, %{ok: false, error: inspect(err)})
    end
  end

  defp route("POST", "/api/filter", q, client) do
    with {:ok, cutoff} <- parse_int(q["cutoff"] || "1024", 0..2047),
         {:ok, res} <- parse_int(q["res"] || "4", 0..15),
         {:ok, filt_mask} <- parse_int(q["filt"] || "7", 0..15),
         {:ok, mode_vol} <- parse_int(q["mode_vol"] || "31", 0..255),
         :ok <- Client.set_filter(client, cutoff, res, filt_mask, mode_vol) do
      json(200, %{ok: true, cutoff: cutoff, res: res, wire: Client.last_wire(client)})
    else
      err -> json(400, %{ok: false, error: inspect(err)})
    end
  end

  defp route("POST", "/api/reset", _q, client) do
    with :ok <- Client.reset(client),
         :ok <- Client.write_reg(client, 0x18, 0x0F) do
      json(200, %{ok: true, wire: Client.last_wire(client)})
    else
      err -> json(500, %{ok: false, error: inspect(err)})
    end
  end

  defp route("POST", "/api/riff", q, client) do
    name = Map.get(q, "name", "arp")
    Task.start(fn -> play_riff(client, name) end)
    json(200, %{ok: true, riff: name})
  end

  defp route("POST", "/api/crash", _q, client) do
    case GenServer.whereis(client) do
      pid when is_pid(pid) ->
        Process.exit(pid, :kill)
        json(200, %{ok: true, killed: inspect(pid)})

      nil ->
        json(400, %{ok: false, error: "client not registered"})
    end
  end

  defp route(_method, _path, _q, _client) do
    json(404, %{ok: false, error: "not_found"})
  end

  defp json(status, term) do
    {status, "application/json", JSON.encode!(term)}
  end

  defp play_riff(client, "arp") do
    _ = Client.write_reg(client, 0x18, 0x0F)

    for note <- [60, 64, 67, 72, 67, 64, 60, 64, 67, 72, 76, 72, 67, 64] do
      _ = Client.note_on(client, 0, note, wave: :pulse, pw: 1400, ad: 0x08, sr: 0x60)
      Process.sleep(85)
    end

    _ = Client.note_off(client, 0, wave: :pulse)
  end

  defp play_riff(client, "bass") do
    _ = Client.write_reg(client, 0x18, 0x0F)

    for note <- [36, 36, 48, 36, 43, 41, 36, 48] do
      _ = Client.note_on(client, 1, note, wave: :saw, ad: 0x05, sr: 0x50)
      Process.sleep(130)
    end

    _ = Client.note_off(client, 1, wave: :saw)
  end

  defp play_riff(client, "chord") do
    _ = Client.set_filter(client, 900, 6, 7, 0x1F)
    _ = Client.note_on(client, 0, 48, wave: :saw, ad: 0x29, sr: 0xA4)
    _ = Client.note_on(client, 1, 52, wave: :pulse, pw: 1800, ad: 0x29, sr: 0xA4)
    _ = Client.note_on(client, 2, 55, wave: :tri, ad: 0x29, sr: 0xA4)
    Process.sleep(750)
    _ = Client.note_off(client, 0, wave: :saw)
    _ = Client.note_off(client, 1, wave: :pulse)
    _ = Client.note_off(client, 2, wave: :tri)
  end

  defp play_riff(client, _other), do: play_riff(client, "arp")

  defp parse_int(nil, _range), do: {:error, :missing_param}

  defp parse_int(str, min..max//_) do
    case Integer.parse(str) do
      {n, ""} when n >= min and n <= max -> {:ok, n}
      _ -> {:error, :out_of_range}
    end
  end

  defp parse_wave("tri"), do: {:ok, :tri}
  defp parse_wave("saw"), do: {:ok, :saw}
  defp parse_wave("pulse"), do: {:ok, :pulse}
  defp parse_wave("noise"), do: {:ok, :noise}
  defp parse_wave(_), do: {:error, :invalid_wave}

  # ---------------------------------------------------------------------------
  # Single-page Conference Demo HTML/CSS/JS
  # ---------------------------------------------------------------------------

  defp html_page do
    ~S"""
    <!doctype html>
    <html lang="en">
    <head>
      <meta charset="utf-8" />
      <meta name="viewport" content="width=device-width, initial-scale=1" />
      <title>srr-beam-p1 — Elixir + MOS 6581 SID Control</title>
      <style>
        :root { color-scheme: dark; --bg: #0f1117; --card: #181b24; --btn: #212634; --bar-bg: #0b0d12; --border: #2a3040; --fg: #e6edf3; --muted: #8b949e; --accent: #a371f7; --ok: #3fb950; --ok-bg: #1f4d2b; --warn: #f85149; --warn-fg: #ff9492; }
        :root.light { color-scheme: light; --bg: #f4f6f9; --card: #ffffff; --btn: #eef1f5; --bar-bg: #e6eaf0; --border: #cfd7e3; --fg: #1b222c; --muted: #57606a; --accent: #6f42c1; --ok: #1a7f37; --ok-bg: #dafbe1; --warn: #cf222e; --warn-fg: #cf222e; }
        * { box-sizing: border-box; }
        body { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 13px; background: var(--bg); color: var(--fg); max-width: 1040px; margin: 12px auto; padding: 0 12px; }
        .topbar { display: flex; align-items: center; justify-content: space-between; gap: 10px; flex-wrap: wrap; margin-bottom: 10px; }
        h1 { font-size: 1.1rem; margin: 0; display: inline-flex; align-items: center; gap: 8px; }
        .sub { color: var(--muted); font-size: 0.78rem; }
        .grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(340px, 1fr)); gap: 10px; }
        .card { background: var(--card); border: 1px solid var(--border); border-radius: 7px; padding: 10px 12px; }
        .full { grid-column: 1 / -1; }
        .row { display: flex; align-items: center; justify-content: space-between; gap: 6px; flex-wrap: wrap; }
        button { background: var(--btn); color: var(--fg); border: 1px solid var(--border); border-radius: 5px; padding: 4px 9px; font-family: inherit; font-size: 0.8rem; cursor: pointer; }
        button:hover { border-color: var(--accent); }
        button.active { background: var(--ok-bg); border-color: var(--ok); color: var(--ok); font-weight: 600; }
        button.danger { border-color: var(--warn); color: var(--warn-fg); }
        .pill { display: inline-block; padding: 2px 7px; border-radius: 999px; font-size: 0.74rem; border: 1px solid var(--border); }
        .pill.ok { border-color: var(--ok); color: var(--ok); }
        .kbd { display: flex; gap: 3px; overflow-x: auto; padding: 4px 0; user-select: none; }
        .key { flex: 1 0 32px; height: 84px; border-radius: 5px; border: 1px solid var(--border); display: flex; flex-direction: column; justify-content: flex-end; align-items: center; padding-bottom: 5px; font-size: 0.7rem; cursor: pointer; }
        .key.white { background: #e6edf3; color: #0f1117; }
        .key.black { background: var(--bar-bg); color: var(--muted); height: 60px; }
        .key.down { background: var(--accent) !important; color: #ffffff !important; border-color: var(--accent); }
        .sliders { display: grid; grid-template-columns: 1fr 1fr; gap: 8px; }
        .slider-box { background: var(--bar-bg); border: 1px solid var(--border); border-radius: 5px; padding: 6px 8px; }
        .slider-box label { display: flex; justify-content: space-between; font-size: 0.75rem; color: var(--muted); margin-bottom: 2px; }
        input[type=range] { width: 100%; accent-color: var(--accent); vertical-align: middle; }
        .regs { display: flex; flex-wrap: wrap; gap: 3px; font-size: 0.71rem; }
        .reg { display: inline-flex; align-items: center; gap: 3px; background: var(--bar-bg); border: 1px solid var(--border); border-radius: 4px; padding: 2px 5px; }
        .reg .addr { color: var(--muted); }
        .reg .val { color: var(--accent); font-weight: 600; }
        pre { margin: 0; font-size: 0.75rem; color: var(--muted); height: 20px; line-height: 20px; overflow: hidden; white-space: nowrap; text-overflow: ellipsis; }
        .tabs { display: flex; gap: 6px; flex-wrap: wrap; margin-bottom: 10px; }
        .tab.active { background: var(--accent); border-color: var(--accent); color: #ffffff; font-weight: 600; }
        .code-view { max-height: 68vh; overflow: auto; background: var(--bar-bg); border: 1px solid var(--border); border-radius: 6px; padding: 10px; font-size: 0.76rem; line-height: 1.45; color: var(--fg); white-space: pre; tab-size: 2; }
        .tok-kw { color: var(--accent); font-weight: 600; }
        .tok-str { color: var(--ok); }
        .tok-com { color: var(--muted); font-style: italic; }
        .tok-num { color: #d29922; }
        #wire-vis { min-height: 54px; }
        .wire-row { display: flex; align-items: center; gap: 6px; flex-wrap: nowrap; white-space: nowrap; overflow: hidden; font-size: 0.76rem; margin: 3px 0; }
        .w-dir { font-weight: 700; width: 28px; flex: 0 0 auto; }
        .w-hdr { border-color: #58a6ff; color: #79c0ff; flex: 0 0 auto; }
        .w-type { border-color: var(--accent); color: var(--accent); flex: 0 0 auto; }
        .w-pl { border-color: var(--ok); color: var(--ok); overflow: hidden; text-overflow: ellipsis; min-width: 0; }
        :root.light .w-hdr { border-color: #0969da; color: #0969da; }
      </style>
    </head>
    <body>
      <div class="topbar">
        <div>
          <h1>srr-beam-p1 <span class="pill ok" id="status-pill">connecting...</span></h1>
          <div class="sub">Elixir/OTP :gen_tcp &harr; SRR Wire v1 &harr; Propeller P1 SIDcog / sid_emu (MOS 6581 SID)</div>
        </div>
        <div class="row">
          <button id="theme-btn" onclick="toggleTheme()">Light Mode</button>
          <button class="danger" onclick="crashClient()">Kill Client</button>
        </div>
      </div>

      <div class="tabs" id="tabs">
        <button class="tab active" data-tab="control" onclick="selectTab('control')">Live Control</button>
      </div>

      <div id="tab-control" class="grid">
        <div class="card full row">
          <div>
            PID: <strong id="pid-badge">-</strong> &middot;
            Clock: <span class="pill w-hdr" id="clock-badge">NTSC</span>
          </div>
          <div class="sub">Transport: <span id="transport-badge">-</span></div>
          <div class="sub" style="flex-basis:100%">
            <strong>SID Service (<code>svc=0x0050</code>):</strong>
            <code>0x01</code> WRITE_REG(r,v) &middot;
            <code>0x02</code> WRITE_BATCH(pairs) &middot;
            <code>0x03</code> WRITE_DUMP(25B) &middot;
            <code>0x04</code> RESET &middot;
            <code>0x05</code> READ_REGS
          </div>
        </div>

        <div class="card">
          <div class="row" style="margin-bottom:6px">
            <strong>Synth &amp; Keyboard</strong>
            <span class="sub">Keys Z&ndash;M / Q&ndash;U</span>
          </div>
          <div class="row" style="justify-content:flex-start; margin-bottom:8px">
            <span class="sub">Voice:</span>
            <button class="active" id="v-0" onclick="setVoice(0)">V1</button>
            <button id="v-1" onclick="setVoice(1)">V2</button>
            <button id="v-2" onclick="setVoice(2)">V3</button>
            <span class="sub" style="margin-left:6px">Wave:</span>
            <button id="w-tri" onclick="setWave('tri')">Tri</button>
            <button id="w-saw" onclick="setWave('saw')">Saw</button>
            <button class="active" id="w-pulse" onclick="setWave('pulse')">Pulse</button>
            <button id="w-noise" onclick="setWave('noise')">Noise</button>
          </div>

          <div class="slider-box" style="margin-bottom:8px">
            <label><span>Pulse Width (0..4095)</span><span id="lbl-pw">2048 (50%)</span></label>
            <input type="range" id="sl-pw" min="0" max="4095" value="2048" oninput="applyPw()" />
          </div>

          <div class="kbd" id="kbd"></div>

          <div class="row" style="justify-content:flex-start; margin-top:8px">
            <button onclick="riff('arp')">C64 Arpeggio</button>
            <button onclick="riff('bass')">Bass Groove</button>
            <button onclick="riff('chord')">3-Voice Chord</button>
            <button class="danger" onclick="resetSid()">Reset / Silence</button>
          </div>
        </div>

        <div class="card">
          <div class="row" style="margin-bottom:6px">
            <strong>ADSR, SVF Filter &amp; Volume</strong>
          </div>
          <div class="row" style="justify-content:flex-start; margin-bottom:8px">
            <span class="sub">Mode:</span>
            <button class="active" id="fm-16" onclick="toggleFMode(16)">LP</button>
            <button id="fm-32" onclick="toggleFMode(32)">BP</button>
            <button id="fm-64" onclick="toggleFMode(64)">HP</button>
            <button id="fm-128" onclick="toggleFMode(128)">3OFF</button>
            <span class="sub" style="margin-left:6px">Route:</span>
            <button class="active" id="fr-1" onclick="toggleFRoute(1)">V1</button>
            <button class="active" id="fr-2" onclick="toggleFRoute(2)">V2</button>
            <button class="active" id="fr-4" onclick="toggleFRoute(4)">V3</button>
          </div>
          <div class="sliders">
            <div class="slider-box">
              <label><span>Attack (0..15)</span><span id="lbl-a">0</span></label>
              <input type="range" id="sl-a" min="0" max="15" value="0" oninput="updLabels()" />
            </div>
            <div class="slider-box">
              <label><span>Decay (0..15)</span><span id="lbl-d">9</span></label>
              <input type="range" id="sl-d" min="0" max="15" value="9" oninput="updLabels()" />
            </div>
            <div class="slider-box">
              <label><span>Sustain (0..15)</span><span id="lbl-s">10</span></label>
              <input type="range" id="sl-s" min="0" max="15" value="10" oninput="updLabels()" />
            </div>
            <div class="slider-box">
              <label><span>Release (0..15)</span><span id="lbl-r">4</span></label>
              <input type="range" id="sl-r" min="0" max="15" value="4" oninput="updLabels()" />
            </div>
            <div class="slider-box">
              <label><span>Filter Cutoff</span><span id="lbl-fc">1200</span></label>
              <input type="range" id="sl-fc" min="0" max="2047" value="1200" oninput="applyFilter()" />
            </div>
            <div class="slider-box">
              <label><span>Resonance (0..15)</span><span id="lbl-res">4</span></label>
              <input type="range" id="sl-res" min="0" max="15" value="4" oninput="applyFilter()" />
            </div>
            <div class="slider-box" style="grid-column: span 2">
              <label><span>Master Volume (0..15)</span><span id="lbl-vol">15</span></label>
              <input type="range" id="sl-vol" min="0" max="15" value="15" oninput="applyFilter()" />
            </div>
          </div>
        </div>

        <div class="card full" style="padding:7px 10px">
          <div class="row" style="margin-bottom:4px">
            <strong style="font-size:0.78rem">$D400&ndash;$D418 Registers</strong>
            <span class="sub">25 Bytes (offset:hex)</span>
          </div>
          <div class="regs" id="regs"></div>
        </div>

        <div class="card full">
          <div id="wire-vis">
            <div class="wire-row"><span class="w-dir">TX</span><span class="sub">Play a note, riff, or slider to inspect the live SRR frame.</span></div>
          </div>
          <pre id="log" style="margin-top:4px"></pre>
        </div>
      </div>

      <div id="tab-code" class="card" style="display:none">
        <div class="row" style="margin-bottom:8px">
          <strong id="code-path">-</strong>
          <span class="pill" id="code-stats">-</span>
        </div>
        <div class="code-view" id="code-body"></div>
      </div>

      <script>
        let voice = 0, wave = 'pulse', fMode = 16, fRoute = 7, latestRegs = [], codeFiles = [];
        const notes = [
          {n:60,l:'C4',k:'z',b:false},{n:61,l:'C#',k:'s',b:true},
          {n:62,l:'D4',k:'x',b:false},{n:63,l:'D#',k:'d',b:true},
          {n:64,l:'E4',k:'c',b:false},{n:65,l:'F4',k:'v',b:false},
          {n:66,l:'F#',k:'g',b:true},{n:67,l:'G4',k:'b',b:false},
          {n:68,l:'G#',k:'h',b:true},{n:69,l:'A4',k:'n',b:false},
          {n:70,l:'A#',k:'j',b:true},{n:71,l:'B4',k:'m',b:false},
          {n:72,l:'C5',k:'q',b:false},{n:74,l:'D5',k:'w',b:false},
          {n:76,l:'E5',k:'e',b:false},{n:77,l:'F5',k:'r',b:false},
          {n:79,l:'G5',k:'t',b:false},{n:81,l:'A5',k:'y',b:false},
          {n:83,l:'B5',k:'u',b:false}
        ];

        function buildKbd() {
          const el = document.getElementById('kbd');
          el.innerHTML = notes.map(x =>
            `<div class="key ${x.b?'black':'white'}" id="k-${x.n}"
              onmousedown="noteOn(${x.n})" onmouseup="noteOff(${x.n})" onmouseleave="noteOff(${x.n})">
              <span>${x.l}</span><span style="opacity:0.6">${x.k.toUpperCase()}</span>
            </div>`
          ).join('');
        }

        function setVoice(v) {
          voice = v;
          [0,1,2].forEach(i => document.getElementById('v-'+i).classList.toggle('active', i===v));
          syncVoiceFromRegs(v);
        }

        function syncVoiceFromRegs(v) {
          if (latestRegs.length < 21) return;
          const b = v * 7;
          const pw = latestRegs[b + 2] | ((latestRegs[b + 3] & 0x0F) << 8);
          const cr = latestRegs[b + 4];
          const ad = latestRegs[b + 5];
          const sr = latestRegs[b + 6];
          if (pw === 0 && cr === 0 && ad === 0 && sr === 0) return;

          if (cr & 0x80) setWave('noise');
          else if (cr & 0x40) setWave('pulse');
          else if (cr & 0x20) setWave('saw');
          else if (cr & 0x10) setWave('tri');

          document.getElementById('sl-pw').value = pw;
          document.getElementById('lbl-pw').textContent = `${pw} (${Math.round((pw / 4095) * 100)}%)`;
          document.getElementById('sl-a').value = (ad >> 4) & 0x0F;
          document.getElementById('sl-d').value = ad & 0x0F;
          document.getElementById('sl-s').value = (sr >> 4) & 0x0F;
          document.getElementById('sl-r').value = sr & 0x0F;
          updLabels();
        }

        function setWave(w) {
          wave = w;
          ['tri','saw','pulse','noise'].forEach(x => document.getElementById('w-'+x).classList.toggle('active', x===w));
        }

        function updLabels() {
          ['a','d','s','r'].forEach(k => {
            document.getElementById('lbl-'+k).textContent = document.getElementById('sl-'+k).value;
          });
        }

        function adByte() {
          return (parseInt(document.getElementById('sl-a').value) << 4) | parseInt(document.getElementById('sl-d').value);
        }
        function srByte() {
          return (parseInt(document.getElementById('sl-s').value) << 4) | parseInt(document.getElementById('sl-r').value);
        }

        async function noteOn(n) {
          const el = document.getElementById('k-'+n);
          if (el) el.classList.add('down');
          const pw = document.getElementById('sl-pw').value;
          const r = await fetch(`/api/note_on?voice=${voice}&note=${n}&wave=${wave}&ad=${adByte()}&sr=${srByte()}&pw=${pw}`, {method:'POST'});
          const d = await r.json();
          if (d.wire) renderWire(d.wire);
          refresh();
        }

        async function noteOff(n) {
          const el = document.getElementById('k-'+n);
          if (el && el.classList.contains('down')) {
            el.classList.remove('down');
            await fetch(`/api/note_off?voice=${voice}&wave=${wave}`, {method:'POST'});
            refresh();
          }
        }

        async function applyPw() {
          const pw = document.getElementById('sl-pw').value;
          const pct = Math.round((pw / 4095) * 100);
          document.getElementById('lbl-pw').textContent = `${pw} (${pct}%)`;
          const r = await fetch(`/api/pw?voice=${voice}&pw=${pw}`, {method:'POST'});
          const d = await r.json();
          if (d.wire) renderWire(d.wire);
        }

        function toggleFMode(bit) {
          fMode ^= bit;
          document.getElementById('fm-' + bit).classList.toggle('active', (fMode & bit) !== 0);
          applyFilter();
        }

        function toggleFRoute(bit) {
          fRoute ^= bit;
          document.getElementById('fr-' + bit).classList.toggle('active', (fRoute & bit) !== 0);
          applyFilter();
        }

        async function applyFilter() {
          const fc = document.getElementById('sl-fc').value;
          const res = document.getElementById('sl-res').value;
          const vol = parseInt(document.getElementById('sl-vol').value);
          document.getElementById('lbl-fc').textContent = fc;
          document.getElementById('lbl-res').textContent = res;
          document.getElementById('lbl-vol').textContent = vol;
          const modeVol = (fMode & 0xF0) | (vol & 0x0F);
          const r = await fetch(`/api/filter?cutoff=${fc}&res=${res}&filt=${fRoute}&mode_vol=${modeVol}`, {method:'POST'});
          const d = await r.json();
          if (d.wire) renderWire(d.wire);
        }

        async function riff(name) {
          await fetch(`/api/riff?name=${name}`, {method:'POST'});
          setTimeout(refresh, 150);
          setTimeout(refresh, 550);
        }

        async function resetSid() {
          const r = await fetch('/api/reset', {method:'POST'});
          const d = await r.json();
          if (d.wire) renderWire(d.wire);
          refresh();
        }

        async function crashClient() {
          await fetch('/api/crash', {method:'POST'});
          setTimeout(refresh, 120);
        }

        function applyTheme(theme) {
          const isLight = theme === 'light';
          document.documentElement.classList.toggle('light', isLight);
          document.getElementById('theme-btn').textContent = isLight ? 'Dark Mode' : 'Light Mode';
        }

        function toggleTheme() {
          const next = document.documentElement.classList.contains('light') ? 'dark' : 'light';
          localStorage.setItem('srr_theme', next);
          applyTheme(next);
        }

        applyTheme(localStorage.getItem('srr_theme') || 'dark');

        const logEl = document.getElementById('log');
        function log(msg) { logEl.textContent = msg; }

        function renderWireRow(dir, f) {
          if (!f) {
            return `<div class="wire-row"><span class="w-dir">${dir}</span><span class="sub">(none)</span></div>`;
          }
          const pl = f.payload_hex ? f.payload_hex.match(/../g).join(' ') : 'empty';
          return `<div class="wire-row">` +
            `<span class="w-dir">${dir}</span>` +
            `<span class="pill">${f.bytes} B (32B hdr)</span>` +
            `<span class="pill w-type">type=${f.type.toUpperCase()}</span>` +
            `<span class="pill w-hdr">svc=0x${f.svc.toString(16)}</span>` +
            `<span class="pill w-hdr">op=0x${f.op.toString(16).padStart(2,'0')}</span>` +
            `<span class="pill w-hdr">tid=${f.tid}</span>` +
            `<span class="pill w-pl">payload=[${pl}]</span>` +
            `</div>`;
        }

        function renderWire(w) {
          if (!w || !w.tx) return;
          document.getElementById('wire-vis').innerHTML =
            renderWireRow('TX &rarr;', w.tx) + renderWireRow('RX &larr;', w.rx);
          if (w.tx.wire_hex) {
            log(`wire TX (${w.tx.bytes} B): ${w.tx.wire_hex}`);
          }
        }

        async function refresh() {
          try {
            const r = await fetch('/api/status');
            const d = await r.json();
            if (!d.ok) return;
            document.getElementById('status-pill').textContent = 'ONLINE';
            document.getElementById('transport-badge').textContent = d.client.transport_kind;
            document.getElementById('pid-badge').textContent = d.client.pid;
            document.getElementById('clock-badge').textContent = (d.client.clock || 'ntsc').toUpperCase();
            if (d.wire) renderWire(d.wire);
            latestRegs = d.regs || [];
            document.getElementById('regs').innerHTML = latestRegs.map((v, i) =>
              `<div class="reg" title="$${(0xD400 + i).toString(16).toUpperCase()}"><span class="addr">${i.toString(16).padStart(2,'0').toUpperCase()}</span><span class="val">${v.toString(16).padStart(2,'0').toUpperCase()}</span></div>`
            ).join('');
          } catch (_) {
            document.getElementById('status-pill').textContent = 'OFFLINE';
          }
        }

        let activeTab = 'control';

        function escHtml(s) {
          return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
        }

        function highlightCode(src, lang) {
          const kwList = lang === 'c'
            ? 'void|int|uint8_t|uint16_t|uint32_t|size_t|static|const|return|switch|case|default|if|else|while|for|break|include|define'
            : lang === 'spin'
            ? 'CON|OBJ|VAR|PUB|PRI|DAT|repeat|if|else|case|return|byte|word|long'
            : 'defmodule|defp|def|do|end|case|when|with|else|if|for|into|use|alias|require|import|fn|true|false|nil';
          const re = lang === 'c'
            ? new RegExp(`(\\/\\/.*$|"[^"]*"|\\b(?:${kwList})\\b|\\b(?:0x[0-9a-fA-F]+|\\d+)\\b)`, 'g')
            : lang === 'spin'
            ? new RegExp(`('.*$|"[^"]*"|\\b(?:${kwList})\\b|\\b(?:\\$[0-9a-fA-F]+|\\d+)\\b)`, 'g')
            : new RegExp(`(#.*$|"[^"]*"|\\b(?:${kwList})\\b|\\b(?:0x[0-9a-fA-F]+|\\d+)\\b)`, 'g');
          return src.split('\n').map((line, i) => {
            const num = String(i + 1).padStart(3, ' ') + '  ';
            const html = escHtml(line).replace(re, (m) => {
              if (m.startsWith('//') || m.startsWith('#') || m.startsWith("'")) return `<span class="tok-com">${m}</span>`;
              if (m.startsWith('"')) return `<span class="tok-str">${m}</span>`;
              if (/^(0x|\$|\d)/.test(m)) return `<span class="tok-num">${m}</span>`;
              return `<span class="tok-kw">${m}</span>`;
            });
            return `<span class="tok-com">${num}</span>${html}`;
          }).join('\n');
        }

        function selectTab(id) {
          activeTab = id;
          document.querySelectorAll('#tabs .tab').forEach(b => b.classList.toggle('active', b.dataset.tab === id));
          const isControl = id === 'control';
          document.getElementById('tab-control').style.display = isControl ? 'grid' : 'none';
          document.getElementById('tab-code').style.display = isControl ? 'none' : 'block';
          if (!isControl && codeFiles[id]) {
            const f = codeFiles[id];
            document.getElementById('code-path').textContent = f.path;
            document.getElementById('code-stats').textContent = `${f.lines} lines · ${f.bytes} B`;
            document.getElementById('code-body').innerHTML = highlightCode(f.code, f.lang);
          }
        }

        async function loadCodeTabs() {
          const res = await fetch('/api/code');
          const data = await res.json();
          const tabsEl = document.getElementById('tabs');
          codeFiles = {};
          for (const f of (data.files || [])) {
            codeFiles[f.id] = f;
            const btn = document.createElement('button');
            btn.className = 'tab';
            btn.dataset.tab = f.id;
            btn.textContent = `${f.label} (${f.lines})`;
            btn.onclick = () => selectTab(f.id);
            tabsEl.appendChild(btn);
          }
        }

        const keyMap = Object.fromEntries(notes.map(x => [x.k, x.n]));
        window.addEventListener('keydown', e => {
          if (e.repeat) return;
          const n = keyMap[e.key.toLowerCase()];
          if (n !== undefined) noteOn(n);
        });
        window.addEventListener('keyup', e => {
          const n = keyMap[e.key.toLowerCase()];
          if (n !== undefined) noteOff(n);
        });

        buildKbd();
        refresh();
        loadCodeTabs();
        setInterval(refresh, 1000);
      </script>
    </body>
    </html>
    """
  end
end
