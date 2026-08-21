#!/usr/bin/env bash
# Interactive picker for k9s debug-pod plugin (fzf + gum).
# args: <context> <namespace>
set -euo pipefail

CTX="${1:-}"
NS="${2:-}"
IMAGES_FILE="${IMAGES_FILE:-$HOME/.k9s-scripts/images.yaml}"

# fzf/gum live in /opt/homebrew/bin; k9s may not inherit brew's PATH.
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

# k9s stock skin palette.
COL_BORDER="#1E90FF"   # dodgerblue — frames
COL_TITLE="#00FFFF"    # aqua       — titles
COL_ACCENT="#9932CC"   # darkorchid — selection/highlight
COL_INFO="#2E8B57"     # seagreen   — info/success
COL_ERROR="#FF3333"    # red        — errors
COL_DIM="240"          # gray       — muted

export FZF_DEFAULT_OPTS="${FZF_DEFAULT_OPTS:-} \
  --color=border:$COL_BORDER,header:$COL_TITLE,prompt:$COL_BORDER,\
pointer:$COL_ACCENT,marker:$COL_ACCENT,hl:$COL_ACCENT,hl+:$COL_TITLE,\
fg+:$COL_TITLE,bg+:-1,info:$COL_INFO"

need() { command -v "$1" >/dev/null || { echo "missing dep: $1" >&2; read -r -p "press enter to close" _; exit 3; }; }
need kubectl
need fzf
need gum

bail() {
  gum style --foreground "$COL_ERROR" --bold "$*"
  read -r -p "press enter to close" _ || true
  exit 2
}

[[ -z "$CTX" || -z "$NS" ]]      && bail "no context/namespace passed (ctx='$CTX' ns='$NS')"
[[ "$NS" == "all" ]]              && bail "refusing: 'all namespaces' scope. pick a concrete ns in k9s."
[[ -f "$IMAGES_FILE" ]]           || bail "images file not found: $IMAGES_FILE (copy images.yaml.sample to images.yaml)"

