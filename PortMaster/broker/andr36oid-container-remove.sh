#!/system/bin/sh
# Full-screen removal uses the storage lock and a durable, identity-pinned plan.
container_is_removed() {
  valid_id "$1" && valid_id "$2" || return 1
  local marker
  marker="$CONTROL/removed/$1"
  [ -f "$marker" ] && [ ! -L "$marker" ] && [ "$(stat -c %s "$marker")" -le 65 ] &&
    [ "$(cat "$marker")" = "$2" ]
}
container_forget_removed() {
  valid_id "$1" || return 1
  [ ! -e "$CONTROL/removed/$1" ] || { rm -f "$CONTROL/removed/$1" && "$SUPPORT" fsync "$CONTROL/removed"; }
}
container_remove_card_present() {
  local dir uuid dev opts wanted path
  path=$1; wanted=$2
  [ -z "$path" ] && return 0
  while IFS="$(printf '\t')" read -r dir uuid dev opts; do
    if [ "$dir" = "$path" ] && [ "$(printf '%s' "$uuid" | tr '[:upper:]' '[:lower:]')" = "$wanted" ]; then
      case ",$opts," in *,rw,*) return 0;; esac
    fi
  done <<EOF_REMOVAL_CARDS
$(image_cards)
EOF_REMOVAL_CARDS
  return 1
}
container_remove_finish() (
  local id plan generation card uuid dev ino path folder= tree current temporary record
  id=$1; valid_id "$id" || return 2
  plan="$CONTROL/removals/$id"
  [ -d "$plan" ] && [ ! -L "$plan" ] && [ -f "$plan/ready" ] || return 1
  mkdir -p "$CONTROL/container-leases" && chmod 0700 "$CONTROL/container-leases" || return 1
  exec 6>"$CONTROL/container-leases/$id.lock"
  flock -n 6 6>&6 || return 1
  generation=$(cat "$plan/generation")
  valid_id "$generation" || return 1
  if [ -e "$CONTROL/containers/$id.conf" ]; then
    record=$(container_descriptor "$id") || return 1
    [ "$(field "$record" generation)" = "$generation" ] && [ "$(field "$record" kind)" = fullscreen ] || return 1
  fi
  [ "$(container_running_state "$id")" = stopped ] || return 1
  card=$(cat "$plan/card"); uuid=$(cat "$plan/uuid")
  container_remove_card_present "$card" "$uuid" || return 1
  tree="$STATE/images/$id"
  [ ! -L "$STATE/images" ] && [ ! -L "$tree" ] || return 1
  if [ -d "$tree" ]; then
    "$SUPPORT" content-filesystem "$tree" >/dev/null || return 1
    awk -v p="$tree" '$2==p || index($2,p "/")==1 {bad=1} END {exit bad}' /proc/mounts || return 1
  fi
  while IFS="$(printf '\t')" read -r dev ino path; do
    [ -n "$path" ] || continue
    case "$path" in "$card"/subsystem/*/*) ;; *) return 1 ;; esac
    folder=${path%/*}
    [ "${folder%/*}" = "$card/subsystem" ] && { [ ! -e "$folder" ] || [ "$(readlink -f "$folder")" = "$folder" ]; } || return 1
    if [ -e "$path" ] || [ -L "$path" ]; then "$SUPPORT" remove "$path" "$dev" "$ino" || return 1; fi
  done < "$plan/files"
  [ -z "$folder" ] || [ ! -d "$folder" ] || "$SUPPORT" fsync "$folder" || return 1
  if [ -d "$tree" ]; then
    rm -rf "$tree" || return 1
    "$SUPPORT" fsync "$STATE/images" || return 1
  fi
  if [ -z "$card" ]; then
    # The reserved partition is unregistered, without erasing or repartitioning
    # it. Its exact generation is now an explicitly reusable slot.
    mkdir -p "$CONTROL/removed" && chmod 0700 "$CONTROL/removed" || return 1
    temporary=$(mktemp "$CONTROL/removed/.remove.XXXXXX") || return 1
    printf '%s\n' "$generation" > "$temporary" && "$SUPPORT" fsync "$temporary" &&
      mv -f "$temporary" "$CONTROL/removed/$id" && "$SUPPORT" fsync "$CONTROL/removed" || { rm -f "$temporary"; return 1; }
  fi
  rm -f "$CONTROL/containers/$id.conf" "$CONTROL/containers/$id.conf.warm" "$CONTROL/unusable/$id-$generation" "$CONTROL/ready/$id-"* "$CONTROL/versions/$id-"* || return 1
  current=$(getprop "$SELECT_PROP")
  if [ "$current" = "$id" ]; then setprop "$SELECT_PROP" "" || return 1; fi
  rm -f "$plan/ready" "$plan/generation" "$plan/card" "$plan/uuid" "$plan/files" && rmdir "$plan" || return 1
  "$SUPPORT" fsync "$CONTROL/removals"
)
container_remove() {
  local id record selected others plan file info candidate dev ino
  id=$1; valid_id "$id" && [ "${OPERATION_LOCKED:-0}" = 1 ] || return 2
  if [ -f "$CONTROL/removals/$id/ready" ]; then container_remove_finish "$id"; return $?; fi
  record=$(container_descriptor "$id") || return 1
  [ "$(field "$record" kind)" = fullscreen ] && [ "$(container_running_state "$id")" = stopped ] || return 1
  selected=$(getprop "$SELECT_PROP")
  [ -n "$selected" ] || selected=$(container_default_id) || selected=
  if [ "$selected" = "$id" ]; then
    others=$(awk -F '\t' -v id="$id" '!/^[#]/ && $1!=id {n++} END {print n+0}' "$STATE/containers.tsv") || return 1
    if [ "$others" != 0 ]; then publish select_error choose_default; return 3; fi
  fi
  IMAGE=
  resolve_selected_image "$id" || return 1
  [ "$FAMILY" = "$id" ] && valid_id "$GENERATION" || return 1
  mkdir -p "$CONTROL/removals"; chmod 0700 "$CONTROL/removals"
  plan="$CONTROL/removals/$id"
  # An unpublished plan cannot have deleted anything; discard only its own data.
  if [ -d "$plan" ] && [ ! -L "$plan" ]; then rm -f "$plan/generation" "$plan/card" "$plan/uuid" "$plan/files"; rmdir "$plan" || return 1; fi
  mkdir "$plan" || return 1
  printf '%s\n' "$GENERATION" > "$plan/generation"
  : > "$plan/card"; : > "$plan/uuid"; : > "$plan/files"
  if [ "${SOURCE_TRANSPORT:-file}" = file ]; then
    [ "$CARD_RW" = 1 ] && [ "$(readlink -f "$IMAGE_DIR")" = "$IMAGE_DIR" ] || return 1
    printf '%s\n' "$CARD" > "$plan/card"; printf '%s\n' "$CARD_UUID" > "$plan/uuid"
    for candidate in "$SOURCE" "$EFFECTIVE"; do
      [ "${candidate%/*}" = "$IMAGE_DIR" ] && [ ! -L "$candidate" ] || return 1
      case "$candidate" in *"
"*|*"$(printf '\t')"*) return 1;; esac
      if [ -e "$candidate.meta" ] || [ -L "$candidate.meta" ]; then
        info=$(completion_record "$candidate") || return 1
        [ "$(field "$info" source_id)" = "$id" ] || return 1
      fi
      for file in "$candidate" "$candidate.meta"; do
        [ -e "$file" ] || [ -L "$file" ] || continue
        [ -f "$file" ] && [ ! -L "$file" ] || return 1
        info=$(stat -c '%d %i' "$file") || return 1
        dev=${info% *}; ino=${info#* }
        # Duplicate SOURCE=EFFECTIVE entries are harmless identity-checked no-ops.
        printf '%s\t%s\t%s\n' "$dev" "$ino" "$file" >> "$plan/files"
      done
    done
  fi
  for file in generation card uuid files; do "$SUPPORT" fsync "$plan/$file" || return 1; done
  : > "$plan/ready"; "$SUPPORT" fsync "$plan/ready" && "$SUPPORT" fsync "$plan" && "$SUPPORT" fsync "$CONTROL/removals" || return 1
  container_remove_finish "$id"
}
container_remove_recover() {
  local plan id result=0
  [ "${OPERATION_LOCKED:-0}" = 1 ] || return 1
  for plan in "$CONTROL"/removals/*; do
    [ -d "$plan" ] && [ ! -L "$plan" ] && [ -f "$plan/ready" ] || continue
    id=${plan##*/}; valid_id "$id" || continue
    container_remove_finish "$id" || result=1
  done
  return "$result"
}
