#!/bin/sh
# Stands in for Claude's CLI in the tests of `child.m` and of what is around it. It needs
# no account and no network. The first word says what to do.

claude() {
    echo '{"type":"system","subtype":"init","tools":[],"mcp_servers":[],"apiKeySource":"none"}'
    echo '{"type":"assistant","message":{"content":[{"type":"text","text":"…"}]}}'
    echo "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"$1\",\"stop_reason\":\"end_turn\",\"permission_denials\":[]}"
}

case "$1" in
    --version) echo "2.1.358 (Claude Code)" ;;
    auth) echo '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty"}' ;;
    -p)
        input=$(cat)
        case "$input" in
            *'"instruction":"slow"'*) sleep 300 ;;
            *'"instruction":"fail"'*) exit 3 ;;
            *'"instruction":"babble"'*) claude "Here you are: two" ;;
            # Only for exactly this, and only this once.
            *'"instruction":"whole"'*) if [ "$input" = '{"instruction":"whole","selection":"two","document":"one\n\ntwo\n\nthree"}' ]; then claude '{\"replacement\":\"TWO\"}'; fi ;;
            # The same with an answer that nothing else gets.
            *'"instruction":"exact"'*) if [ "$input" = '{"instruction":"exact","selection":"two","document":"one\n\ntwo\n\nthree"}' ]; then claude '{\"replacement\":\"EXACT\"}'; fi ;;
            # With blanks at both ends of all of it.
            *'"instruction":"edges"'*) if [ "$input" = '{"instruction":"edges","selection":"żó  ","document":"  one\n\nżó  \ntwo\n"}' ]; then claude '{\"replacement\":\"ŻÓ  \"}'; fi ;;
            *'"instruction":"wait"'*) sleep 0.6; claude '{\"replacement\":\"TWO\"}' ;;
            *'"instruction":"same"'*) claude '{\"replacement\":\"two\"}' ;;
            *) claude '{\"replacement\":\"TWO\"}' ;;
        esac ;;
    # What it was started with.
    tell) shift; printf '[%s]\n' "$@"; echo "in $(pwd)"; ls -A; env | sort; cat ;;
    model) cat "$2" ;;
    code) echo said; echo wrong >&2; exit "$2" ;;
    # Ends without reading what it is sent.
    deaf) claude '{\"replacement\":\"TWO\"}' ;;
    deaf2) exit 7 ;;
    flood) while :; do echo 0123456789012345678901234567890123456789012345678901234567890123456789; done ;;
    flood2) while :; do echo 0123456789012345678901234567890123456789012345678901234567890123456789 >&2; done ;;
    sleep) sleep 300 ;;
    # Leaves a file that says that it ran.
    mark) echo ran > "$2"; echo here ;;
    stubborn) trap '' TERM; echo here; while :; do sleep 1; done ;;
    # Leaves another one behind that holds on to its output.
    leaves) trap '' TERM; (trap '' TERM; exec sleep 300) & echo "$!" ;;
    # The same, but it is gone at once itself, and says who is left in the file $2.
    leaves2) (trap '' TERM; exec sleep 300) >/dev/null 2>&1 & echo "$!" > "$2" ;;
    late) sleep "$2"; echo late ;;
    alive) kill -0 "$2" 2>/dev/null ;;
esac
