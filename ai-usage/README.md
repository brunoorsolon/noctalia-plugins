# AI Usage

Compact multi-provider AI plan usage for [Noctalia](https://github.com/noctalia-dev/noctalia) v5 (plugin API 43+), built on top of the [`ai-usagebar`](https://github.com/akitaonrails/ai-usagebar) CLI and expanded from the MIT-licensed [`felipeartur/ai-usagebar`](https://github.com/noctalia-dev/community-plugins/tree/main/ai-usagebar) plugin.

## Features

- **Compact multi-provider bar:** shows every configured provider at once as `brand icon + ring gauge` in your own order, with full details and reset countdowns on hover. Also supports `Icon + reading`, `With meters`, and `With names` layouts.
- **Custom ordering + Smart order toggle:** reorder providers directly in the panel (`▲` / `▼`), synced immediately to the bar, or toggle to **Smart order**.
- **Smart "Use now" recommendation:** combines `ai-usagebar --priorities` with waking-hours pacing (`sleep_start_hour` / `sleep_end_hour`), expiring-window urgency, and active 5h session headroom.
- **Safe 5h window priming (manual + IPC):** click **Start 5h** on any idle 5-hour window (or **Prime idle** in the footer) to send a minimal `"1"` prompt through the provider's official CLI with safe, tool-disabled flags (never `--dangerously-skip-permissions`). Refuses to prime already-active windows or accounts at/above `prime_max_weekly_pct` (default 95%), with a 15-minute cooldown per target.
- **Optional local/self-hosted inference status:** reads an optional user-owned JSON file (default `~/.config/noctalia/ai-usage-endpoints.json`) to display OpenAI-compatible `/v1/models`, Ollama `/api/ps` / `/api/tags`, or generic discovery endpoints (`{ "serving": { ... }, "models": [...] }`). Hidden when absent.

## Requirements

- Noctalia v5.4+ (plugin API 43)
- [`ai-usagebar`](https://github.com/akitaonrails/ai-usagebar) and `xdg-open` on `PATH`
- Optional CLIs for 5h window priming: `claude`, `agy`, `opencode`, `codex` (only needed for targets you choose to prime)

## Priming via IPC (and optional systemd timer)

The panel's **Start 5h** / **Prime idle** buttons call the exact same service handler exposed over Noctalia IPC, so you can trigger morning priming from a user `systemd` timer without maintaining a separate script:

```sh
# Prime all idle eligible targets in `prime_targets`
noctalia msg plugin magus/ai-usage:poller all prime

# Or prime specific comma-separated targets
noctalia msg plugin magus/ai-usage:poller all prime anthropic,antigravity:gemini,opencode-go
```

Example `~/.config/systemd/user/ai-usage-prime.service`:

```ini
[Unit]
Description=Prime idle AI 5h rolling windows via Noctalia

[Service]
Type=oneshot
ExecStart=/usr/bin/noctalia msg plugin magus/ai-usage:poller all prime
```

Example `~/.config/systemd/user/ai-usage-prime.timer` (weekdays at 07:00):

```ini
[Unit]
Description=Morning AI 5h window prime

[Timer]
OnCalendar=Mon..Fri 07:00
Persistent=false

[Install]
WantedBy=timers.target
```

Enable with `systemctl --user enable --now ai-usage-prime.timer`. Because the plugin checks current quotas before priming, any provider that is already active or near its weekly/monthly cap is skipped automatically.

## Optional local / self-hosted inference endpoints

Create `~/.config/noctalia/ai-usage-endpoints.json` (or point `endpoints_file` at another path). Plain `http://` is permitted only on loopback (`127.0.0.1`, `localhost`, `[::1]`); remote hosts require `https://`. Token files are read strictly read-only and never logged.

```json
[
  {
    "name": "Local Ollama",
    "url": "http://127.0.0.1:11434/api/ps"
  },
  {
    "name": "GPU Host A",
    "url": "https://llm-host.example/v1/discovery",
    "token_file": "~/.config/my-router/token"
  }
]
```

## License

MIT. Expanded from [`felipeartur/ai-usagebar`](https://github.com/noctalia-dev/community-plugins/tree/main/ai-usagebar) (MIT).
