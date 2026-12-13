defmodule Oira.Stage24ShowcaseMcpTest do
  use OiraWeb.LiveCase, async: false

  alias Oira.Access
  alias Oira.Brain.HuggingFace, as: HFBrain
  alias Oira.Edition
  alias Oira.MCP.ToolSpaces

  describe "Gemma 4 / HF Brain live MCP Tool Spaces calling" do
    test "discovers enabled MCP Tool Space, executes tool_calls in BEAM, and returns final answer" do
      tmp_dir = Path.join(System.tmp_dir!(), "oira_s24_ts_#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf(tmp_dir) end)

      http_post = fn _url, _headers, payload ->
        case payload["method"] do
          "tools/list" ->
            {:ok, 200,
             %{
               "jsonrpc" => "2.0",
               "id" => payload["id"],
               "result" => %{
                 "tools" => [
                   %{
                     "name" => "get_weather",
                     "description" => "Fetch live weather for a city",
                     "inputSchema" => %{
                       "type" => "object",
                       "properties" => %{"city" => %{"type" => "string"}},
                       "required" => ["city"]
                     }
                   }
                 ]
               }
             }}

          "tools/call" ->
            city = get_in(payload, ["params", "arguments", "city"]) || "unknown"

            {:ok, 200,
             %{
               "jsonrpc" => "2.0",
               "id" => payload["id"],
               "result" => %{
                 "content" => [%{"type" => "text", "text" => "Sunny and 22C in #{city}"}]
               }
             }}
        end
      end

      {:ok, ts_pid} =
        ToolSpaces.start_link(name: nil, data_dir: tmp_dir, http_post: http_post)

      {:ok, _} = ToolSpaces.set_enabled("pollen-robotics/reachy-mini-weather-tool", true, ts_pid)

      calls = :atomics.new(1, [])

      plug = fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        decoded = Jason.decode!(raw)
        n = :atomics.add_get(calls, 1, 1)

        if n == 1 do
          assert is_list(decoded["tools"])
          [tool | _] = decoded["tools"]
          fn_name = get_in(tool, ["function", "name"])
          assert fn_name =~ "weather"

          body =
            Jason.encode!(%{
              "choices" => [
                %{
                  "message" => %{
                    "role" => "assistant",
                    "content" => nil,
                    "tool_calls" => [
                      %{
                        "id" => "call_weather_1",
                        "type" => "function",
                        "function" => %{
                          "name" => fn_name,
                          "arguments" => ~s({"city":"Madrid"})
                        }
                      }
                    ]
                  }
                }
              ]
            })

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, body)
        else
          # Follow-up turn MUST include the MCP tool output message!
          assert Enum.any?(decoded["messages"], fn m ->
                   m["role"] == "tool" and String.contains?(m["content"] || "", "Sunny and 22C in Madrid")
                 end)

          body =
            Jason.encode!(%{
              "choices" => [
                %{"message" => %{"role" => "assistant", "content" => "It is sunny and 22C in Madrid right now!"}}
              ]
            })

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, body)
        end
      end

      assert {:ok, resp} =
               HFBrain.reply(
                 [%{role: :user, content: "What is the weather in Madrid?"}],
                 token: "demo_tok_s24",
                 plug: plug,
                 tool_spaces_server: ts_pid,
                 tool_spaces_opts: [token: "demo_tok_s24"]
               )

      assert resp.text =~ "22C in Madrid"
      assert is_list(resp.usage["tools_used"])
      assert length(resp.usage["tools_used"]) == 1
    end
  end

  describe "Access single-use Launcher bootstrap hash" do
    test "verifies raw token from SHA-256 hash file and deletes file immediately" do
      tmp_dir = Path.join(System.tmp_dir!(), "oira_s24_acc_#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf(tmp_dir) end)

      raw_token = "launcher_demo_token_#{System.unique_integer([:positive])}"
      hash_hex = :crypto.hash(:sha256, raw_token) |> Base.encode16(case: :lower)
      hash_file = Path.join(tmp_dir, "launcher_bootstrap.sha256")
      File.write!(hash_file, hash_hex <> "\n")

      {:ok, acc_pid} =
        Access.start_link(
          name: nil,
          data_dir: tmp_dir,
          bootstrap: false,
          provision_transport: false,
          bootstrap_hash_file: hash_file
        )

      refute File.exists?(hash_file)
      assert {:ok, grant} = Access.verify(acc_pid, raw_token)
      assert grant.role == :admin
      assert grant.label == "Reachy Mini Launcher"
    end
  end

  describe "Oira Live Showcase LiveView & OIRA_EDITION toggle" do
    setup do
      prev_edition = Application.get_env(:oira, :edition)
      on_exit(fn ->
        if is_nil(prev_edition),
          do: Application.delete_env(:oira, :edition),
          else: Application.put_env(:oira, :edition, prev_edition)
      end)

      {:ok, _grant, raw_token} = Access.create_grant("Stage24 Admin", :admin, 3600)
      conn = build_conn() |> get("/access/link/#{raw_token}")
      {:ok, conn: conn}
    end

    test "renders 1-screen Oira Live Showcase with Live Eyes, MCP drawer, and BEAM proof HUD", %{conn: conn} do
      Application.put_env(:oira, :edition, :full)
      assert Edition.full?()

      {:ok, view, html} = live(conn, "/showcase")
      assert html =~ "Oira Live"
      assert has_element?(view, "#showcase-hf-bar")
      assert has_element?(view, "#showcase-camera-stage")
      assert has_element?(view, "#showcase-chat")
      assert has_element?(view, "#showcase-motion-pad")
      assert has_element?(view, "#showcase-beam-proof")
      refute has_element?(view, "#showcase-full-studio-link")

      # Open MCP Tools drawer and verify Pollen official spaces are visible
      html_mcp = view |> element("#showcase-mcp-toggle-btn") |> render_click()
      assert html_mcp =~ "pollen-robotics/reachy-mini-search-tool"
      assert html_mcp =~ "pollen-robotics/reachy-mini-weather-tool"

      # Verify Look & Describe uses Lean-4-authorized :human actor for explicit snapshot
      assert {:ok, snap} = Oira.Vision.Snapshot.capture(explicit: true, actor: :human, label: "Showcase Look")
      assert is_binary(snap.image_base64)

      # Verify Fullscreen Demo HUD toggle renders live inference & latency HUD overlay
      assert has_element?(view, "#showcase-latency-bar")
      hud_html = view |> element("#showcase-fullscreen-btn") |> render_click()
      assert has_element?(view, "#showcase-hud-telemetry")
      assert has_element?(view, "#showcase-exit-fullscreen-btn")
      assert hud_html =~ "Live Inference Pipeline"

      # Exit Fullscreen HUD cleanly
      _ = view |> element("#showcase-exit-fullscreen-btn") |> render_click()
      refute has_element?(view, "#showcase-hud-telemetry")
    end

    test "strips spoken emotion stage directions and defaults HF Qwen3 voice to Aiden" do
      prev_brain = Application.get_env(:oira, :brain)
      prev_vp = Application.get_env(:oira, :voice_pipeline)

      on_exit(fn ->
        if is_nil(prev_brain), do: Application.delete_env(:oira, :brain), else: Application.put_env(:oira, :brain, prev_brain)
        if is_nil(prev_vp), do: Application.delete_env(:oira, :voice_pipeline), else: Application.put_env(:oira, :voice_pipeline, prev_vp)
      end)

      clean =
        Oira.Voice.RobotConversationLoop.sanitize_for_speech(
          "*Claps hands together happily* You're so **polite**! [excited] (smiles warmly)"
        )

      assert clean == "You're so polite!"

      Oira.Voice.TTS.set_voice("af_heart")
      {:ok, st} = Oira.Companion.HFStack.activate_full_hf_cloud()
      assert st.tts_voice == "Aiden"
    end

    test "in showcase edition, / and /studio redirect to /showcase and hide Full Studio link", %{conn: conn} do
      Application.put_env(:oira, :edition, :showcase)
      assert Edition.showcase?()

      {:ok, root_view, _html} = live(conn, "/")
      assert has_element?(root_view, "#oira-showcase")

      {:ok, view, _html} = live(conn, "/showcase")
      assert has_element?(view, "#oira-showcase")
      refute has_element?(view, "#showcase-full-studio-link")
    end

    test "1-click HF PKCE OAuth defaults to Oira public client and preserves safe LAN return_url" do
      alias Oira.Companion.HFAuth

      assert HFAuth.oauth_client_id() == "67cbe1f7-e4e8-4a52-b3a3-4f2ebfb0dbc4"
      assert HFAuth.default_redirect_uri("192.168.1.44") == "http://reachy-mini.local:6767/api/hf-auth/oauth/callback"
      assert HFAuth.default_redirect_uri("localhost") == "http://localhost:6767/api/hf-auth/oauth/callback"

      tmp_dir = Path.join(System.tmp_dir!(), "oira_hf_oauth_pkce_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(tmp_dir) end)

      fake_post = fn _url, _headers, {:form, _form} ->
        {:ok, 200, %{"access_token" => "oauth_mock_access_token_123456", "expires_in" => 3600}}
      end

      fake_get = fn _url, _headers ->
        {:ok, 200, %{"name" => "oira-tester", "fullname" => "Oira Tester"}}
      end

      {:ok, pid} =
        HFAuth.start_link(
          name: nil,
          data_dir: tmp_dir,
          allow_env: false,
          http_post: fake_post,
          http_get: fake_get
        )

      {:ok, %{authorize_url: url, state: st}} =
        HFAuth.create_oauth_session(
          "http://reachy-mini.local:6767/api/hf-auth/oauth/callback",
          [return_url: "http://192.168.1.44:6767/showcase"],
          pid
        )

      assert url =~ "client_id=67cbe1f7-e4e8-4a52-b3a3-4f2ebfb0dbc4"
      assert url =~ "code_challenge_method=S256"

      {:ok, res} = HFAuth.exchange_code("auth_code_123", st, [], pid)
      assert res.authenticated == true
      assert res.username == "oira-tester"
      assert res.return_url == "http://192.168.1.44:6767/showcase"

      # External phishing return_url must be stripped to nil
      {:ok, %{state: st2}} =
        HFAuth.create_oauth_session(
          "http://reachy-mini.local:6767/api/hf-auth/oauth/callback",
          [return_url: "https://evil.example/steal"],
          pid
        )

      {:ok, res2} = HFAuth.exchange_code("auth_code_456", st2, [], pid)
      assert res2.return_url == nil
    end
  end
end
