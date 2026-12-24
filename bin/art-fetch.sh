#!/usr/bin/bash
# Reads one MPRIS artwork URL on stdin and prints the path of a validated local
# copy, or nothing when the artwork is rejected. Accepts https, file and base64
# data URLs; caps the transfer size, the image type and the pixel dimensions.
# The URL never appears on a command line, since signed artwork links carry
# access tokens that other local users could read in the process list. Local
# files are read only from the places players keep artwork (see file_allowed).
# A PNG is rewritten to the chunks that draw it. Compressed text and ICC
# profiles are dropped without being inflated, because the shell's decoder
# expands those before it scales the image.
set -u -o pipefail
umask 077
# The widget starts this with a cleared environment; pinning PATH here as well
# means every tool name below resolves only in /usr/bin.
export PATH=/usr/bin
# The byte classes used to check the URL below are ASCII only in the C locale.
export LC_ALL=C
# Nothing reads this script's stderr, so it is discarded rather than left on a
# pipe. Only the final path is written to the original stdout (fd 3), so the
# widget never receives more than one short line.
exec 2>/dev/null 3>&1 1>/dev/null

# Works only inside a private runtime directory: owned by this user, mode 0700,
# not a symlink. Anything else fails closed.
private_dir() {
  [[ -d $1 && ! -L $1 && -O $1 && $(stat -c %a -- "$1") == 700 ]]
}
rt=${XDG_RUNTIME_DIR:-}
[[ -n $rt ]] && private_dir "$rt" || exit 0
dir="$rt/oriolus-audio-visualizer"
mkdir -p -m 700 -- "$dir" || exit 0
[[ -d $dir && ! -L $dir && -O $dir ]] && chmod 700 -- "$dir" || exit 0

max_bytes=4194304 # 4 MiB
max_side=4096

# Each widget instance (one per monitor) tags its files so it only replaces its own.
tag=${ART_TAG:-w}
[[ $tag =~ ^[a-z0-9]{1,16}$ ]] || exit 0

