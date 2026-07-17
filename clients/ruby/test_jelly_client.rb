# 🤖 Pins the Ruby client against the committed cross-language vector
# (test/interop/seal-vector.json, sealed by the server's crypto.go) and
# exercises the wrapper's decrypt-into-plain-fields enrichment. Plain
# assertions — run with `ruby clients/ruby/test_jelly_client.rb`.
require_relative "jelly_client"

VECTOR = JSON.parse(File.read(File.expand_path("../../test/interop/seal-vector.json", __dir__)))

$checks = 0
def check(name, condition)
  abort("FAIL: #{name}") unless condition
  $checks += 1
  puts "ok — #{name}"
end

# The committed Go-sealed vector opens (compare raw bytes: cipher output is
# BINARY-encoded, the fixture string is UTF-8).
plaintext = Jelly.open_sealed(VECTOR["privPkcs8"], VECTOR["sealed"])
check("opens the Go-sealed interop vector", plaintext == VECTOR["plaintext"].b)
check("vector parses as the expected JSON",
      Jelly.open_sealed_json(VECTOR["privPkcs8"], VECTOR["sealed"]) == JSON.parse(VECTOR["plaintext"]))

# Fresh seals to the vector's public key open with its private key.
sealed = Jelly.seal(VECTOR["pub"], "fresh from ruby")
check("fresh seal round-trips", Jelly.open_sealed(VECTOR["privPkcs8"], sealed) == "fresh from ruby")

value = { "text" => "internal note — sealed client-side" }
check("seal_json round-trips multibyte content",
      Jelly.open_sealed_json(VECTOR["privPkcs8"], Jelly.seal_json(VECTOR["pub"], value)) == value)

check("two seals of the same plaintext differ (fresh ephemeral key + IV)",
      Jelly.seal(VECTOR["pub"], "same") != Jelly.seal(VECTOR["pub"], "same"))

# The wrong private key must fail the GCM tag, never return bytes.
other = OpenSSL::PKey::EC.generate(Jelly::CURVE)
begin
  Jelly.open_sealed(other.private_to_der, Jelly.seal(VECTOR["pub"], "secret"))
  abort "FAIL: wrong key must not decrypt"
rescue OpenSSL::Cipher::CipherError
  check("wrong key fails to decrypt", true)
end

# Blob layout sanity: uncompressed point marker, then room for iv + ct + tag.
buf = Jelly.b64url_decode(VECTOR["sealed"])
check("sealed blobs carry a 65-byte uncompressed point up front",
      buf.getbyte(0) == 0x04 && buf.bytesize > 65 + 12 + 16)

# Listing enrichment: sealed fields become plain siblings.
conv = {
  "id" => 7,
  "subject_sealed" => Jelly.seal_json(VECTOR["pub"], { "subject" => "Hammer time" }),
  "preview_sealed" => Jelly.seal_json(VECTOR["pub"], { "text" => "when do you open on Saturday" }),
  "contact" => {
    "email" => "maria@example.com",
    "name_sealed" => Jelly.seal_json(VECTOR["pub"], { "name" => "Maria Garcia" })
  }
}
Jelly.enrich_listing(VECTOR["privPkcs8"], conv)
check("listing enrichment decrypts subject", conv["subject"] == "Hammer time")
check("listing enrichment decrypts preview", conv["preview"] == "when do you open on Saturday")
check("listing enrichment decrypts contact name", conv["contact"]["name"] == "Maria Garcia")

# Detail enrichment: message/comment payloads under "body"; bad blobs → nil.
data = {
  "conversation" => { "id" => 7, "subject_sealed" => Jelly.seal_json(VECTOR["pub"], { "subject" => "Hammer time" }) },
  "messages" => [{ "id" => 1, "sealed" => Jelly.seal_json(VECTOR["pub"], { "text" => "plain body", "html" => "<p>hi</p>" }) }],
  "comments" => [{ "id" => 2, "sealed" => "not-a-real-blob" }],
  "contacts" => { "3" => { "email" => "maria@example.com", "name_sealed" => Jelly.seal_json(VECTOR["pub"], { "name" => "Maria Garcia" }) } }
}
Jelly.enrich_detail(VECTOR["privPkcs8"], data)
check("detail enrichment decrypts subject", data["conversation"]["subject"] == "Hammer time")
check("detail enrichment decrypts message body", data["messages"][0]["body"]["text"] == "plain body")
check("undecryptable blobs become nil, not junk", data["comments"][0].key?("body") && data["comments"][0]["body"].nil?)
check("detail enrichment decrypts contact name", data["contacts"]["3"]["name"] == "Maria Garcia")

puts "#{$checks} checks passed"
