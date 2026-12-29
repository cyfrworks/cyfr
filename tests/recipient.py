# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

"""To whom a secret is sealed, as a home's teller does it, for a suite that
stands in for a home: whether the Locus said that a key is its runner's or its
backends service's own, and a value sealed to that key. And what else a home's
Locus signs for: which VM a program is in.

A value is sealed by HPKE's base mode (RFC 9180) with DHKEM(P-256,
HKDF-SHA256), HKDF-SHA256 and AES-256-GCM; what is said of a key is signed with
Ed25519 (RFC 8032). The standard library has neither, and the suites take no
third-party package: both are written out here, slow and in no way secret from
who times them, and each suite holds them to `contracts/vectors` with its own
AES (`check`).
"""

import base64
import hashlib
import hmac
import json
import secrets

RUNNER, SESSION = "cyfr-teller/v1/runner", "cyfr-teller/v1/session"


def b64url(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def unb64url(text):
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


# ————— what is signed, and what a value is bound to —————

ATTEMPT = ["athanor_id", "execution_id", "attempt"]


def runner_statement(public_key, call):
    """What the Locus signs for the key of the runner that makes `call`."""
    named = [call[name] for name in [*ATTEMPT, "generation", "service", "boot", "runner"]]
    return _lines("cyfr-locus/v1/recipient/runner", public_key, *named)


def runner_context(call):
    """What the value that answers `call` is bound to."""
    names = [*ATTEMPT, "fence", "generation", "service", "boot", "runner", "member", "ts", "nonce"]
    return _lines("cyfr-locus/v1/runtime/disclosed", *[call[name] for name in names])


def session_statement(public_key, service, boot):
    """What the Locus `service` signs for the key of its backends service's start `boot`."""
    return _lines("cyfr-locus/v1/recipient/session", public_key, service, boot)


def session_context(home, owner, service, boot):
    """What the environment of `owner` (athanor, server, generation, epoch) of `home` is bound to there."""
    named = [owner[name] for name in ["athanor", "server", "generation", "epoch"]]
    return _lines("cyfr-locus/v1/backends/environment", home, *named, service, boot)


def vm_statement(home, athanor, vm, service, boot, generation, nonce):
    """What the Locus `service` signs of the VM that `athanor` of `home` has, as an answer's `vm` says it, for its
    backends service's start `boot`, that opening of the home and what it drew for this one question."""
    return _lines("cyfr-locus/v1/backends/vm", home, athanor, vm["disk_incarnation"], vm["checkpoint_seq"], vm["vm_id"],
                  service, boot, generation, nonce)


def _lines(*fields):
    return "\n".join(str(field) for field in fields)


# ————— P-256 —————

_P = 2**256 - 2**224 + 2**192 + 2**96 - 1
_N = 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551
_B = 0x5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B
_G = (0x6B17D1F2E12C4247F8BCE6E563A440F277037D812DEB33A0F4A13945D898C296,
      0x4FE342E2FE1A7F9B8EE7EB4A7C0F9E162BCE33576B315ECECBB6406837BF51F5)


def _add(one, other):
    if one is None or other is None:
        return one or other
    (x1, y1), (x2, y2) = one, other
    if x1 == x2 and (y1 + y2) % _P == 0:
        return None
    if one == other:
        slope = (3 * x1 * x1 - 3) * pow(2 * y1, -1, _P)
    else:
        slope = (y2 - y1) * pow(x2 - x1, -1, _P)
    x = (slope * slope - x1 - x2) % _P
    return x, (slope * (x1 - x) - y1) % _P


def _times(scalar, point):
    out = None
    while scalar:
        if scalar & 1:
            out = _add(out, point)
        point, scalar = _add(point, point), scalar >> 1
    return out


def _point(data):
    """The uncompressed point `data` spells, which is on the curve."""
    x, y = int.from_bytes(data[1:33], "big"), int.from_bytes(data[33:], "big")
    if len(data) != 65 or data[0] != 4 or max(x, y) >= _P or (y * y - x**3 + 3 * x - _B) % _P:
        raise ValueError("no point of P-256")
    return x, y


def _spelled(point):
    return b"\x04" + point[0].to_bytes(32, "big") + point[1].to_bytes(32, "big")


# ————— HPKE —————

_KEM = b"KEM\x00\x10"
_SUITE = b"HPKE\x00\x10\x00\x01\x00\x02"


def _extract(suite, salt, label, ikm):
    return hmac.digest(salt or bytes(32), b"HPKE-v1" + suite + label + ikm, "sha256")


def _expand(suite, key, label, info, length):
    # One block: nothing here is longer than its 32 bytes.
    return hmac.digest(key, length.to_bytes(2, "big") + b"HPKE-v1" + suite + label + info + b"\x01", "sha256")[:length]


def _private(ikm):
    key = _extract(_KEM, b"", b"dkp_prk", ikm)
    drawn = (int.from_bytes(_expand(_KEM, key, b"candidate", bytes([at]), 32), "big") for at in range(256))
    return next(scalar for scalar in drawn if 0 < scalar < _N)


def seal(encrypt, public_key, info, context, plaintext, ikm=None):
    """`plaintext`, sealed to `public_key` as `info` and bound to `context`: `{enc, ciphertext}`. `encrypt` is the
    suite's AES-256-GCM, (key, iv, plaintext, aad) to (ciphertext, tag); `ikm` what a vector draws its own key of."""
    to = unb64url(public_key)
    private = _private(ikm or secrets.token_bytes(32))
    enc = _spelled(_times(private, _G))
    shared = _times(private, _point(to))[0].to_bytes(32, "big")
    shared = _expand(_KEM, _extract(_KEM, b"", b"eae_prk", shared), b"shared_secret", enc + to, 32)
    schedule = b"\x00" + _extract(_SUITE, b"", b"psk_id_hash", b"") + _extract(_SUITE, b"", b"info_hash", info.encode())
    secret = _extract(_SUITE, shared, b"secret", b"")
    key, iv = _expand(_SUITE, secret, b"key", schedule, 32), _expand(_SUITE, secret, b"base_nonce", schedule, 12)
    ciphertext, tag = encrypt(key, iv, plaintext, context.encode())
    return {"ciphertext": b64url(ciphertext + tag), "enc": b64url(enc)}


# ————— Ed25519 —————

_Q = 2**255 - 19
_L = 2**252 + 27742317777372353535851937790883648493
_D = -121665 * pow(121666, -1, _Q) % _Q


def _sum(one, other):
    (x1, y1), (x2, y2) = one, other
    cross = _D * x1 * x2 * y1 * y2
    return ((x1 * y2 + x2 * y1) * pow(1 + cross, -1, _Q) % _Q,
            (y1 * y2 + x1 * x2) * pow(1 - cross, -1, _Q) % _Q)


def _multiple(scalar, point):
    out = (0, 1)
    while scalar:
        if scalar & 1:
            out = _sum(out, point)
        point, scalar = _sum(point, point), scalar >> 1
    return out


def _decoded(data):
    """The point `data` spells."""
    number = int.from_bytes(data, "little")
    y, odd = number & ((1 << 255) - 1), number >> 255
    square = (y * y - 1) * pow(_D * y * y + 1, -1, _Q) % _Q
    x = pow(square, (_Q + 3) // 8, _Q)
    if (x * x - square) % _Q:
        x = x * pow(2, (_Q - 1) // 4, _Q) % _Q
    if len(data) != 32 or y >= _Q or (x * x - square) % _Q or (x == 0 and odd):
        raise ValueError("no point of Ed25519")
    return (x if x & 1 == odd else _Q - x), y


_BASE = _decoded((4 * pow(5, -1, _Q) % _Q).to_bytes(32, "little"))


def is_signed(public, statement, signature, service=None):
    """Whether a Locus that `public`, the text of its public file, names signed `statement`: the one called `service`,
    where that is said."""
    signed = unb64url(signature)
    if len(signed) != 64:
        return False
    first, scalar = signed[:32], int.from_bytes(signed[32:], "little")
    for name, locus in json.loads(public)["loci"].items():
        key = unb64url(locus["tls_key"])
        drawn = int.from_bytes(hashlib.sha512(first + key + statement.encode()).digest(), "little") % _L
        try:
            theirs = _sum(_decoded(first), _multiple(drawn, _decoded(key)))
        except ValueError:
            continue
        if service in (None, name) and scalar < _L and _multiple(scalar, _BASE) == theirs:
            return True
    return False


# ————— the vectors —————


def check(encrypt, public, statement, vouched, info, context, sealed):
    """What of a case of the vectors is not as this has it, by name: `vouched` is a key and what is signed for it,
    `sealed` a value, and how it was sealed to that key."""
    key, signature = vouched["public_key"], vouched["signature"]
    ours = seal(encrypt, key, info, context, sealed["plaintext"].encode(), bytes.fromhex(sealed["ikm_hex"]))
    held = {
        "statement": statement == vouched["statement"],
        "signature": is_signed(public, statement, signature),
        "another statement's signature": not is_signed(public, statement + "x", signature),
        "another Locus's signature": not is_signed(public, statement, signature, "loc_another"),
        "context": context == sealed["context"],
        "sealed": ours == {name: sealed[name] for name in ["ciphertext", "enc"]},
    }
    return [name for name, holds in held.items() if not holds]
