# nightly Proxmox backup jobs
# Sourced by install-agent.sh (needs lib.sh). 

backup_jobs() {
  local st have
  if [ "$BACKUPS" != on ]; then info "nightly backups: off in the setup (existing labradoor-agent backup jobs are left as they are)"; return 0; fi
  st="$(pvesm status -content backup 2>/dev/null | awk 'NR>1 && $3=="active"{print $1}')"
  pick BACKUP_STORAGE "$st" "$(grep -x local <<<"$st" || head -1 <<<"$st")" "Storage for nightly backups ($(tr '\n' ' ' <<<"$st"))"
  [ -n "$BACKUP_STORAGE" ] || { warn "no storage allows backups: nightly backup not set up (enable 'VZDump backup file' on a storage)"; return 0; }
  # "comment<TAB>id<TAB>prune" per existing job
  have="$(pvesh get /cluster/backup --output-format json 2>/dev/null | perl -MJSON::PP -0777 -ne \
    'print join("\n", map { join("\t", $_->{comment} // "", $_->{id} // "", $_->{"prune-backups"} // "") } @{decode_json($_)})' 2>/dev/null || true)"
  bjob "labradoor-agent: agent VM $AGENT_VMID" --vmid "$AGENT_VMID"
  bjob "labradoor-agent: pool agent" --pool agent
  # Labradoor itself (upstream installer: container tagged "labradoor"), small, worth a nightly copy
  # every one on this node; not those in pool agent (already in the pool job)
  local lid; for lid in $(guests | awk -F'\t' -v n="$NODE" '$2=="lxc" && $7==n && $5!="agent" && $6 ~ /(^|;)labradoor(;|$)/ {print $1}'); do
    bjob "labradoor-agent: Labradoor CT $lid" --vmid "$lid"; done
}
bjob() {   # bjob COMMENT TARGET-ARGS...: create once, identified by its comment
  local c="$1" row id prune; shift
  row="$(awk -F'\t' -v c="$c" '$1==c' <<<"$have" | head -1)"
  if [ -n "$row" ]; then
    id="$(cut -f2 <<<"$row")"; prune="$(cut -f3 <<<"$row")"
    # older installs kept 7: on a small system disk that can fill it; keep KEEP_BACKUPS (default 3)
    if [ -n "$id" ] && [ "$prune" != "keep-last=$KEEP_BACKUPS" ]; then
      pvesh set "/cluster/backup/$id" --prune-backups "keep-last=$KEEP_BACKUPS" >/dev/null \
        && ok "backup job now keeps $KEEP_BACKUPS: $c" || warn "could not change retention of: $c"
    else ok "nightly backup exists: $c"; fi
    return
  fi
  pvesh create /cluster/backup --schedule "$BACKUP_TIME" --storage "$BACKUP_STORAGE" --mode snapshot --compress zstd \
    --prune-backups "keep-last=$KEEP_BACKUPS" --enabled 1 --comment "$c" "$@" >/dev/null \
    && ok "nightly backup $BACKUP_TIME to $BACKUP_STORAGE, last $KEEP_BACKUPS kept: $c" || warn "could not create the backup job: $c"
}

