#!/bin/sh
# MQTT -> Wake-on-LAN relay for OpenWrt (router 10.10.101.1).
# HA presses an MQTT button -> publishes to homeagent/wol/<name> -> router sends a
# layer-2 broadcast magic packet with etherwake on br-lan (works across HA's subnet).
# Only names in the allowlist below can be woken.

BROKER=10.10.200.232
IFACE=br-lan
BASE=homeagent/wol

# Which PCs may be woken, one per line: name|MAC|HA device id (the agent's device, so the button
# lands on that device). The real MACs live only on the router, so this file isn't in the repo.
# See wol-relay.targets.example.
TARGETS_FILE=${WOL_TARGETS:-/etc/wol-relay.targets}
TARGETS=$(grep -v '^[[:space:]]*#' "$TARGETS_FILE" 2>/dev/null)
if [ -z "$TARGETS" ]; then
  logger -t wol-relay "no targets in $TARGETS_FILE"
  exit 1
fi

mac_for() { echo "$TARGETS" | awk -F'|' -v n="$1" '$1==n{print $2}'; }

publish_discovery() {
  echo "$TARGETS" | while IFS='|' read -r name mac dev; do
    [ -n "$name" ] || continue
    mosquitto_pub -h "$BROKER" -r -t "homeassistant/button/wol_${name}/config" -m \
"{\"name\":\"Wake\",\"has_entity_name\":true,\"unique_id\":\"wol_relay_${name}\",\"object_id\":\"${name}_wake_lan\",\"icon\":\"mdi:power\",\"command_topic\":\"$BASE/$name\",\"payload_press\":\"PRESS\",\"availability_topic\":\"$BASE/status\",\"device\":{\"identifiers\":[\"$dev\"]}}"
  done
}

publish_discovery
mosquitto_pub -h "$BROKER" -r -t "$BASE/status" -m online

# -v prints "topic payload"; LWT marks the relay offline if the router/sub dies.
mosquitto_sub -h "$BROKER" -i "wol-relay-router-$$" -k 30 -v -t "$BASE/+" \
  --will-topic "$BASE/status" --will-payload offline --will-retain |
while read -r topic payload; do
  name=${topic##*/}
  # The broker shows us "offline" after it restarts or drops us. We are clearly running, so say so again.
  if [ "$name" = status ]; then
    [ "$payload" = offline ] && mosquitto_pub -h "$BROKER" -r -t "$BASE/status" -m online
    continue
  fi
  mac=$(mac_for "$name")
  if [ -n "$mac" ]; then
    etherwake -b -i "$IFACE" "$mac"; etherwake -i "$IFACE" "$mac"
    logger -t wol-relay "woke $name ($mac)"
  else
    logger -t wol-relay "ignored unknown target '$name'"
  fi
done
