# existing guests the owner opened to the agent (install-agent.sh --allow=IDS)
# Sourced by install-agent.sh (needs lib.sh). 

GUEST_SCRIPT='set -e
if ! command -v sshd >/dev/null 2>&1 && [ ! -x /usr/sbin/sshd ]; then
  if command -v apt-get >/dev/null 2>&1; then DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openssh-server >/dev/null
  elif command -v apk >/dev/null 2>&1; then apk add -q openssh && rc-update add sshd default >/dev/null && rc-service sshd start >/dev/null
  else echo "no sshd and no apt/apk to install it"; exit 3; fi
fi
mkdir -p /root/.ssh && chmod 700 /root/.ssh && touch /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys
grep -qxF "$K" /root/.ssh/authorized_keys || echo "$K" >> /root/.ssh/authorized_keys
systemctl enable --now ssh >/dev/null 2>&1 || systemctl enable --now sshd >/dev/null 2>&1 || service ssh start >/dev/null 2>&1 || true'
REVOKE_SCRIPT='[ -f /root/.ssh/authorized_keys ] && sed -i "/ labagent@/d" /root/.ssh/authorized_keys; true'
guest_run() {   # guest_run TYPE ID SCRIPT K -> runs SCRIPT as root inside the guest (pct exec / guest agent)
  if [ "$1" = lxc ]; then pct exec "$2" -- env K="$4" sh -c "$3"
  else qm guest exec "$2" --timeout 300 -- env K="$4" sh -c "$3" | perl -MJSON::PP -0777 -ne \
      '$j=decode_json($_); print $j->{"out-data"}//""; print $j->{"err-data"}//""; exit($j->{exitcode}//1)'; fi; }
guest_ip() {
  if [ "$1" = lxc ]; then pct exec "$2" -- sh -c "ip -4 -o addr show scope global | awk '{print \$4}' | cut -d/ -f1 | head -1" 2>/dev/null || true
  else qm_ip "$2"; fi; }
allow_guests() {
  local want="${ALLOW_GUESTS:-${SAVED[ALLOW_GUESTS]:-}}" before="${SAVED[ALLOW_GUESTS]:-}" pub id line type name st ip rows=""
  [ -n "$want$before" ] || return 0
  [ "$want" = none ] && want=""
  pub="$(vm 'cat ~/.ssh/labagent_ed25519.pub')" || die "agent key missing on the VM"
  for id in ${before//,/ }; do   # revoked: in the old list, not in the new one
    [[ ",$want," == *",$id,"* ]] && continue
    line="$(guests | awk -F'\t' -v id="$id" '$1==id')"; [ -n "$line" ] || continue
    if guest_run "$(cut -f2 <<<"$line")" "$id" "$REVOKE_SCRIPT" "" >/dev/null 2>&1; then ok "guest $id: agent access removed"
    else warn "guest $id: could not remove the agent key (guest stopped?)"; fi
  done
  for id in ${want//,/ }; do
    line="$(guests | awk -F'\t' -v id="$id" '$1==id')"
    [ -n "$line" ] || { warn "guest $id not found: skipped"; continue; }
    type="$(cut -f2 <<<"$line")"; name="$(cut -f3 <<<"$line")"; st="$(cut -f8 <<<"$line")"
    { [ "$id" != "$AGENT_VMID" ] && [ "$(cut -f4 <<<"$line")" != 1 ]; } || { warn "guest $id is the agent VM or a template: skipped"; continue; }
    [ "$(cut -f7 <<<"$line")" = "$NODE" ] || { warn "guest $id is on node $(cut -f7 <<<"$line"): run the installer there"; continue; }
    [ "$st" = running ] || { warn "guest $id ($name) is not running: skipped (start it, re-run)"; continue; }
    if ! guest_run "$type" "$id" "$GUEST_SCRIPT" "$pub" 2>&1 | sed 's/^/      /'; then
      warn "guest $id ($name): could not set up ssh access$( [ "$type" = qemu ] && echo ' (needs qemu-guest-agent running in it)')"; continue; fi
    ip="$(guest_ip "$type" "$id")"
    [ -n "$ip" ] || { warn "guest $id ($name): key added but no IPv4 address found"; continue; }
    rows+="$id $name $ip root"$'\n'; ok "guest $id ($name, $ip): agent can ssh in as root"
  done
  save ALLOW_GUESTS "${want:-none}"
  # the VM's list + ssh config section, rewritten every run (empty list = no access)
  printf '%s' "$rows" | vm 'umask 077; cat > ~/.config/labagent/guests' || die "writing the guest list failed"
  printf '%s' "$rows" | vm 'c=~/.ssh/config; touch $c; sed -i "/^# BEGIN labagent guests/,/^# END labagent guests/d" $c
    { echo "# BEGIN labagent guests"; while read -r id n ip u; do [ -n "$ip" ] && printf "Host %s %s\n  HostName %s\n  User root\n  IdentityFile ~/.ssh/labagent_ed25519\n  StrictHostKeyChecking accept-new\n" "$n" "$ip" "$ip"; done; echo "# END labagent guests"; } >> $c' \
    || die "writing the ssh config failed"
}

