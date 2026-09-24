#!/usr/bin/env bash
# Waybar custom module: 2D workspace display for ONE monitor (per-output bar).
# Renders the active row's 10 columns as digits 1..9,0 (key layout) with the
# active column highlighted and occupied columns brighter; prefixed by the row
# number. Event-driven via Hyprland's socket2. Mirrors the quickshell behaviour.
MON="${1:?monitor name required}"
export HYPRLAND_INSTANCE_SIGNATURE="${HYPRLAND_INSTANCE_SIGNATURE:-$(ls -t /run/user/$(id -u)/hypr/ 2>/dev/null | head -1)}"

case "$MON" in
  DP-1) BASE=0 ;;
  HDMI-A-1) BASE=100 ;;
  moonlight) BASE=200 ;;
  *) BASE=0 ;;
esac

emit() {
  local aid rel row start occ out c wid digit
  aid=$(hyprctl monitors -j 2>/dev/null | jq -r --arg m "$MON" '.[]|select(.name==$m)|.activeWorkspace.id' 2>/dev/null)
  [[ -z "$aid" || "$aid" == "null" ]] && aid=$((BASE+1))
  rel=$((aid - BASE)); (( rel<1 || rel>100 )) && rel=1
  row=$(( (rel-1)/10 )); start=$((BASE + row*10))
  occ=$(hyprctl workspaces -j 2>/dev/null | jq -r --argjson s "$start" '.[]|select(.windows>0)|.id|select(.> $s and .<= ($s+10))|.-$s' 2>/dev/null)
  out="<span foreground='#ef9f76' weight='bold'>${row}</span>  "
  for c in $(seq 1 10); do
    digit=$((c % 10)); wid=$((start + c))
    if (( wid == aid )); then
      out+="<span background='#8caaee' foreground='#181926' weight='bold'> ${digit} </span>"
    elif grep -qx "$c" <<<"$occ"; then
      out+="<span foreground='#c6d0f5'> ${digit} </span>"
    else
      out+="<span foreground='#585b70'> ${digit} </span>"
    fi
  done
  printf '%s\n' "$out"
}

emit
SOCK="$XDG_RUNTIME_DIR/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket2.sock"
socat -u UNIX-CONNECT:"$SOCK" - 2>/dev/null | while read -r line; do
  case "$line" in
    workspace*|focusedmon*|createworkspace*|destroyworkspace*|moveworkspace*|openwindow*|closewindow*|movewindow*) emit ;;
  esac
done
