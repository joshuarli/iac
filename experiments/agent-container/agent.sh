# Starts the agent in its container: sh agent.sh MODEL PROMPT. The forwarder gives it an address that it can use.
/box31/bin/xsh /box31/forward.xsh -- 127.0.0.1:8080 /run/model/socket 2>/tmp/forward.log &
n=0
until grep -q ready /tmp/forward.log; do
  n=$((n + 1))
  [ "$n" -lt 100 ] || exit 3
  sleep 0.1
done
export LD_LIBRARY_PATH=/box31/lib
exec /box31/bin/node /box31/pi/@earendil-works/pi-coding-agent/dist/bundle/cli.js --print --mode json --provider box31 --model "$1" \
  --thinking high --tools read,bash,edit,write --no-session --no-extensions --no-skills --no-prompt-templates --no-themes --no-mcp \
  --no-approve --offline "$2" </dev/null
