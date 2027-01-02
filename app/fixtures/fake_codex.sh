#!/bin/sh
# Stands in for Codex' CLI in the tests, like `fake_ai.sh` for Claude's. It answers only if
# it gets the text it expects, and the list with the one model that has no tools.

case "$*" in
    --version) echo "codex-cli 0.180.0" ;;
    "login status") echo "Logged in using ChatGPT" >&2 ;;
    "debug models --bundled") echo '{"models":[{"slug":"other","priority":2,"visibility":"list"},{"slug":"first","priority":1,"visibility":"list","shell_type":"shell_command"}]}' ;;
    *" exec "*)
        list=$(printf '%s' "$*" | sed -n 's/.*model_catalog_json="\([^"]*\)".*/\1/p')
        case "$(cat "$list")" in
            '{"models":[{"slug":"first",'*'"shell_type":"disabled"'*) ;;
            *) exit 1 ;;
        esac
        case "$(cat)" in
            '{"instruction":"whole","selection":"two","document":"one\n\ntwo\n\nthree"}') new=TWO ;;
            '{"instruction":"edges","selection":"żó  ","document":"  one\n\nżó  \ntwo\n"}') new="ŻÓ  " ;;
            *) exit 1 ;;
        esac
        echo '{"type":"thread.started"}'
        echo '{"type":"turn.started"}'
        printf '%s\n' "{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"{\\\"replacement\\\":\\\"$new\\\"}\",\"phase\":\"final_answer\"}}"
        echo '{"type":"turn.completed"}' ;;
    *) exit 1 ;;
esac
