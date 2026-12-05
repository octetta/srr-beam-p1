defmodule SrrP1Test do
  use ExUnit.Case

  alias SrrP1.Client

  @emu_path Path.expand("../../../build/sid_emu", __DIR__)

  test "midi_to_sid_freq computes accurate NTSC and PAL 16-bit frequency words" do
    # A4 (440 Hz): round(440 * 16_777_216 / 1_022_727.1) = 7218
    assert Client.midi_to_sid_freq(69, :ntsc) == 7218
    # PAL: round(440 * 16_777_216 / 985_248.4) = 7493
    assert Client.midi_to_sid_freq(69, :pal) == 7493
  end

  test "end-to-end SrrP1.Client <-> C sid_emu (--no-audio)" do
    {emu_port, udp_port} = start_sid_emu()

    try do
      {:ok, sid} = Client.start_link(transport: {:udp, {127, 0, 0, 1}, udp_port})

      assert {:ok, "PONG"} = Client.ping(sid)

      assert {:ok, %{backend: :headless, chips: 6, voices: 3, clock: :ntsc}} =
               Client.identify(sid)

      assert :ok = Client.reset(sid)
      assert :ok = Client.write_reg(sid, 0x18, 0x0F)
      assert :ok = Client.note_on(sid, 0, 69, wave: :pulse, ad: 0x08, sr: 0xA0, pw: 2048)

      {:ok, regs} = Client.read_regs(sid)
      assert byte_size(regs) == 25
      # Voice 1 CR ($04) has pulse (0x40) | gate (0x01) = 0x41
      assert :binary.at(regs, 0x04) == 0x41
      # Master volume ($18) = 0x0F
      assert :binary.at(regs, 0x18) == 0x0F

      assert :ok = Client.note_off(sid, 0, wave: :pulse)
      {:ok, regs2} = Client.read_regs(sid)
      assert :binary.at(regs2, 0x04) == 0x40

      assert :ok = Client.set_filter(sid, 1024, 5, 0x07, 0x1F)
      {:ok, regs3} = Client.read_regs(sid)
      assert :binary.at(regs3, 0x18) == 0x1F

      assert :ok = Client.stop(sid)
    after
      stop_sid_emu(emu_port)
    end
  end

  test "Web UI HTTP endpoints and OTP supervision recovery" do
    {emu_port, udp_port} = start_sid_emu()

    try do
      {:ok, sup} =
        SrrP1.Supervisor.start_link(
          client_name: :test_p1_client,
          web_name: :test_p1_web,
          transport: {:udp, {127, 0, 0, 1}, udp_port},
          port: 0
        )

      port = SrrP1.Web.port(:test_p1_web)

      {200, html} = http_req(port, "GET", "/")
      assert html =~ "srr-beam-p1"
      assert html =~ "MOS 6581 SID"

      {200, code_json} = http_req(port, "GET", "/api/code")
      code_resp = JSON.decode!(code_json)
      assert length(code_resp["files"]) == 8
      assert Enum.any?(code_resp["files"], &(&1["id"] == "spin_multi"))
      assert Enum.any?(code_resp["files"], &(&1["id"] == "wire_ex"))

      {200, status_json} = http_req(port, "GET", "/api/status")
      status = JSON.decode!(status_json)
      assert status["ok"] == true
      assert length(status["regs"]) == 25
      old_pid = status["client"]["pid"]

      {200, note_json} = http_req(port, "POST", "/api/note_on?voice=0&note=60&wave=saw")
      note_resp = JSON.decode!(note_json)
      assert note_resp["ok"] == true
      assert note_resp["wire"]["tx"]["svc"] == 0x0050
      assert note_resp["wire"]["tx"]["op"] == 0x0002
      assert note_resp["wire"]["rx"]["type"] == "reply"

      {200, _} = http_req(port, "POST", "/api/note_off?voice=0&wave=saw")
      {200, _} = http_req(port, "POST", "/api/reset")

      {200, _} = http_req(port, "POST", "/api/crash")
      Process.sleep(60)

      {200, recovered_json} = http_req(port, "GET", "/api/status")
      recovered = JSON.decode!(recovered_json)
      assert recovered["ok"] == true
      assert recovered["client"]["pid"] != old_pid

      Supervisor.stop(sup)
    after
      stop_sid_emu(emu_port)
    end
  end

  defp start_sid_emu do
    assert File.exists?(@emu_path), "build/sid_emu missing — run `make emu` first"
    {:ok, sock} = :gen_udp.open(0, [:binary])
    {:ok, udp_port} = :inet.port(sock)
    :gen_udp.close(sock)

    port =
      Port.open(
        {:spawn_executable, @emu_path},
        [
          :binary,
          :exit_status,
          args: ["-p", Integer.to_string(udp_port), "--ntsc", "--no-audio", "--parent-stdin"]
        ]
      )

    Process.sleep(100)
    {port, udp_port}
  end

  defp stop_sid_emu(port) do
    if Port.info(port) != nil, do: Port.close(port)
  end

  defp http_req(port, method, path) do
    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    :ok = :gen_tcp.send(sock, "#{method} #{path} HTTP/1.1\r\nHost: localhost\r\n\r\n")
    raw = recv_all(sock, <<>>)
    :gen_tcp.close(sock)

    [head, body] = String.split(raw, "\r\n\r\n", parts: 2)
    [status_line | _] = String.split(head, "\r\n")
    [_http, code_str | _] = String.split(status_line, " ")
    {String.to_integer(code_str), body}
  end

  defp recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, chunk} -> recv_all(sock, acc <> chunk)
      {:error, :closed} -> acc
    end
  end
end
