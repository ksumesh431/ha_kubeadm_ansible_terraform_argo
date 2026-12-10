#!/usr/bin/env bash
#
# Install the AWS Session Manager plugin on an Azure Linux (rpm) controller.
#
# The amazon.aws.aws_ssm connection plugin needs this binary on the controller.
# Azure Linux has no cpio/bsdtar, so a userland RPM extraction is not practical;
# this installs the pinned package system-wide and needs sudo.
#
# Usage: scripts/install-session-manager-plugin.sh

set -euo pipefail

VERSION="1.2.896.0"
SHA256="89a4a07fcb92169bdd2f07c2531acd11b84857338172e7638964aaa08fd5f0e3"
URL="https://s3.amazonaws.com/session-manager-downloads/plugin/${VERSION}/linux_64bit/session-manager-plugin.rpm"

if command -v session-manager-plugin >/dev/null 2>&1; then
  echo "session-manager-plugin already installed: $(session-manager-plugin --version)"
  exit 0
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

echo "Downloading session-manager-plugin ${VERSION}"
curl -fsSL "$URL" -o "$tmp/session-manager-plugin.rpm"
echo "${SHA256}  $tmp/session-manager-plugin.rpm" | sha256sum -c -

if command -v dnf >/dev/null 2>&1; then
  sudo dnf install -y "$tmp/session-manager-plugin.rpm"
else
  sudo rpm -Uvh "$tmp/session-manager-plugin.rpm"
fi

session-manager-plugin --version
