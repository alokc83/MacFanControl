# MacFanControl (MFC)

MacFanControl is a native macOS app for watching and controlling your Mac's fans. It is a SwiftUI
front end for [macfan](https://github.com/raminsharifi/MacFanControl) by Ramin Sharifi,
which talks to the SMC directly through IOKit.

- Live fan RPM, target, mode and a 4-minute RPM history per fan
- Temperatures: average, hottest sensor, smoothed hotspot
- Manual fan speed, or a temperature-response fan curve
- Menu bar item with current RPM and quick actions
- Fans return to automatic control when MacFanControl quits — or crashes

Apple Silicon, macOS 14 or later.

## How it works

| Part | What it does |
|------|--------------|
| `agent/` | `macfan-agent`, a small Rust binary built on the macfan library. Reads fans and temperatures, applies fan commands and curves. |
| `Sources/` | SwiftUI app. Talks to the agent over two FIFOs: line commands in, one JSON state line per second out. |

Reading never needs privileges. **Enable Control** relaunches the agent as root through
the standard macOS administrator prompt. When the app exits for any reason, the agent sees
EOF on its command pipe and restores automatic fan control before exiting.

## Build

Needs Rust (`cargo`) and the Xcode command line tools.

```sh
./build.sh            # ad-hoc signed build/MacFanControl.app
open build/MacFanControl.app
```

Notarized release (Developer ID required):

```sh
xcrun notarytool store-credentials MacFanControl --apple-id <you@example.com> --team-id <TEAMID>
SIGN_ID="Developer ID Application: <Name> (<TEAMID>)" ./release.sh
```

## Disclaimer

MacFanControl overrides macOS thermal management. Running fans below what the system wants under
load means more heat. Use at your own risk — see [LICENSE](LICENSE).
