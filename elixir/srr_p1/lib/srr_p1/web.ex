defmodule SrrP1.Web do
  @moduledoc """
  Zero-dependency OTP `:gen_tcp` HTTP server + single-page HTML/JS UI
  for playing and inspecting the Propeller P1 (`SIDcog`) / `sid_emu` live.
  """

  use GenServer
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
        %{id: id, label: label, path: rel_path, lang: lang, lines: lines, bytes: byte_size(content), code: content}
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
         :ok <- Client.write_batch(client, [{base + 2, Bitwise.band(pw, 0xFF)}, {base + 3, Bitwise.band(Bitwise.bsr(pw, 8), 0x0F)}]) do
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
    spawn(fn -> play_riff(client, name) end)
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
      <title>srr-beam-p1 · Elixir/OTP ↔ Propeller P1 SIDcog / sid_emu</title>
      <style>
        :root {
          --bg: #0f172a; --panel: #1e293b; --border: #334155;
          --text: #e2e8f0; --muted: #94a3b8;
          --accent: #a78bfa; --ok: #4ade80; --warn: #fbbf24; --danger: #f87171;
          --cyan: #38bdf8;
        }
        * { box-sizing: border-box; }
        body {
          margin: 0; font-family: ui-sans-serif, system-ui, -apple-system, sans-serif;
          background: var(--bg); color: var(--text); padding: 20px; line-height: 1.45;
        }
        .wrap { max-width: 1120px; margin: 0 auto; }
        header {
          display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center;
          gap: 12px; margin-bottom: 18px; padding-bottom: 14px; border-bottom: 1px solid var(--border);
        }
        h1 { margin: 0; font-size: 1.35rem; letter-spacing: -0.02em; }
        .sub { color: var(--muted); font-size: 0.9rem; }
        .badge {
          display: inline-flex; align-items: center; gap: 6px; padding: 4px 10px;
          border-radius: 999px; background: #0b1220; border: 1px solid var(--border);
          font-family: ui-monospace, monospace; font-size: 0.8rem;
        }
        .dot { width: 8px; height: 8px; border-radius: 50%; background: var(--ok); }
        .grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(320px, 1fr)); gap: 16px; }
        .card {
          background: var(--panel); border: 1px solid var(--border); border-radius: 10px;
          padding: 16px;
        }
        .card h2 {
          margin: 0 0 12px; font-size: 0.9rem; text-transform: uppercase;
          letter-spacing: 0.06em; color: var(--accent);
        }
        .row { display: flex; flex-wrap: wrap; align-items: center; gap: 8px; margin-bottom: 10px; }
        button {
          background: #0f172a; color: var(--text); border: 1px solid var(--border);
          border-radius: 7px; padding: 7px 12px; cursor: pointer; font-size: 0.84rem; font-weight: 500;
        }
        button:hover { border-color: var(--accent); }
        button.active { background: #4c1d95; border-color: var(--accent); color: #ede9fe; }
        button.danger { background: #450a0a; border-color: #991b1b; color: #fecaca; }
        button.danger:hover { border-color: var(--danger); }
        .kbd {
          display: flex; gap: 4px; overflow-x: auto; padding: 6px 0; user-select: none;
        }
        .key {
          flex: 1 0 36px; height: 96px; border-radius: 6px; border: 1px solid var(--border);
          display: flex; flex-direction: column; justify-content: flex-end; align-items: center;
          padding-bottom: 6px; font-family: ui-monospace, monospace; font-size: 0.72rem; cursor: pointer;
        }
        .key.white { background: #e2e8f0; color: #0f172a; }
        .key.black { background: #111827; color: #cbd5e1; height: 68px; }
        .key.down { background: var(--accent) !important; color: #0f172a !important; }
        .sliders { display: grid; grid-template-columns: 1fr 1fr; gap: 10px; }
        .slider-box { background: #0f172a; border: 1px solid var(--border); border-radius: 7px; padding: 8px 10px; }
        .slider-box label { display: flex; justify-content: space-between; font-size: 0.78rem; color: var(--muted); }
        input[type="range"] { width: 100%; accent-color: var(--accent); }
        .regs {
          display: grid; grid-template-columns: repeat(auto-fill, minmax(74px, 1fr)); gap: 6px;
          font-family: ui-monospace, monospace; font-size: 0.76rem;
        }
        .reg {
          background: #0f172a; border: 1px solid var(--border); border-radius: 6px;
          padding: 5px 6px; text-align: center;
        }
        .reg .addr { color: var(--muted); font-size: 0.68rem; }
        .reg .val { color: var(--cyan); font-weight: 600; font-size: 0.86rem; }
        .wire-box {
          background: #0b1220; border: 1px solid var(--border); border-radius: 8px;
          padding: 10px; font-family: ui-monospace, monospace; font-size: 0.76rem;
          word-break: break-all; margin-top: 10px;
        }
        .wire-row { margin-bottom: 6px; }
        .wire-row:last-child { margin-bottom: 0; }
        .tabs { display: flex; flex-wrap: wrap; gap: 6px; margin-bottom: 10px; }
        pre {
          margin: 0; background: #0b1220; border: 1px solid var(--border); border-radius: 8px;
          padding: 12px; font-size: 0.78rem; overflow-x: auto; max-height: 340px;
        }
      </style>
    </head>
    <body>
      <div class="wrap">
        <header>
          <div>
            <h1>srr-beam-p1 &middot; MOS 6581 SID</h1>
            <div class="sub">Elixir/OTP <code>SRR.Client</code> &harr; SRR Wire v1 &harr; Propeller P1 <code>SIDcog</code> / <code>sid_emu</code></div>
          </div>
          <div class="row" style="margin:0">
            <span class="badge"><span class="dot"></span><span id="transport-badge">connecting...</span></span>
            <span class="badge">PID <span id="pid-badge">-</span></span>
            <button class="danger" onclick="crashClient()">Crash Client (OTP)</button>
          </div>
        </header>

        <div class="grid">
          <div class="card">
            <h2>Synth &amp; Riffs</h2>
            <div class="row">
              <span style="font-size:0.8rem;color:var(--muted)">Voice:</span>
              <button class="active" id="v-0" onclick="setVoice(0)">V1</button>
              <button id="v-1" onclick="setVoice(1)">V2</button>
              <button id="v-2" onclick="setVoice(2)">V3</button>
              <span style="font-size:0.8rem;color:var(--muted);margin-left:6px">Wave:</span>
              <button id="w-tri" onclick="setWave('tri')">Tri</button>
              <button id="w-saw" onclick="setWave('saw')">Saw</button>
              <button class="active" id="w-pulse" onclick="setWave('pulse')">Pulse</button>
              <button id="w-noise" onclick="setWave('noise')">Noise</button>
            </div>

            <div class="slider-box" style="margin-bottom:10px">
              <label><span>Pulse Width (0..4095)</span><span id="lbl-pw">2048 (50%)</span></label>
              <input type="range" id="sl-pw" min="0" max="4095" value="2048" oninput="applyPw()" />
            </div>

            <div class="kbd" id="kbd"></div>

            <div class="row" style="margin-top:10px">
              <button onclick="riff('arp')">C64 Arpeggio</button>
              <button onclick="riff('bass')">Bass Groove</button>
              <button onclick="riff('chord')">3-Voice Chord</button>
              <button onclick="resetSid()">Reset / Silence</button>
            </div>
          </div>

          <div class="card">
            <h2>ADSR, Filter &amp; Volume</h2>
            <div class="row">
              <span style="font-size:0.8rem;color:var(--muted)">Filter Mode:</span>
              <button class="active" id="fm-16" onclick="toggleFMode(16)">LP</button>
              <button id="fm-32" onclick="toggleFMode(32)">BP</button>
              <button id="fm-64" onclick="toggleFMode(64)">HP</button>
              <button id="fm-128" onclick="toggleFMode(128)">3OFF</button>
              <span style="font-size:0.8rem;color:var(--muted);margin-left:6px">Route:</span>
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

            <div class="wire-box" id="wire-box">
              <div class="wire-row">TX &rarr; waiting...</div>
              <div class="wire-row">RX &larr; waiting...</div>
            </div>
          </div>
        </div>

        <div class="card" style="margin-top:16px">
          <h2>$D400&ndash;$D418 Register Matrix (25 Bytes)</h2>
          <div class="regs" id="regs"></div>
        </div>

        <div class="card" style="margin-top:16px">
          <h2>Live Source Inspector</h2>
          <div class="tabs" id="code-tabs"></div>
          <pre id="code-view">Loading source files...</pre>
        </div>
      </div>

      <script>
        let voice = 0, wave = 'pulse', fMode = 16, fRoute = 7, codeFiles = [];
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

        function renderWire(w) {
          const fmt = (dir, f) => !f ? `${dir} —` :
            `${dir} ${f.type.toUpperCase()} svc=0x${f.svc.toString(16)} op=0x${f.op.toString(16)} tid=${f.tid} (${f.bytes} B) payload=${f.payload_hex || '∅'}`;
          document.getElementById('wire-box').innerHTML =
            `<div class="wire-row">${fmt('TX &rarr;', w.tx)}</div><div class="wire-row">${fmt('RX &larr;', w.rx)}</div>`;
        }

        async function refresh() {
          try {
            const r = await fetch('/api/status');
            const d = await r.json();
            if (!d.ok) return;
            document.getElementById('transport-badge').textContent = d.client.transport_kind;
            document.getElementById('pid-badge').textContent = d.client.pid;
            if (d.wire) renderWire(d.wire);
            document.getElementById('regs').innerHTML = d.regs.map((v, i) =>
              `<div class="reg"><div class="addr">$${(0xD400 + i).toString(16).toUpperCase()}</div><div class="val">0x${v.toString(16).padStart(2,'0').toUpperCase()}</div></div>`
            ).join('');
          } catch (_) {}
        }

        async function loadCode() {
          const r = await fetch('/api/code');
          const d = await r.json();
          codeFiles = d.files || [];
          const tabs = document.getElementById('code-tabs');
          tabs.innerHTML = codeFiles.map((f, i) =>
            `<button class="${i===0?'active':''}" onclick="showCode(${i})">${f.label} (${f.lines})</button>`
          ).join('');
          if (codeFiles.length) showCode(0);
        }

        function showCode(idx) {
          const f = codeFiles[idx];
          document.querySelectorAll('#code-tabs button').forEach((b, i) => b.classList.toggle('active', i===idx));
          document.getElementById('code-view').textContent = `// ${f.path}\n\n${f.code}`;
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
        loadCode();
        setInterval(refresh, 1000);
      </script>
    </body>
    </html>
    """
  end
end
