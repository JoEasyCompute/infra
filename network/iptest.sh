#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 ip_list.csv"
  exit 1
fi

INPUT_FILE="$1"

if [[ ! -f "$INPUT_FILE" ]]; then
  echo "Error: File '$INPUT_FILE' not found."
  exit 1
fi

echo "Non-responding IPs:"
echo "-------------------"

# Read CSV line by line (handles missing trailing newline)
# Assumes IP is in the first column
while IFS=, read -r ip _ || [[ -n "${ip:-}" ]]; do
  # Strip UTF-8 BOM, trailing CR, and leading/trailing whitespace
  ip="${ip#$'\xef\xbb\xbf'}"
  ip="${ip%$'\r'}"
  ip="${ip#"${ip%%[![:space:]]*}"}"
  ip="${ip%"${ip##*[![:space:]]}"}"

  # Skip empty lines, comments, and non-IP header rows
  [[ -z "$ip" ]] && continue
  [[ "$ip" =~ ^# ]] && continue
  if [[ "$ip" == *:* ]]; then
    [[ "$ip" =~ ^[0-9A-Fa-f:.]+(%[[:alnum:]_.-]+)?$ ]] || continue
    if command -v ping6 >/dev/null 2>&1; then
      if ! ping6 -c 1 -W 1 "$ip" &>/dev/null; then
        echo "$ip"
      fi
    else
      if ! ping -6 -c 1 -W 1 "$ip" &>/dev/null; then
        echo "$ip"
      fi
    fi
  else
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || continue
    # Ping with 1 probe, 1 second timeout
    if ! ping -c 1 -W 1 "$ip" &>/dev/null; then
      echo "$ip"
    fi
  fi
done < "$INPUT_FILE"
