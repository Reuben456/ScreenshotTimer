# Screenshot Timer

Takes screenshots automatically on a fixed or random interval, as a small macOS app or a shell script.

- Fixed or random intervals, with a global hotkey to start and stop
- Optional auto-click at a chosen spot just before each capture (for example, to advance slides)
- Script version with format, output folder and "keep the newest N" options

**Built with:** Swift · SwiftUI · Bash

## Use

```
./build.sh                                # builds ScreenshotTimer.app
./screenshot-timer.sh -i 10 -f jpg -k 500 # or: every 10 s, jpg, keep newest 500
```

Needs Screen Recording permission.
