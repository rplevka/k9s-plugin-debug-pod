# k9s debug pod plugin

k9s plugin, spawn throwaway debug pod in active namespace, straight from pods view. Interactive picker (fzf + gum) for image, secrets to mount, mount mode, lifecycle.

## Requirements

- `kubectl`, `fzf`, `gum` (brew: `brew install fzf gum`)

## Setup

1. Copy script + config into k9s scripts dir:

   ```bash
   mkdir -p ~/.k9s-scripts
   cp spawn-debug-pod.sh ~/.k9s-scripts/
   chmod +x ~/.k9s-scripts/spawn-debug-pod.sh
   cp images.yaml.sample ~/.k9s-scripts/images.yaml   # edit image list to taste
   ```

2. Merge `plugins.yaml` into k9s plugin config (`~/.config/k9s/plugins.yaml`). Adjust `command:` path under `debug-base` if your script lives elsewhere.

3. Restart k9s (or reload config). In pods view:
   - `Shift-B` — interactive spawner (image/secrets/mount-mode/lifecycle picker)
   - `Shift-K` — quick kcat debug pod, no picker

## Notes

- `images.yaml` gitignored — personal image list, not committed.
- Lifecycle "destroy" (default): pod removed on shell exit. "keep": pod detached, re-attach via `kubectl exec`, cleanup manually.