# Parse the '- item' entries under 'images:' from images.yaml. Trailing '#'
# comments and surrounding whitespace are stripped.
mapfile -t IMAGES < <(
  awk '/^ *- / { sub(/^ *- */, ""); sub(/[ \t]*#.*$/, ""); sub(/[ \t]+$/, ""); if (length) print }' "$IMAGES_FILE"
)
(( ${#IMAGES[@]} > 0 )) || bail "no images defined in $IMAGES_FILE"

gum style --border rounded --border-foreground "$COL_BORDER" --padding "0 2" --margin "0 0 1 0" \
  "$(gum style --bold --foreground "$COL_TITLE" 'k9s debug pod spawner')" \
  "context:   $CTX" \
  "namespace: $NS"

# --- image ---
IMAGE_CHOICE=$(gum choose \
  --header "image (Enter to pick, 'custom...' to type your own)" \
  --header.foreground="$COL_TITLE" \
  "${IMAGES[@]}" \
  "custom...") || exit 130

if [[ "$IMAGE_CHOICE" == "custom..." ]]; then
  IMAGE=$(gum input --header "custom image" --value "${IMAGES[0]}" --width 120) || exit 130
  [[ -z "$IMAGE" ]] && IMAGE="${IMAGES[0]}"
else
  IMAGE="$IMAGE_CHOICE"
fi

# --- secrets ---
mapfile -t SECRETS < <(
  kubectl --context="$CTX" -n "$NS" get secrets \
    --no-headers -o custom-columns=NAME:.metadata.name,TYPE:.type 2>/dev/null \
    | awk '$2 != "kubernetes.io/service-account-token" && $2 != "helm.sh/release.v1" {print $1}' \
    | sort
)

SELECTED=()
if (( ${#SECRETS[@]} == 0 )); then
  gum style --foreground "$COL_DIM" "(no user secrets in $NS)"
else
  mapfile -t SELECTED < <(
    printf '%s\n' "${SECRETS[@]}" | fzf \
      --multi \
      --height=80% \
      --border=rounded \
      --prompt="secrets> " \
      --header="TAB=toggle · Enter=confirm · Esc=none" \
      --preview="kubectl --context='$CTX' -n '$NS' describe secret {} | head -60" \
      --preview-window=right:60%:wrap \
      || true
  )
fi

# --- secret mount mode ---
MOUNT_MODE=files
if (( ${#SELECTED[@]} > 0 )); then
  MODE_CHOICE=$(gum choose \
    --header "mount ${#SELECTED[@]} secret(s) as" \
    --header.foreground="$COL_TITLE" \
    "files at /secrets/<name> (default)" \
    "env vars (envFrom secretRef)") || exit 130
  case "$MODE_CHOICE" in
    env*) MOUNT_MODE=env ;;
    *)    MOUNT_MODE=files ;;
  esac
fi

# --- lifecycle ---
LIFECYCLE_CHOICE=$(gum choose \
  --header "on shell exit" \
  --header.foreground="$COL_TITLE" \
  "destroy pod (default)" \
  "keep pod running (detach, re-attach with kubectl exec)") || exit 130

case "$LIFECYCLE_CHOICE" in
  destroy*) LIFECYCLE=destroy ;;
  keep*)    LIFECYCLE=keep ;;
  *)        LIFECYCLE=destroy ;;
esac

# --- overrides ---
POD="debug-$(id -un | tr 'A-Z' 'a-z' | tr -c 'a-z0-9-' '-' | sed 's/-\+/-/g;s/^-//;s/-$//' | cut -c1-20)-$RANDOM"

if [[ "$LIFECYCLE" == "keep" ]]; then
  CONTAINER_CMD='["tail","-f","/dev/null"]'
  STDIN_TTY_FIELDS=''
else
  CONTAINER_CMD='["bash"]'
  STDIN_TTY_FIELDS='"stdin": true, "stdinOnce": true, "tty": true,'
fi

vjson=""; mjson=""; efjson=""
for s in "${SELECTED[@]}"; do
  [[ -z "$s" ]] && continue
  if [[ "$MOUNT_MODE" == "env" ]]; then
    efjson+="{\"secretRef\":{\"name\":\"$s\"}},"
  else
    safe="sec-$(echo "$s" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9-' '-' | sed 's/-\+/-/g;s/^-//;s/-$//' | cut -c1-60)"
    vjson+="{\"name\":\"$safe\",\"secret\":{\"secretName\":\"$s\"}},"
    mjson+="{\"name\":\"$safe\",\"mountPath\":\"/secrets/$s\",\"readOnly\":true},"
  fi
done
VOLS="[${vjson%,}]"
MNTS="[${mjson%,}]"
ENVFROM="[${efjson%,}]"

OVERRIDES=$(cat <<JSON
{
  "apiVersion": "v1",
  "spec": {
    "imagePullSecrets": [{"name": "registry-credentials"}],
    "volumes": $VOLS,
    "containers": [{
      "name": "$POD",
      "image": "$IMAGE",
      "imagePullPolicy": "IfNotPresent",
      $STDIN_TTY_FIELDS
      "command": $CONTAINER_CMD,
      "envFrom": $ENVFROM,
      "volumeMounts": $MNTS
    }]
  }
}
JSON
)

# --- summary ---
if (( ${#SELECTED[@]} > 0 )); then
  if [[ "$MOUNT_MODE" == "env" ]]; then
    SECRETS_LINE="envFrom: ${SELECTED[*]}"
  else
    SECRETS_LINE="mounts:  ${SELECTED[*]}  (at /secrets/<name>)"
  fi
else
  SECRETS_LINE="secrets: (none)"
fi

gum style --border rounded --border-foreground "$COL_INFO" --padding "0 2" --margin "1 0" \
  "$(gum style --bold --foreground "$COL_INFO" 'spawning')" \
  "pod:      $POD" \
  "image:    $IMAGE" \
  "lifecyc:  $LIFECYCLE" \
  "$SECRETS_LINE"

if [[ "$LIFECYCLE" == "destroy" ]]; then
  exec kubectl run "$POD" \
    --context="$CTX" \
    --namespace="$NS" \
    --image="$IMAGE" \
    --image-pull-policy=IfNotPresent \
    --restart=Never \
    --rm -i --tty \
    --overrides="$OVERRIDES" \
    --command -- bash
fi

# keep-alive: create detached, wait for Ready, exec in interactively.
kubectl run "$POD" \
  --context="$CTX" \
  --namespace="$NS" \
  --image="$IMAGE" \
  --image-pull-policy=IfNotPresent \
  --restart=Never \
  --overrides="$OVERRIDES" \
  --command -- tail -f /dev/null

gum style --foreground "$COL_DIM" "waiting for pod Ready (up to 120s)..."
if ! kubectl wait --for=condition=Ready "pod/$POD" \
      --context="$CTX" --namespace="$NS" --timeout=120s 2>&1; then
  gum style --foreground "$COL_ERROR" --bold "pod did not become Ready. inspect with:"
  gum style "  kubectl --context=$CTX -n $NS describe pod $POD"
  gum style "  kubectl --context=$CTX -n $NS logs $POD"
  read -r -p "press enter to close" _ || true
  exit 4
fi

gum style --border rounded --border-foreground "$COL_INFO" --padding "0 2" --margin "1 0" \
  "$(gum style --bold --foreground "$COL_INFO" 'detached — pod persists after you exit')" \
  "re-attach:  kubectl --context=$CTX -n $NS exec -it $POD -- bash" \
  "cleanup:    kubectl --context=$CTX -n $NS delete pod $POD"

exec kubectl exec -it "$POD" --context="$CTX" --namespace="$NS" -- bash
