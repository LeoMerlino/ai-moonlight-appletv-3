#!/bin/sh
# Small, safe wrappers for the Apple TV developer command file and Make target.
set -eu

TV_SSH_TARGET=${TV_SSH_TARGET:-tv}

usage() {
    cat <<'EOF'
Usage: tools/tv-dev.sh [--tv SSH_TARGET] COMMAND [ARG]

Commands:
  check            Check root SSH and the required Apple TV/MobileSubstrate paths
  deploy           Build and deploy using make deploy
  reload           Ask AppleTV.app to restart Moonlight
  logs [LINES]     Tail /var/mobile/Media/ml_log.txt (default: 80)
  cmd NAME         Send one supported Moonlight dev command
  shot [FILE]      Request and copy a UI screenshot (default: build/tv-shot.png)

Supported dev commands:
  open reload select pair up down left right play forward rewind refresh
  stop menu bleopen bleclose shot

Set TV_SSH_TARGET in the environment, or pass --tv root@APPLE_TV_IP.
EOF
}

if [ "${1:-}" = "--tv" ]; then
    [ "$#" -ge 2 ] || { usage >&2; exit 2; }
    TV_SSH_TARGET=$2
    shift 2
fi

command_name=${1:-}
[ -n "$command_name" ] || { usage >&2; exit 2; }
shift

send_dev_command() {
    dev_command=$1
    case "$dev_command" in
        open|reload|select|pair|up|down|left|right|play|forward|rewind|refresh|stop|menu|bleopen|bleclose|shot)
            ssh "$TV_SSH_TARGET" "printf '%s\\n' '$dev_command' > /var/mobile/Media/ml_cmd.txt"
            ;;
        *)
            echo "Unsupported dev command: $dev_command" >&2
            exit 2
            ;;
    esac
}

case "$command_name" in
    check)
        [ "$#" -eq 0 ] || { usage >&2; exit 2; }
        ssh "$TV_SSH_TARGET" 'set -eu
[ "$(id -u)" = 0 ] || { echo "SSH login must be root." >&2; exit 1; }
[ -d /Applications/AppleTV.app/Appliances ] || { echo "AppleTV appliance directory missing." >&2; exit 1; }
[ -d /Library/MobileSubstrate/DynamicLibraries ] || { echo "MobileSubstrate directory missing." >&2; exit 1; }
[ -d /var/mobile/Media ] || { echo "Media directory missing." >&2; exit 1; }
echo "Apple TV developer prerequisites: OK"'
        ;;
    deploy)
        [ "$#" -eq 0 ] || { usage >&2; exit 2; }
        make deploy TV_SSH_TARGET="$TV_SSH_TARGET"
        ;;
    reload)
        [ "$#" -eq 0 ] || { usage >&2; exit 2; }
        send_dev_command reload
        ;;
    logs)
        lines=${1:-80}
        [ "$#" -le 1 ] || { usage >&2; exit 2; }
        case "$lines" in ''|*[!0-9]*) echo "LINES must be a positive integer." >&2; exit 2 ;; esac
        [ "$lines" -gt 0 ] || { echo "LINES must be greater than zero." >&2; exit 2; }
        ssh "$TV_SSH_TARGET" "tail -n $lines /var/mobile/Media/ml_log.txt"
        ;;
    cmd)
        [ "$#" -eq 1 ] || { usage >&2; exit 2; }
        send_dev_command "$1"
        ;;
    shot)
        [ "$#" -le 1 ] || { usage >&2; exit 2; }
        destination=${1:-build/tv-shot.png}
        send_dev_command shot
        sleep 2
        mkdir -p "$(dirname "$destination")"
        scp "$TV_SSH_TARGET:/var/mobile/Media/ml_shot.png" "$destination"
        echo "Saved UI screenshot to $destination"
        ;;
    -h|--help|help)
        usage
        ;;
    *)
        usage >&2
        exit 2
        ;;
esac
