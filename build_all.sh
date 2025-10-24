#!/usr/bin/env bash
# build-in-container.sh
# Baut alle Unterordner, die einen PKGBUILD enthalten, in einem Arch-Linux-Container.
# Dependencies werden NICHT im Skript gepflegt – makepkg installiert sie selbst (-s/--needed).
set -euo pipefail

# --- Konfig via ENV ---------------------------------------------
ENGINE="${ENGINE:-}"                     # docker|podman (auto, wenn leer)
IMAGE="${IMAGE:-archlinux:latest}"      # Container-Image
ROOT="${1:-.}"                           # Wurzelpfad für die Suche
OUTDIR="${OUTDIR:-dist}"                 # Artefakte landen hier
CONTINUE_ON_ERROR="${CONTINUE_ON_ERROR:-0}"  # 1 = Fehler pro Paket ignorieren
MAKEFLAGS_ENV="${MAKEFLAGS:-"-j$(nproc)"}"   # Build-Parallelität
MAKEPKG_FLAGS_DEFAULT=(-s --needed --noconfirm) # Deps automatisch, non-interaktiv
# Alternativ: export MAKEPKG_FLAGS="--syncdeps --rmdeps -f"
IFS=' ' read -r -a MAKEPKG_FLAGS <<< "${MAKEPKG_FLAGS:-${MAKEPKG_FLAGS_DEFAULT[*]}}"

# Optional: Pacman-Cache vom Host mounten (beschleunigt Builds)
PACMAN_CACHE_HOST="${PACMAN_CACHE_HOST:-$PWD/.cache/pacman}"
PACMAN_CACHE_CONT="/var/cache/pacman/pkg"
USE_CACHE="${USE_CACHE:-1}"

# --- Engine auto-detect -----------------------------------------
if [[ -z "${ENGINE}" ]]; then
  if command -v docker >/dev/null 2>&1; then ENGINE=docker
  elif command -v podman >/dev/null 2>&1; then ENGINE=podman
  else
    echo "Fehler: Weder docker noch podman gefunden. Setze ENGINE oder installiere eins davon." >&2
    exit 1
  fi
fi

# --- PKGBUILD-Verzeichnisse finden -------------------------------
mapfile -t PKGDIRS < <(find "$ROOT" -type f -iname 'PKGBUILD' -printf '%h\n' | sed 's|^\./||' | sort -u)
if (( ${#PKGDIRS[@]} == 0 )); then
  echo "Keine PKGBUILDs gefunden unter: $ROOT"
  exit 0
fi

mkdir -p "$OUTDIR"
if (( USE_CACHE == 1 )); then mkdir -p "$PACMAN_CACHE_HOST"; fi

# Eindeutiger Containername
CID="aur-build-$(date +%s)"

# --- Container starten ------------------------------------------
RUN_ARGS=(run -d -it --rm
  -v "$PWD:/repo:Z"    # :Z erlaubt SELinux-kompatiblen Kontext; mit docker ignoriert
  -w /repo
  --name "$CID"
)
if (( USE_CACHE == 1 )); then
  RUN_ARGS+=( -v "$PACMAN_CACHE_HOST:$PACMAN_CACHE_CONT:Z" )
fi

$ENGINE "${RUN_ARGS[@]}" "$IMAGE" bash >/dev/null

cleanup() { $ENGINE stop "$CID" >/dev/null || true; }
trap cleanup EXIT

# --- Container-Basis einrichten ---------------------------------
$ENGINE exec "$CID" bash -lc "
  set -e
  pacman -Syy --noconfirm archlinux-keyring
  pacman -Syu --noconfirm
  # Nur generische Tools – KEINE festen Deps deiner Pakete.
  pacman -S --noconfirm --needed sudo base-devel git namcap jq

  # Unprivilegierter Builder (makepkg darf nicht root sein)
  useradd -m -G wheel builder
  echo '%wheel ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/01-wheel-nopasswd
  chown -R builder:builder /repo
"

# --- Pakete bauen ------------------------------------------------
STATUS=0
for dir in "${PKGDIRS[@]}"; do
  echo "==> Baue: $dir"
  LOG="$OUTDIR/$(basename "$dir")-build.log"

  # Tipp: Wenn Upstream-Tags für pkgver() nötig sind, reicht meist ein erster Dry-Run.
  # Wir lassen makepkg selbst alles tun; wer will, kann hier noch 'git fetch --tags' ergänzen.

  if ! $ENGINE exec -e MAKEFLAGS="$MAKEFLAGS_ENV" "$CID" bash -lc "
    set -euo pipefail
    cd \"/repo/$dir\"
    sudo -u builder bash -lc '
      set -euo pipefail
      makepkg ${MAKEPKG_FLAGS[*]}
    '
  " | tee "$LOG"; then
    echo "!! Build fehlgeschlagen: $dir (Log: $LOG)"
    if (( CONTINUE_ON_ERROR == 0 )); then STATUS=1; break; else STATUS=1; fi
  fi

  # Artefakte einsammeln
  find "$dir" -maxdepth 1 -name '*.pkg.tar.zst' -exec cp -v {} "$OUTDIR"/ \; || true
  # SRCINFO hilfreich für AUR
  if [[ -f "$dir/.SRCINFO" ]]; then cp -v "$dir/.SRCINFO" "$OUTDIR/$(basename "$dir").SRCINFO" || true; fi
done

echo "==> Fertig. Artefakte: $OUTDIR"
exit $STATUS
