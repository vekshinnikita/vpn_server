#!/usr/bin/env python3

import argparse
import base64
import json
import os
from pathlib import Path
import re
import secrets
from string import Template
import subprocess
from uuid import uuid4


ROOT = Path(__file__).resolve().parent
LABEL = r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"


def x25519_keypair(wireguard=False):
    private_der = subprocess.check_output(
        ["openssl", "genpkey", "-algorithm", "X25519", "-outform", "DER"]
    )
    public_der = subprocess.check_output(
        ["openssl", "pkey", "-inform", "DER", "-pubout", "-outform", "DER"],
        input=private_der,
    )
    expected_private = bytes.fromhex("302e020100300506032b656e04220420")
    expected_public = bytes.fromhex("302a300506032b656e032100")
    keys = []
    for der, prefix in ((private_der, expected_private), (public_der, expected_public)):
        if not der.startswith(prefix) or len(der) != len(prefix) + 32:
            raise ValueError("Unexpected X25519 key encoding from OpenSSL")
        key = der[len(prefix):]
        if wireguard:
            keys.append(base64.b64encode(key).decode())
        else:
            keys.append(base64.urlsafe_b64encode(key).decode().rstrip("="))
    return keys


def awg_parameters():
    random = secrets.SystemRandom()
    junk_min = random.randint(40, 80)
    padding_min = random.randint(8, 16)
    rekey_min = random.randint(105, 120)
    rekey_max = rekey_min + random.randint(10, 25)
    reject_min = rekey_max + random.randint(30, 50)
    return {
        "jc": random.randint(3, 6),
        "jmin": junk_min,
        "jmax": junk_min + random.randint(50, 150),
        "s1": random.randint(25, 90),
        "s2": random.randint(20, 80),
        "s3": random.randint(12, 40),
        "s4": random.randint(12, 25),
        "h1": str(random.randint(5, 536870911)),
        "h2": str(random.randint(536870912, 1073741823)),
        "h3": str(random.randint(1073741824, 1610612735)),
        "h4": str(random.randint(1610612736, 2147483647)),
        "i1": f"<r {random.randint(32, 128)}>",
        "contentPaddingAddition": f"{padding_min}-{padding_min + random.randint(8, 24)}",
        "rekeyAfterTime": f"{rekey_min}-{rekey_max}",
        "rejectAfterTime": f"{reject_min}-{reject_min + random.randint(30, 55)}",
    }


def render(source, domain):
    wireguard = source.stem == "amneziawg-3.1"
    private, public = x25519_keypair(wireguard)
    values = {
        "DOMAIN": domain,
        "PRIVATE_KEY": private,
        "PUBLIC_KEY": public,
        "SUB_ID": secrets.token_hex(16),
    }
    if wireguard:
        client_private, client_public = x25519_keypair(wireguard=True)
        values.update(
            HEADER_KEY=base64.b64encode(secrets.token_bytes(32)).decode(),
            AWG_CLIENT_PRIVATE_KEY=client_private,
            AWG_CLIENT_PUBLIC_KEY=client_public,
            AWG_PRESHARED_KEY=base64.b64encode(secrets.token_bytes(32)).decode(),
        )
    else:
        values.update(
            CLIENT_ID=str(uuid4()),
            SHORT_ID=secrets.token_hex(8),
            PATH_ID=secrets.token_hex(8),
        )

    inbound = json.loads(Template(source.read_text()).substitute(values))
    if wireguard:
        settings = json.loads(inbound["settings"])
        settings["server"].update(awg_parameters())
        inbound["settings"] = json.dumps(settings, indent=2)
    return json.dumps(inbound, indent=2) + "\n"


def main():
    parser = argparse.ArgumentParser(description="Generate five JSON inbounds for 3x-ui v3.12.0.")
    parser.add_argument("domain", help="The same public DNS name as DOMAIN in compose.yaml")
    parser.add_argument("--output", type=Path, default=ROOT / "generated")
    args = parser.parse_args()
    if len(args.domain) > 246 or not re.fullmatch(rf"{LABEL}(?:\.{LABEL})+", args.domain):
        parser.error("domain must be a lowercase DNS name, without a port or path")

    if args.output.exists():
        parser.error(f"{args.output} already exists and contains credentials. Choose another output directory.")

    sources = sorted((ROOT / "templates").glob("*.json"))
    try:
        profiles = {source.name: render(source, args.domain) for source in sources}
        os.umask(0o077)
        args.output.mkdir(mode=0o700)
        for name, payload in profiles.items():
            with (args.output / name).open("x") as output:
                output.write(payload)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"{error}\n")
    print(f"Generated {len(profiles)} inbounds in {args.output}")


if __name__ == "__main__":
    main()