# True for addresses that are not on the public internet: loopback, private,
# link-local, carrier-grade NAT, documentation, benchmarking, multicast and
# reserved IPv4 ranges. For IPv6 only global unicast (2000::/3) is public,
# minus documentation, 6to4 and Teredo, which can embed other addresses.
non_public() {
  local ip=${1,,}
  [[ $ip == ::ffff:* ]] && ip=${ip#::ffff:}
  if [[ $ip =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    local a=$((10#${BASH_REMATCH[1]})) b=$((10#${BASH_REMATCH[2]})) c=$((10#${BASH_REMATCH[3]}))
    ((a == 0 || a == 10 || a == 127 || a >= 224)) && return 0
    ((a == 100 && b >= 64 && b <= 127)) && return 0
    ((a == 169 && b == 254)) && return 0
    ((a == 172 && b >= 16 && b <= 31)) && return 0
    ((a == 192 && b == 0 && (c == 0 || c == 2))) && return 0
    ((a == 192 && b == 88 && c == 99)) && return 0
    ((a == 192 && b == 168)) && return 0
    ((a == 198 && (b == 18 || b == 19))) && return 0
    ((a == 198 && b == 51 && c == 100)) && return 0
    ((a == 203 && b == 0 && c == 113)) && return 0
    return 1
  fi
  [[ $ip =~ ^[23][0-9a-f]{0,3}: ]] || return 0
  [[ $ip == 2001:db8:* || $ip == 2001:0db8:* || $ip == 2002:* || $ip == 2001:0:* || $ip == 2001:0000:* ]] && return 0
  return 1
}

# Local artwork is read only below these directories: the shared temporary
# directory (Chromium, Firefox, Strawberry), the private runtime directory, the
# cache folders of music players (see player_caches) and the music folder
# (cover files next to the tracks). The rest of the cache is not read: browser
# caches, image viewer previews and the thumbnail cache hold copies of private
# images the user has looked at. Every root is stored by its real path, so
# a cache or music folder that is a symlink to another disk still matches the
# canonical file paths checked against it. Each entry ends in a slash so /tmpx
# does not match /tmp. More folders can be listed in folders_file (see
# load_user_roots).
home=
if [[ ${HOME:-} == /?* ]] && home=$(realpath -e -- "$HOME") && [[ $home != / && -d $home ]]; then :; else home=; fi
rt_real=$(realpath -e -- "$rt") || exit 0
allowed_roots=(/tmp/ "$rt_real/")

# Adds the real path of directory $1 to allowed_roots. / and the home folder
# itself, or anything above it, are refused: those would open every private
# file again.
add_root() {
  local real
  real=$(realpath -e -- "$1") || return 1
  [[ -d $real && $real != / && $real != *$'\n'* ]] || return 1
  [[ -n $home && $home/ == "$real"/* ]] && return 1
  allowed_roots+=("$real/")
}

cache=
[[ -n $home ]] && cache=$home/.cache
[[ ${XDG_CACHE_HOME:-} == /?* ]] && cache=$XDG_CACHE_HOME
# Cache folders where players keep the artwork they report. A player that is
# not listed can have its folder added in folders_file.
player_caches=(media-art vlc rhythmbox lollypop quodlibet cantata strawberry
  clementine elisa amberol tauon audacious deadbeef gapless mpv spotify)
thumbs=
cache_real=
[[ -n $cache ]] && cache_real=$(realpath -e -- "$cache") && [[ -d $cache_real ]] || cache_real=
if [[ -n $cache_real ]]; then
  for app in "${player_caches[@]}"; do
    [[ -d $cache_real/$app ]] && add_root "$cache_real/$app"
  done
  # The thumbnail cache stays excluded even if the cache folder itself is
  # listed in folders_file. It may be a symlink; -m resolves it even when it
  # does not exist yet, so the exclusion below always has a real path.
  thumbs=$(realpath -m -- "$cache_real/thumbnails") && thumbs+=/ || thumbs=
fi
[[ -n $home ]] && add_root "$home/Music"
folders_file=${home:+$home/.config/oriolus.audio-visualizer/artwork-folders}

# Adds the folders the user listed in folders_file, one absolute path or ~/path
# per line; blank lines and lines starting with # are ignored. The file is
# trusted only when it and its folder belong to this user, are not symlinks
# and cannot be written by anyone else, so another account cannot widen what
# the widget reads. Each folder must exist and goes through add_root, which
# uses its real path and refuses / and the home folder or anything above it.
# At most 64 folders are read.
load_user_roots() {
  local cfg_dir line count=0
  [[ -n $folders_file ]] || return 0
  cfg_dir=${folders_file%/*}
  [[ -d $cfg_dir && ! -L $cfg_dir && -O $cfg_dir ]] || return 0
  [[ -f $folders_file && ! -L $folders_file && -O $folders_file ]] || return 0
  (((8#$(stat -c %a -- "$cfg_dir") & 8#022) == 0)) || return 0
  (((8#$(stat -c %a -- "$folders_file") & 8#022) == 0)) || return 0
  while IFS= read -r line && ((count < 64)); do
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    [[ -z $line || $line == \#* ]] && continue
    [[ $line == '~/'* ]] && line=$home/${line#'~/'}
    [[ $line == /* ]] || continue
    add_root "$line" || continue
    ((count++))
  done < <(head -c 65536 -- "$folders_file")
}

# Devices of /tmp and the runtime directory. A file allowed by either root must
# be on the same filesystem as it, so nothing mounted inside them is read: the
# runtime directory holds the flatpak document portal (doc/), which exposes
# every file handed to a sandboxed app, and GVFS mounts (gvfs/) of phones and
# network shares.
tmp_dev=$(stat -c %d -- /tmp) || exit 0
rt_dev=$(stat -c %d -- "$rt_real") || exit 0

# True when the canonical path $1 lies inside one of allowed_roots. $2, when
# given, is what to check ownership and device on (the opened descriptor).
# When the matching root, or any folder between it and the file, can be
# written by group or others, as /tmp can, the file must also be ours, so
# another account cannot choose what is shown.
file_allowed() {
  local p=$1 target=${2:-$1} r dev d
  [[ $p == /* && $p != *$'\n'* ]] || return 1
  [[ -n $thumbs && $p == "$thumbs"* ]] && return 1
  for r in "${allowed_roots[@]}"; do
    [[ $p == "$r"* ]] || continue
    if [[ $r == /tmp/ || $r == "$rt_real/" ]]; then
      dev=$(stat -L -c %d -- "$target") || return 1
      [[ $r == /tmp/ && $dev == "$tmp_dev" || $r == "$rt_real/" && $dev == "$rt_dev" ]] || return 1
    fi
    d=${p%/*}
    while :; do
      if (((8#$(stat -c %a -- "${d:-/}") & 8#022) != 0)); then
        [[ -O $target ]] || return 1
        break
      fi
      [[ $d/ == "$r" || $d != /* ]] && break
      d=${d%/*}
    done
    return 0
  done
  return 1
}

# Print the big-endian uint32 at byte offset $2 of file $1.
read_be32() {
  local hex
  hex=$(LC_ALL=C od -An -N 4 -j "$2" -t x1 -- "$1" | LC_ALL=C tr -d '[:space:]') || return 1
  [[ $hex =~ ^[0-9a-f]{8}$ ]] || return 1
  printf '%d\n' "$((16#$hex))"
}

# Rewrite $tmp as a PNG that contains only the chunks needed to draw it, and set
# w and h from its IHDR. zTXt, iTXt, iCCP and every other ancillary chunk are
# skipped, not inflated. Pixel dimensions are the IHDR fields, capped by
# max_side. More than 4096 chunks is rejected: a real image stays well under
# that even when its pixel data is split into small IDAT pieces.
sanitize_png() {
  local out sig typ
  out=$(mktemp -p "$dir" png.XXXXXXXX) || return 1
  png_out=$out
  if ! LC_ALL=C gawk -b -v max_side="$max_side" -v max_bytes="$max_bytes" -v dst="$out" -f - -- "$tmp" <<'AWK'
@load "readfile"
function byte(p) { return ord[substr(data, p, 1)] }
function be32(p) {
  return byte(p) * 16777216 + byte(p + 1) * 65536 + byte(p + 2) * 256 + byte(p + 3)
}
function letters(t,    i, c) {
  if (length(t) != 4) return 0
  for (i = 1; i <= 4; i++) {
    c = ord[substr(t, i, 1)]
    if (!((c >= 65 && c <= 90) || (c >= 97 && c <= 122))) return 0
  }
  return 1
}
function depth_ok(color, depth) {
  if (color == 0) return (depth == 1 || depth == 2 || depth == 4 || depth == 8 || depth == 16)
  if (color == 2) return (depth == 8 || depth == 16)
  if (color == 3) return (depth == 1 || depth == 2 || depth == 4 || depth == 8)
  if (color == 4 || color == 6) return (depth == 8 || depth == 16)
  return 0
}
function ancillary(t) { return and(ord[substr(t, 1, 1)], 32) }
BEGIN {
  for (i = 0; i < 256; i++) ord[sprintf("%c", i)] = i
  infile = ARGV[1]
  ARGV[1] = ""
  data = readfile(infile)
  n = length(data)
  limit = max_side + 0
  if (infile == "" || n == 0 || n > max_bytes + 0 || limit < 1) exit 1
  sig = sprintf("%c%c%c%c%c%c%c%c", 137, 80, 78, 71, 13, 10, 26, 10)
  if (substr(data, 1, 8) != sig) exit 1
  printf("%s", sig) > dst
  seen_ihdr = seen_plte = seen_idat = seen_iend = 0
  seen_trns = seen_gama = seen_chrm = seen_srgb = 0
  idat_bytes = plte_n = png_color = chunks = 0
  pos = 9
  while (pos <= n) {
    if (seen_iend) exit 1
    chunks++
    if (chunks > 4096) exit 1
    if (n - pos + 1 < 12) exit 1
    len = be32(pos)
    if (len < 0 || len > n - pos + 1 - 12) exit 1
    typ = substr(data, pos + 4, 4)
    if (!letters(typ)) exit 1
    if (pos == 9 && typ != "IHDR") exit 1
    keep = 0
    was_idat = seen_idat
    if (typ == "IHDR") {
      if (pos != 9 || seen_ihdr || len != 13) exit 1
      w = be32(pos + 8)
      h = be32(pos + 12)
      depth = byte(pos + 16)
      png_color = byte(pos + 17)
      comp = byte(pos + 18)
      filt = byte(pos + 19)
      inter = byte(pos + 20)
      if (w < 1 || h < 1 || w > limit || h > limit) exit 1
      if (comp != 0 || filt != 0 || (inter != 0 && inter != 1)) exit 1
      if (!depth_ok(png_color, depth)) exit 1
      seen_ihdr = 1
      keep = 1
    } else if (typ == "PLTE") {
      if (!seen_ihdr || seen_plte || seen_idat) exit 1
      if (len < 3 || len > 768 || len % 3 != 0) exit 1
      if (png_color != 2 && png_color != 3 && png_color != 6) exit 1
      plte_n = int(len / 3)
      seen_plte = 1
      keep = 1
    } else if (typ == "IDAT") {
      if (!seen_ihdr || seen_iend) exit 1
      if (png_color == 3 && !seen_plte) exit 1
      idat_bytes += len
      seen_idat = 1
      keep = 1
    } else if (typ == "IEND") {
      if (!seen_ihdr || !seen_idat || seen_iend || len != 0 || idat_bytes <= 0) exit 1
      if (png_color == 3 && !seen_plte) exit 1
      seen_iend = 1
      keep = 1
    } else if (typ == "tRNS") {
      if (!seen_ihdr || seen_idat || seen_trns) exit 1
      if (png_color == 0) { if (len != 2) exit 1 }
      else if (png_color == 2) { if (len != 6) exit 1 }
      else if (png_color == 3) { if (!seen_plte || len < 1 || len > plte_n) exit 1 }
      else exit 1
      seen_trns = 1
      keep = 1
    } else if (typ == "gAMA") {
      if (!seen_ihdr || seen_plte || seen_idat || seen_gama || len != 4) exit 1
      seen_gama = 1
      keep = 1
    } else if (typ == "cHRM") {
      if (!seen_ihdr || seen_plte || seen_idat || seen_chrm || len != 32) exit 1
      seen_chrm = 1
      keep = 1
    } else if (typ == "sRGB") {
      if (!seen_ihdr || seen_plte || seen_idat || seen_srgb || len != 1) exit 1
      if (byte(pos + 8) > 3) exit 1
      seen_srgb = 1
      keep = 1
    } else if (!ancillary(typ)) {
      exit 1
    }
    if (keep && was_idat && typ != "IDAT" && typ != "IEND") exit 1
    if (keep) printf("%s", substr(data, pos, 12 + len)) > dst
    pos += 12 + len
  }
  if (!seen_iend || pos != n + 1) exit 1
  if (close(dst) != 0) exit 1
  exit 0
}
AWK
  then
    rm -f -- "$png_out"
    png_out=
    return 1
  fi
  sig=$(LC_ALL=C od -An -N 8 -t x1 -- "$out" | LC_ALL=C tr -d '[:space:]') || { rm -f -- "$png_out"; png_out=; return 1; }
  typ=$(LC_ALL=C od -An -N 4 -j 12 -t x1 -- "$out" | LC_ALL=C tr -d '[:space:]') || { rm -f -- "$png_out"; png_out=; return 1; }
  [[ $sig == 89504e470d0a1a0a && $typ == 49484452 ]] || { rm -f -- "$png_out"; png_out=; return 1; }
  w=$(read_be32 "$out" 16) || { rm -f -- "$png_out"; png_out=; return 1; }
  h=$(read_be32 "$out" 20) || { rm -f -- "$png_out"; png_out=; return 1; }
  mv -f -- "$out" "$tmp" || { rm -f -- "$png_out"; png_out=; return 1; }
  png_out=
}

# Print "width height" from the frame header of the JPEG $1. The segments are
# walked from the start up to the first scan; there must be exactly one frame
# header, and it must be baseline, extended or progressive Huffman, the kinds
# artwork uses. Lossless, arithmetic-coded and hierarchical frames are
# refused: hierarchical images declare their full size in a separate header,
# so the frame size would understate what the decoder allocates. More than 64
# FF DA byte pairs anywhere in the file is refused too: every start of scan
# carries that pair, and a progressive file with thousands of scans takes the
# decoder minutes. Real images use about ten.
jpeg_size() {
  LC_ALL=C gawk -b -f - -- "$1" <<'AWK'
@load "readfile"
function byte(p) { return ord[substr(data, p, 1)] }
BEGIN {
  for (i = 0; i < 256; i++) ord[sprintf("%c", i)] = i
  infile = ARGV[1]
  ARGV[1] = ""
  data = readfile(infile)
  n = length(data)
  if (n < 4 || byte(1) != 255 || byte(2) != 216) exit 1
  if (split(data, scans, "\377\332") - 1 > 64) exit 1
  delete scans
  pos = 3
  sof = 0
  while (pos <= n) {
    if (byte(pos) != 255) exit 1
    while (pos <= n && byte(pos) == 255) pos++
    if (pos > n) exit 1
    m = byte(pos)
    pos++
    # A second start of image, or the end of image before any scan.
    if (m == 216 || m == 217 || m == 0) exit 1
    # Markers without a length: TEM and the restart markers.
    if (m == 1 || (m >= 208 && m <= 215)) continue
    if (pos + 1 > n) exit 1
    len = byte(pos) * 256 + byte(pos + 1)
    if (len < 2 || pos + len - 1 > n) exit 1
    if (m == 192 || m == 193 || m == 194) {
      if (sof || len < 8) exit 1
      h = byte(pos + 3) * 256 + byte(pos + 4)
      w = byte(pos + 5) * 256 + byte(pos + 6)
      sof = 1
    } else if ((m >= 195 && m <= 207 && m != 196 && m != 204) || m == 222 || m == 223) {
      # Other frame kinds, JPG extensions, DHP and EXP.
      exit 1
    } else if (m == 218) {
      if (!sof) exit 1
      print w, h
      exit 0
    }
    pos += len
  }
  exit 1
}
AWK
}

url=$(head -c 6000000)
tmp=$(mktemp -p "$dir" fetch.XXXXXXXX) || exit 0
png_out=
cleanup() {
  rm -f -- "$tmp"
  if [[ -n $png_out ]]; then rm -f -- "$png_out"; fi
}
trap cleanup EXIT
trap 'exit 1' TERM INT HUP

case $url in
  https://*)
    # Plain host names only (no credentials, no IPv6 literals). The host is
    # resolved once, must be a public address, and curl is pinned to it, so a
    # player cannot point the fetch at the local machine or network.
    # The whole URL must be printable ASCII without spaces, quotes or
    # backslashes: it is handed to curl inside a quoted config line, and with
    # those excluded curl reads it literally and nothing can end the line.
    ((${#url} <= 8192)) || exit 0
    [[ $url != *[![:graph:]]* && $url != *[\"\\]* ]] || exit 0
    [[ $url =~ ^https://([A-Za-z0-9.-]+)(:([0-9]{1,5}))?([/?#].*)?$ ]] || exit 0
    host=${BASH_REMATCH[1]} port=${BASH_REMATCH[3]:-443}
    ip=$(getent ahostsv4 "$host" | head -n 1 | cut -d ' ' -f 1)
    [[ -n $ip ]] || ip=$(getent ahostsv6 "$host" | head -n 1 | cut -d ' ' -f 1)
    [[ -n $ip ]] && ! non_public "$ip" || exit 0
    [[ $ip == *:* ]] && pinned="[$ip]" || pinned=$ip
    # --disable must come first: it keeps ~/.curlrc from changing these limits.
    # --globoff stops [] and {} in the URL from expanding into many requests.
    # Redirects are not followed, since their targets would not be checked.
    # head enforces the byte cap while data arrives, whatever the server
    # declares; on overflow curl's pipe closes and the size check below rejects.
    # The URL goes in through a config file on stdin (--config -), never as an
    # argument, so it is not visible in /proc/<pid>/cmdline or ps output. Only
    # the host name, which is not secret, is on the command line.
    printf 'url = "%s"\n' "$url" |
      curl --disable --config - --globoff --silent --fail --max-redirs 0 \
        --proto '=https' --resolve "$host:$port:$pinned" \
        --connect-timeout 5 --max-time 10 --max-filesize "$max_bytes" |
      head -c "$((max_bytes + 1))" >"$tmp" || exit 0
    ;;
  file://*)
    # Percent-decode only; any backslash is rejected first so printf cannot
    # interpret it as an escape. The canonical path (symlinks resolved) must
    # be a regular file inside an allowed directory. The file is then opened
    # once and the check repeated on what was actually opened, so swapping a
    # path component for a symlink after the first check gains nothing.
    path=${url#file://}
    [[ $path == /* && $path != *\\* ]] || exit 0
    path=$(printf '%b' "${path//%/\\x}")
    path=$(realpath -e -- "$path") || exit 0
    load_user_roots
    [[ -f $path ]] && file_allowed "$path" || exit 0
    exec 4<"$path" || exit 0
    opened=$(readlink -- /proc/self/fd/4) || exit 0
    [[ -f /proc/self/fd/4 ]] && file_allowed "$opened" /proc/self/fd/4 || exit 0
    head -c "$((max_bytes + 1))" <&4 >"$tmp" || exit 0
    exec 4<&-
    ;;
  data:image/*\;base64,*)
    printf '%s' "${url#*,}" | base64 -d 2>/dev/null | head -c "$((max_bytes + 1))" >"$tmp"
    ;;
  *)
    exit 0
    ;;
esac

size=$(stat -c %s -- "$tmp") || exit 0
((size > 0 && size <= max_bytes)) || exit 0

info=$(file -b -- "$tmp")
case $info in
  "JPEG image data"*) ext=jpg ;;
  "PNG image data"*) ext=png ;;
  "RIFF (little-endian) data, WebP image"* | "RIFF (little-endian) data, Web/P image"*) ext=webp ;;
  *) exit 0 ;;
esac

# PNG dimensions are the IHDR fields, read while the file is rewritten. JPEG
# dimensions come from its frame header (see jpeg_size), since `file` prints
# no size for some JPEG kinds and the pattern below would then match the
# density field instead. `file` reports WebP size as "W x H" or "WxH".
if [[ $ext == png ]]; then
  sanitize_png || exit 0
elif [[ $ext == jpg ]]; then
  read -r w h < <(jpeg_size "$tmp") || exit 0
else
  re='([0-9]+) ?x ?([0-9]+)'
  w=0 h=0 rest=$info
  while [[ $rest =~ $re ]]; do
    w=${BASH_REMATCH[1]} h=${BASH_REMATCH[2]}
    rest=${rest#*"${BASH_REMATCH[0]}"}
  done
fi
((${#w} <= 5 && ${#h} <= 5)) || exit 0
((10#$w > 0 && 10#$h > 0 && 10#$w <= max_side && 10#$h <= max_side)) || exit 0

# Some players (Chromium) report a new file:///tmp URL for the same image every
# few seconds. When this instance already holds an identical copy, that copy is
# reused, so the card keeps its path and no duplicate is written. Only this
# instance's own regular files are compared, never symlinks, newest first. The
# reused copy's time is refreshed so the sweep below keeps it.
final=
own=("$dir"/art-"$tag"-*."$ext")
for ((i = ${#own[@]} - 1; i >= 0; i--)); do
  old=${own[i]}
  [[ -f $old && ! -L $old && -O $old ]] || continue
  if cmp -s -- "$tmp" "$old"; then
    final=$old
    break
  fi
done
if [[ -n $final ]]; then
  touch -c -- "$final" || exit 0
  cleanup
else
  final="$dir/art-$tag-$(date +%s%N).$ext"
  mv -f -- "$tmp" "$final" || exit 0
fi
trap - EXIT

# Keep this instance's 10 newest copies (the widget remembers the same 10), and
# drop copies left behind by instances that no longer exist, plus temporary
# files left by helpers that were killed. Names sort by time. The copy printed
# below is never removed. find does not follow symlinks, and only this user's
# regular files directly in the directory are deleted.
own=("$dir"/art-"$tag"-*)
for ((i = 0; i < ${#own[@]} - 10; i++)); do
  [[ ${own[i]} == "$final" ]] && continue
  rm -f -- "${own[i]}"
done
find "$dir" -maxdepth 1 -type f -user "$UID" -mmin +60 \
  \( \( -name 'art-*' ! -name "art-$tag-*" \) -o -name 'fetch.*' -o -name 'png.*' \) \
  -delete 2>/dev/null

printf '%s\n' "$final" >&3
