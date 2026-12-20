#!/bin/sh
# Prints the flags that give "flutter build" the version of the latest tag:
# v0.8.48 → --build-name=0.8.48 --build-number=848. Without them a build is
# pubspec.yaml's 0.1.0+1. Prints nothing when there is no such tag.
git -C "$(dirname "$0")" describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null |
  sed -nE 's/^v([0-9]+)\.([0-9]+)\.([0-9]+)$/\1 \2 \3/p' |
  while read -r major minor patch; do
    echo "--build-name=$major.$minor.$patch --build-number=$((major * 10000 + minor * 100 + patch))"
  done
