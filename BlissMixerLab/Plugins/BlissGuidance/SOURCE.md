# Bundled shared guidance-host source

This directory is a source-only copy of
[`chrober/lms-bliss-guidance-host`](https://github.com/chrober/lms-bliss-guidance-host),
commit `4f001e3`.

`Discovery.pm` additionally includes scoring, host-budget and similarity
presentation validation through shared-host commit `7fefca8`. `SettingsModel.pm` and the settings template
include boxed-group support from shared-host commit `30c6b5a`. The remainder
of the bundle has not been refreshed as part of these changes.

It is bundled so the Lab release has no hidden Lyrion-plugin dependency. Refresh
it reproducibly from the authoritative checkout with:

```powershell
./scripts/sync-guidance-host.ps1
```

Only the host-neutral discovery, policy, and JSONL runtime code belongs here.
Native guidance providers are installed and released separately.
