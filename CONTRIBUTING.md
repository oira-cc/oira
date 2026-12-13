# Contributing to Oira (`oira.cc`)

Thank you for helping build an open, safe, joyful robotics OS for curious kids, educators, and Elixir/OTP builders!

## Sacred Design Principles

1. **The robot is ONE body, not 9 motors**: Never bypass `Oira.Motor.Controller` or open `/dev/ttyAMA3` from a second process.
2. **Let it crash (with supervision)**: Do not wrap internal errors in silent catch-all `try/rescue`.
3. **Zero Python on the CM4**: Keep all on-robot runtime code in Elixir/OTP + Rustler NIFs. Heavy AI organs belong on optional LAN/Tailscale companion hosts or Cloud BYOK.
4. **Hardware-optional development**: Every feature must run smoothly in MuJoCo 4.1.0 simulation (`MIX_TARGET=host`) when no physical Reachy Mini is attached.
5. **100% Non-Destructive Coexistence**: Never modify Pollen Robotics' stock `/venvs/mini_daemon`, `reachy-mini-bluetooth.service`, or system `apt`/kernel packages.

## Local Development Workflow

```bash
mix deps.get
MIX_TARGET=host mix compile --warnings-as-errors
MIX_TARGET=host mix test
```

Before opening a Pull Request, run the full 6-gate verification suite and confirm **`GATE GREEN`**:

```bash
./scripts/verify_gate.sh
```

If you add UI copy using `gettext(...)`, extract and translate both English and Spanish catalogs:

```bash
MIX_TARGET=host mix gettext.extract --merge
```

## License

By contributing to Oira, you agree that your contributions will be licensed under the **Apache License 2.0** ([LICENSE.md](LICENSE.md)).
