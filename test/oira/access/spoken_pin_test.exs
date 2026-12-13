defmodule Oira.Access.SpokenPinTest do
  use ExUnit.Case, async: true

  alias Oira.Access
  alias Oira.Access.SpokenPin

  describe "SpokenPin pure speech builder & two-tier synthesis" do
    test "formats 6-digit PINs in spaced 3-digit groups repeated twice in EN & ES" do
      en = SpokenPin.build_speech("482915", "en")
      assert en == "Your Oira pairing code is: 4, 8, 2... 9, 1, 5. Again: 4, 8, 2... 9, 1, 5."

      es = SpokenPin.build_speech("019304", "es")
      assert es == "Tu código de acceso de Oira es: 0, 1, 9... 3, 0, 4. Repito: 0, 1, 9... 3, 0, 4."
    end

    test "prefers AI TTS when available and falls back cleanly to offline TTS when unauthenticated/offline" do
      assert {:ok, "AI_WAV", :ai_tts} =
               SpokenPin.synthesize_wav("hi", "en",
                 ai_tts_fn: fn _, _ -> {:ok, "AI_WAV"} end,
                 offline_fn: fn _, _ -> {:ok, "OFFLINE_WAV", :offline_espeak} end
               )

      assert {:ok, "OFFLINE_WAV", :offline_espeak} =
               SpokenPin.synthesize_wav("hi", "es",
                 ai_tts_fn: fn _, _ -> {:error, :ai_tts_not_authenticated} end,
                 offline_fn: fn _, _ -> {:ok, "OFFLINE_WAV", :offline_espeak} end
               )
    end
  end

  describe "Access physical-presence spoken PIN security invariants" do
    setup do
      tmp = Path.join(System.tmp_dir!(), "oira_spoken_pin_#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp)
      on_exit(fn -> File.rm_rf(tmp) end)

      parent = self()

      {:ok, server} =
        Access.start_link(
          name: nil,
          data_dir: tmp,
          bootstrap: false,
          provision_transport: false,
          spoken_pin_cooldown_seconds: 30,
          speak_fn: fn pin, lang -> send(parent, {:spoken_pin, pin, lang}) end
        )

      {:ok, server: server}
    end

    test "never returns PIN to caller, enforces cooldown, replaces old spoken PIN, and redeems single-use", %{
      server: server
    } do
      assert {:ok, meta} = Access.request_spoken_pin(server, language: "es")
      assert meta == %{expires_in_seconds: 300, cooldown_seconds: 30}
      refute Map.has_key?(meta, :pin)

      assert_received {:spoken_pin, pin1, "es"}
      assert Regex.match?(~r/^\d{6}$/, pin1)

      # Cooldown blocks rapid re-triggering
      assert {:error, {:cooldown, remaining}} = Access.request_spoken_pin(server, language: "en")
      assert is_integer(remaining) and remaining >= 1 and remaining <= 30

      # Minting a second spoken PIN invalidates the first (single active PIN invariant)
      tmp2 = Path.join(System.tmp_dir!(), "oira_spoken_pin2_#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp2)
      on_exit(fn -> File.rm_rf(tmp2) end)
      parent = self()

      {:ok, s2} =
        Access.start_link(
          name: nil,
          data_dir: tmp2,
          bootstrap: false,
          provision_transport: false,
          spoken_pin_cooldown_seconds: 0,
          speak_fn: fn pin, lang -> send(parent, {:spoken_pin_s2, pin, lang}) end
        )

      assert {:ok, _} = Access.request_spoken_pin(s2, language: "en")
      assert_received {:spoken_pin_s2, old_pin, "en"}

      assert {:ok, _} = Access.request_spoken_pin(s2, language: "en")
      assert_received {:spoken_pin_s2, new_pin, "en"}

      assert {:error, :invalid} = Access.redeem_pin(s2, old_pin, 3_600)
      assert {:ok, grant, _token} = Access.redeem_pin(s2, new_pin, 3_600)
      assert grant.role == :admin

      # Single-use: second redemption of new_pin fails
      assert {:error, :invalid} = Access.redeem_pin(s2, new_pin, 3_600)
    end

    test "brute-force rate limits after 5 invalid PIN attempts in 60 seconds", %{server: server} do
      for _ <- 1..5 do
        assert {:error, :invalid} = Access.redeem_pin(server, "000000", 3_600)
      end

      assert {:error, :rate_limited} = Access.redeem_pin(server, "123456", 3_600)
    end
  end
end
