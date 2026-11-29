# Sourced by fetch.sh and fetch-models.sh: the one download-verification scheme (sha256).
# Downloaded files are untrusted data: this only fetches and checks them, nothing is executed.

sha256_of() { shasum -a 256 "$1" | cut -d' ' -f1; }

# fetch_file <url> <dest> <sha256>: idempotent; a file with a wrong checksum is refetched once,
# a download with a wrong checksum is deleted and aborts the script.
fetch_file() {
  local url="$1" dest="$2" sha="$3"
  mkdir -p "$(dirname "$dest")"
  if [[ -s "$dest" ]]; then
    if [[ "$(sha256_of "$dest")" == "$sha" ]]; then echo "ok   $dest"; return 0; fi
    echo "bad checksum, refetching $dest"; rm -f "$dest"
  fi
  echo "get  $url"
  curl -fL --retry 3 --retry-delay 2 -o "$dest.part" "$url"
  if [[ "$(sha256_of "$dest.part")" != "$sha" ]]; then
    echo "sha256 mismatch for $dest (expected $sha)" >&2; rm -f "$dest.part"; exit 1
  fi
  mv "$dest.part" "$dest"
}
