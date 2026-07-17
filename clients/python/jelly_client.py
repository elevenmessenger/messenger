# 🤖 Jelly API-consumer client. The server stores every content field as an
# ECIES blob sealed to the team's public key and serves only ciphertext over
# its JSON API — it cannot decrypt what it stores — so an API consumer does
# what the web client does: it holds the team private key (delivered
# out-of-band with its bearer token) and opens blobs locally. This module is
# the crypto core plus a thin urllib wrapper; the only dependency is the
# `cryptography` package.
#
# Wire format (pinned cross-language by test/interop/seal-vector.json):
#   base64url( ephPub(65, uncompressed P-256) || iv(12) || AES-256-GCM ct+tag )
#   key = HKDF-SHA256(ECDH x-coordinate, empty salt, info "jelly-seal", 32)

import base64
import json
import os
import urllib.parse
import urllib.request

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

SEAL_INFO = b"jelly-seal"  # must match crypto.go's sealInfo


def _b64url_decode(s):
    # Tolerate padded/standard alphabets the way crypto.go's b64urlDecode
    # does, so keys copied through padding-happy tools still work.
    if isinstance(s, bytes):
        s = s.decode("ascii")
    s = s.replace("-", "+").replace("_", "/")
    return base64.b64decode(s + "=" * (-len(s) % 4))


def _b64url(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode("ascii")


def _load_private_key(private_key):
    # Keys travel as base64url PKCS#8 DER (sign-in fragments, key files);
    # raw DER bytes are accepted too.
    der = bytes(private_key) if isinstance(private_key, (bytes, bytearray)) else _b64url_decode(private_key)
    return serialization.load_der_private_key(der, password=None)


def _ecies_key(shared_secret):
    # exchange() returns the shared point's X coordinate — the same bytes
    # Go's crypto/ecdh and WebCrypto's deriveBits produce — so every
    # implementation feeds identical IKM to HKDF.
    return HKDF(algorithm=hashes.SHA256(), length=32, salt=None, info=SEAL_INFO).derive(shared_secret)


def open_sealed(private_key, sealed_b64):
    """Open one sealed blob with the team private key; returns plaintext bytes."""
    buf = _b64url_decode(sealed_b64)
    if len(buf) < 65 + 12 + 16:
        raise ValueError("sealed blob too short")
    priv = _load_private_key(private_key)
    eph_pub = ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), buf[:65])
    key = _ecies_key(priv.exchange(ec.ECDH(), eph_pub))
    # AESGCM expects the 16-byte tag appended to the ciphertext — exactly the
    # wire format, so no splitting needed here.
    return AESGCM(key).decrypt(buf[65:77], buf[77:], None)


def open_sealed_json(private_key, sealed_b64):
    """Open a sealed blob and parse it as JSON — the shape every content column stores."""
    return json.loads(open_sealed(private_key, sealed_b64).decode("utf-8"))


def seal(public_key_b64, plaintext):
    """Seal bytes (or a str, UTF-8 encoded) to the team public key (raw
    65-byte point, base64url). Needed to POST comments and drafts, which must
    reach the server already opaque."""
    if isinstance(plaintext, str):
        plaintext = plaintext.encode("utf-8")
    pub = ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), _b64url_decode(public_key_b64))
    eph = ec.generate_private_key(ec.SECP256R1())
    key = _ecies_key(eph.exchange(ec.ECDH(), pub))
    iv = os.urandom(12)
    ct = AESGCM(key).encrypt(iv, bytes(plaintext), None)  # tag comes back appended
    eph_pub = eph.public_key().public_bytes(
        serialization.Encoding.X962, serialization.PublicFormat.UncompressedPoint
    )
    return _b64url(eph_pub + iv + ct)


def seal_json(public_key_b64, value):
    """Seal any JSON-serialisable value."""
    return seal(public_key_b64, json.dumps(value, ensure_ascii=False, separators=(",", ":")))


def _open_field(private_key, row, sealed_key, plain_key, field=None):
    # Decrypt failures become None — a consumer with the wrong key sees
    # structure, never garbage, matching the web client's behaviour.
    if not isinstance(row, dict):
        return
    sealed = row.get(sealed_key)
    if not sealed:
        return
    try:
        value = open_sealed_json(private_key, sealed)
    except Exception:
        row[plain_key] = None
        return
    if field is None:
        row[plain_key] = value
    elif isinstance(value, dict):
        row[plain_key] = value.get(field)
    else:
        row[plain_key] = None


def enrich_listing(private_key, conversation):
    """Decrypt a /api/conversations row's sealed fields into plain siblings."""
    _open_field(private_key, conversation, "subject_sealed", "subject", "subject")
    _open_field(private_key, conversation, "preview_sealed", "preview", "text")
    _open_field(private_key, conversation.get("contact"), "name_sealed", "name", "name")
    return conversation


def enrich_detail(private_key, data):
    """Decrypt a /api/conversations/<id> response's timeline in place:
    conversation subject, message/comment payloads under "body", contact names."""
    _open_field(private_key, data.get("conversation"), "subject_sealed", "subject", "subject")
    for message in data.get("messages") or []:
        _open_field(private_key, message, "sealed", "body")
    for comment in data.get("comments") or []:
        _open_field(private_key, comment, "sealed", "body")
    for contact in (data.get("contacts") or {}).values():
        _open_field(private_key, contact, "name_sealed", "name", "name")
    return data


class JellyClient:
    """Thin API wrapper: the bearer token authenticates, the team private key
    decrypts, and the key is never sent anywhere."""

    def __init__(self, base_url, token, team_private_key):
        self.base_url = base_url.rstrip("/")
        self.token = token
        self.private_key = team_private_key

    def _get(self, path):
        req = urllib.request.Request(
            self.base_url + path, headers={"Authorization": "Bearer " + self.token}
        )
        with urllib.request.urlopen(req) as resp:
            return json.load(resp)

    def boot(self):
        """Team identity (including the sealing public key), roster,
        mailboxes, labels. Nothing in it needs the private key."""
        return self._get("/api/boot")

    def conversations(self, view="inbox"):
        """List a view ("inbox", "all", "archived", "spam", "trash",
        "snoozed", "sent") with subject, preview and contact name decrypted."""
        data = self._get("/api/conversations?view=" + urllib.parse.quote(view))
        return [enrich_listing(self.private_key, c) for c in data.get("conversations", [])]

    def conversation(self, conversation_id):
        """One conversation with its timeline decrypted."""
        return enrich_detail(self.private_key, self._get(f"/api/conversations/{int(conversation_id)}"))


if __name__ == "__main__":
    # Tiny CLI so clients/test.sh can cross-check seals between languages:
    #   python3 jelly_client.py seal <pub>              stdin plaintext → stdout sealed
    #   python3 jelly_client.py open <privPkcs8> <sealed>   plaintext → stdout
    import sys

    if len(sys.argv) == 3 and sys.argv[1] == "seal":
        print(seal(sys.argv[2], sys.stdin.buffer.read()))
    elif len(sys.argv) == 4 and sys.argv[1] == "open":
        sys.stdout.buffer.write(open_sealed(sys.argv[2], sys.argv[3]))
    else:
        sys.exit("usage: jelly_client.py seal <pub> | open <privPkcs8> <sealed>")
