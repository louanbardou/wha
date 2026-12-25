#!/bin/sh
# Official Opus release from Xiph.Org, checksum verified. Run once before building the firmware.
set -e
cd "$(dirname "$0")/.."
mkdir -p third_party && cd third_party
curl -sSfLO https://downloads.xiph.org/releases/opus/opus-1.5.2.tar.gz
echo "65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1  opus-1.5.2.tar.gz" | shasum -a 256 -c -
tar -xzf opus-1.5.2.tar.gz
echo "Opus ready in third_party/opus-1.5.2"
