#!/bin/bash
# Trim every running container's disk so the thin pool gets the freed space back (runs after the weekly fstrim).
for c in $(pct list | awk 'NR>1 && $2=="running" {print $1}'); do
  pct fstrim "$c" 2>&1 | sed "s/^/ct$c: /"
done
