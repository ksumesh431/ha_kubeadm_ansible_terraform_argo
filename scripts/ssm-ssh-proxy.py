#!/usr/bin/env python3
"""Strip the AWS CLI 'Starting session with SessionId' banner from a
`aws ssm start-session` stream, byte-exactly, until the SSH version line.

Used as the tail of the SSH ProxyCommand for the SSH-over-SSM transport.
"""
import os
import sys

buf = b""
while True:
    ch = os.read(0, 1)
    if not ch:
        sys.exit(1)
    buf += ch
    if ch == b"\n":
        if buf.startswith(b"SSH-"):
            os.write(1, buf)
            break
        buf = b""

while True:
    data = os.read(0, 65536)
    if not data:
        break
    os.write(1, data)
