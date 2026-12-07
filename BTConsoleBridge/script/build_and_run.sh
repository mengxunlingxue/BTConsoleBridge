#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
"$root/script/package.sh" --debug-app
bundle="$root/dist/debug/BTConsoleBridge.app"
case "${1:-run}" in
    run|--verify|--logs)
        # Only replace the GUI staged by this build. Bridge sessions belong to launchd's agent.
        if [[ -n "$(pgrep -f -x "$bundle/Contents/MacOS/BTConsoleBridge" || true)" ]]; then
            pkill -TERM -f -x "$bundle/Contents/MacOS/BTConsoleBridge" || true
        fi
        open -n "$bundle"
        case "${1:-run}" in
            --verify) sleep 1; pgrep -f -x "$bundle/Contents/MacOS/BTConsoleBridge" ;;
            --logs) /usr/bin/log stream --level info --predicate 'subsystem == "com.btconsole.BTConsoleBridge"' ;;
        esac
        ;;
    --debug) lldb -- "$bundle/Contents/MacOS/BTConsoleBridge" ;;
    *) echo "Usage: $0 [--verify|--logs|--debug]" >&2; exit 2 ;;
esac
