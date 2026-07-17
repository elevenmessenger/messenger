# 🤖 Pins the Python client against the committed cross-language vector
# (test/interop/seal-vector.json, sealed by the server's crypto.go) and
# exercises the wrapper's decrypt-into-plain-fields enrichment. Run with
# `python3 clients/python/test_jelly_client.py`.
import json
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import jelly_client

VECTOR_PATH = os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "..", "..", "test", "interop", "seal-vector.json"
)
with open(VECTOR_PATH, encoding="utf-8") as f:
    VECTOR = json.load(f)


class SealVectorTest(unittest.TestCase):
    def test_opens_go_sealed_vector(self):
        plaintext = jelly_client.open_sealed(VECTOR["privPkcs8"], VECTOR["sealed"])
        self.assertEqual(plaintext, VECTOR["plaintext"].encode("utf-8"))
        self.assertEqual(
            jelly_client.open_sealed_json(VECTOR["privPkcs8"], VECTOR["sealed"]),
            json.loads(VECTOR["plaintext"]),
        )

    def test_fresh_seal_round_trips(self):
        sealed = jelly_client.seal(VECTOR["pub"], b"fresh from python")
        self.assertEqual(jelly_client.open_sealed(VECTOR["privPkcs8"], sealed), b"fresh from python")

    def test_seal_json_round_trips(self):
        value = {"text": "internal note — sealed client-side"}
        sealed = jelly_client.seal_json(VECTOR["pub"], value)
        self.assertEqual(jelly_client.open_sealed_json(VECTOR["privPkcs8"], sealed), value)

    def test_seal_is_non_deterministic(self):
        self.assertNotEqual(
            jelly_client.seal(VECTOR["pub"], b"same"),
            jelly_client.seal(VECTOR["pub"], b"same"),
            "fresh ephemeral key + IV every seal",
        )

    def test_wrong_key_fails(self):
        from cryptography.hazmat.primitives import serialization
        from cryptography.hazmat.primitives.asymmetric import ec

        other = ec.generate_private_key(ec.SECP256R1())
        der = other.private_bytes(
            serialization.Encoding.DER,
            serialization.PrivateFormat.PKCS8,
            serialization.NoEncryption(),
        )
        sealed = jelly_client.seal(VECTOR["pub"], b"secret")
        with self.assertRaises(Exception):
            jelly_client.open_sealed(der, sealed)

    def test_blob_layout(self):
        buf = jelly_client._b64url_decode(VECTOR["sealed"])
        self.assertEqual(buf[0], 0x04, "uncompressed EC point marker")
        self.assertGreater(len(buf), 65 + 12 + 16, "ephPub + iv + ct + tag")


class EnrichmentTest(unittest.TestCase):
    def test_listing_enrichment(self):
        conv = {
            "id": 7,
            "subject_sealed": jelly_client.seal_json(VECTOR["pub"], {"subject": "Hammer time"}),
            "preview_sealed": jelly_client.seal_json(VECTOR["pub"], {"text": "when do you open on Saturday"}),
            "contact": {
                "email": "maria@example.com",
                "name_sealed": jelly_client.seal_json(VECTOR["pub"], {"name": "Maria Garcia"}),
            },
        }
        jelly_client.enrich_listing(VECTOR["privPkcs8"], conv)
        self.assertEqual(conv["subject"], "Hammer time")
        self.assertEqual(conv["preview"], "when do you open on Saturday")
        self.assertEqual(conv["contact"]["name"], "Maria Garcia")

    def test_detail_enrichment_tolerates_bad_blobs(self):
        data = {
            "conversation": {
                "id": 7,
                "subject_sealed": jelly_client.seal_json(VECTOR["pub"], {"subject": "Hammer time"}),
            },
            "messages": [
                {"id": 1, "sealed": jelly_client.seal_json(VECTOR["pub"], {"text": "plain body", "html": "<p>hi</p>"})}
            ],
            "comments": [{"id": 2, "sealed": "not-a-real-blob"}],
            "contacts": {
                "3": {
                    "email": "maria@example.com",
                    "name_sealed": jelly_client.seal_json(VECTOR["pub"], {"name": "Maria Garcia"}),
                }
            },
        }
        jelly_client.enrich_detail(VECTOR["privPkcs8"], data)
        self.assertEqual(data["conversation"]["subject"], "Hammer time")
        self.assertEqual(data["messages"][0]["body"]["text"], "plain body")
        self.assertIsNone(data["comments"][0]["body"], "undecryptable blobs must become None, not junk")
        self.assertEqual(data["contacts"]["3"]["name"], "Maria Garcia")


if __name__ == "__main__":
    unittest.main()
