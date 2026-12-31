#!/usr/bin/env python3
"""Plays a phone with a passkey. The browser would normally ask the phone.

Usage: passkey.py create|use <file that keeps the passkey> <address of the page>

It reads what the login page asks for from standard input, as JSON, and prints the
answer. https://www.w3.org/TR/webauthn-3/
"""

import base64
import hashlib
import json
import secrets
import sys

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec

# The person was there, and proved with a finger or a code that it is them
PRESENT_AND_VERIFIED = 0x01 | 0x04
HAS_NEW_KEY = 0x40


def encode(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def cbor(value):
    """Packs the few kinds of values that a passkey needs. https://cbor.io/spec.html"""
    if isinstance(value, dict):
        return head(5, len(value)) + b"".join(cbor(k) + cbor(v) for k, v in value.items())
    if isinstance(value, str):
        return head(3, len(value)) + value.encode()
    if isinstance(value, bytes):
        return head(2, len(value)) + value
    return head(0, value) if value >= 0 else head(1, -1 - value)


def head(kind, number):
    if number < 24:
        return bytes([kind << 5 | number])
    return bytes([kind << 5 | 24, number])


def main():
    action, path, page = sys.argv[1:]
    asked = json.load(sys.stdin)
    client_data = json.dumps(
        {
            "type": f"webauthn.{'create' if action == 'create' else 'get'}",
            "challenge": asked["challenge"],
            "origin": page,
        }
    ).encode()

    if action == "create":
        site, flags = asked["rp"]["id"], PRESENT_AND_VERIFIED | HAS_NEW_KEY
        key, name = ec.generate_private_key(ec.SECP256R1()), secrets.token_bytes(16)
        pem = key.private_bytes(
            serialization.Encoding.PEM,
            serialization.PrivateFormat.PKCS8,
            serialization.NoEncryption(),
        )
        with open(path, "w") as file:
            json.dump({"key": pem.decode(), "name": encode(name)}, file)
    else:
        site, flags = asked["rpId"], PRESENT_AND_VERIFIED
        with open(path) as file:
            saved = json.load(file)
        key = serialization.load_pem_private_key(saved["key"].encode(), None)

    proof = hashlib.sha256(site.encode()).digest() + bytes([flags]) + bytes(4)
    if action == "create":
        point = key.public_key().public_numbers()
        public_key = {1: 2, 3: -7, -1: 1, -2: point.x.to_bytes(32), -3: point.y.to_bytes(32)}
        proof += bytes(16) + len(name).to_bytes(2) + name + cbor(public_key)
        response = {"attestationObject": encode(cbor({"fmt": "none", "attStmt": {}, "authData": proof}))}
    else:
        signed = proof + hashlib.sha256(client_data).digest()
        response = {
            "authenticatorData": encode(proof),
            "signature": encode(key.sign(signed, ec.ECDSA(hashes.SHA256()))),
        }
    name = encode(name) if action == "create" else saved["name"]
    print(
        json.dumps(
            {
                "id": name,
                "rawId": name,
                "type": "public-key",
                "response": {"clientDataJSON": encode(client_data), **response},
            }
        )
    )


main()
