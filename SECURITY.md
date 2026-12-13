# Security Policy

## Safety & Access Architecture
- **Explicit Camera Consent**: Camera snapshots require explicit user triggers, a visible shutter cue, and `:snapshot_on_demand` capability checks.
- **Default-Deny Capability Authority**: Privileged operations (`arm`, `disarm`, `grant_create`, `grant_revoke`) require explicit human/admin authority.
- **No Disk-Stored Bootstrap Tokens**: The Reachy Mini launcher passes only a single-use SHA-256 hash (`0600`) consumed and deleted on boot.
- **Zero-Lock-In Hardware Safety**: Motors default to disarmed on boot and respect hardware torque & position limits.

## Reporting a Vulnerability
Please report security issues privately via [GitHub Security Advisories](https://github.com/oira-cc/oira/security/advisories/new).
