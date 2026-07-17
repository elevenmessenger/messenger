# 🤖 Jelly API-consumer client — Ruby stdlib only. The server stores every
# content field as an ECIES blob sealed to the team's public key and serves
# only ciphertext over its JSON API — it cannot decrypt what it stores — so
# an API consumer does what the web client does: it holds the team private
# key (delivered out-of-band with its bearer token) and opens blobs locally.
# This file is the crypto core plus a thin Net::HTTP wrapper.
#
# Wire format (pinned cross-language by test/interop/seal-vector.json):
#   base64url( ephPub(65, uncompressed P-256) || iv(12) || AES-256-GCM ct+tag )
#   key = HKDF-SHA256(ECDH x-coordinate, empty salt, info "jelly-seal", 32)

require "base64"
require "json"
require "net/http"
require "openssl"
require "uri"

module Jelly
  SEAL_INFO = "jelly-seal" # must match crypto.go's sealInfo
  CURVE = "prime256v1"     # OpenSSL's name for P-256

  module_function

  # Tolerate padded/standard alphabets the way crypto.go's b64urlDecode does,
  # so keys copied through padding-happy tools still work.
  def b64url_decode(s)
    s = s.tr("-_", "+/")
    Base64.strict_decode64(s + "=" * ((4 - s.length % 4) % 4))
  end

  def b64url(bytes)
    Base64.urlsafe_encode64(bytes, padding: false)
  end

  # Keys travel as base64url PKCS#8 DER (sign-in fragments, key files); raw
  # DER is accepted too — PKey.read tells them apart for us.
  def load_private_key(private_key)
    OpenSSL::PKey.read(private_key)
  rescue OpenSSL::PKey::PKeyError
    OpenSSL::PKey.read(b64url_decode(private_key))
  end

  # dh_compute_key returns the shared point's X coordinate — the same bytes
  # Go's crypto/ecdh and WebCrypto's deriveBits produce — so every
  # implementation feeds identical IKM to HKDF.
  def ecies_key(shared_secret)
    OpenSSL::KDF.hkdf(shared_secret, salt: "", info: SEAL_INFO, length: 32, hash: "SHA256")
  end

  # Open one sealed blob with the team private key; returns plaintext bytes.
  def open_sealed(private_key, sealed_b64)
    buf = b64url_decode(sealed_b64)
    raise ArgumentError, "sealed blob too short" if buf.bytesize < 65 + 12 + 16

    group = OpenSSL::PKey::EC::Group.new(CURVE)
    eph_pub = OpenSSL::PKey::EC::Point.new(group, OpenSSL::BN.new(buf[0, 65], 2))
    key = ecies_key(load_private_key(private_key).dh_compute_key(eph_pub))
    cipher = OpenSSL::Cipher.new("aes-256-gcm").decrypt
    cipher.key = key
    cipher.iv = buf[65, 12]
    # The 16-byte GCM tag is APPENDED to the ciphertext in this wire format —
    # OpenSSL wants it split off and set separately.
    cipher.auth_tag = buf[-16, 16]
    cipher.update(buf[77...-16]) + cipher.final
  end

  # Open a sealed blob and parse it as JSON — the shape every content column
  # stores.
  def open_sealed_json(private_key, sealed_b64)
    JSON.parse(open_sealed(private_key, sealed_b64).force_encoding(Encoding::UTF_8))
  end

  # Seal a string's bytes to the team public key (raw 65-byte point,
  # base64url). Needed to POST comments and drafts, which must reach the
  # server already opaque.
  def seal(public_key_b64, plaintext)
    group = OpenSSL::PKey::EC::Group.new(CURVE)
    pub_point = OpenSSL::PKey::EC::Point.new(group, OpenSSL::BN.new(b64url_decode(public_key_b64), 2))
    eph = OpenSSL::PKey::EC.generate(CURVE)
    cipher = OpenSSL::Cipher.new("aes-256-gcm").encrypt
    cipher.key = ecies_key(eph.dh_compute_key(pub_point))
    iv = cipher.random_iv # 12 bytes — GCM's default nonce length
    ct = cipher.update(plaintext) + cipher.final
    # ...and the tag goes back on the tail, matching the wire format.
    b64url(eph.public_key.to_octet_string(:uncompressed) + iv + ct + cipher.auth_tag)
  end

  # Seal any JSON-serialisable value.
  def seal_json(public_key_b64, value)
    seal(public_key_b64, JSON.generate(value))
  end

  # Decrypt failures become nil — a consumer with the wrong key sees
  # structure, never garbage, matching the web client's behaviour.
  def open_field(private_key, row, sealed_key, plain_key, field = nil)
    return unless row.is_a?(Hash)

    sealed = row[sealed_key]
    return if sealed.nil? || sealed.empty?

    value = begin
      open_sealed_json(private_key, sealed)
    rescue StandardError
      nil
    end
    row[plain_key] = if field.nil?
                       value
                     elsif value.is_a?(Hash)
                       value[field]
                     end
  end

  # Decrypt a /api/conversations row's sealed fields into plain siblings.
  def enrich_listing(private_key, conversation)
    open_field(private_key, conversation, "subject_sealed", "subject", "subject")
    open_field(private_key, conversation, "preview_sealed", "preview", "text")
    open_field(private_key, conversation["contact"], "name_sealed", "name", "name")
    conversation
  end

  # Decrypt a /api/conversations/<id> response's timeline in place:
  # conversation subject, message/comment payloads under "body", contact names.
  def enrich_detail(private_key, data)
    open_field(private_key, data["conversation"], "subject_sealed", "subject", "subject")
    (data["messages"] || []).each { |m| open_field(private_key, m, "sealed", "body") }
    (data["comments"] || []).each { |c| open_field(private_key, c, "sealed", "body") }
    (data["contacts"] || {}).each_value { |ct| open_field(private_key, ct, "name_sealed", "name", "name") }
    data
  end

  # Client is the thin API wrapper: the bearer token authenticates, the team
  # private key decrypts, and the key is never sent anywhere.
  class Client
    def initialize(base_url, token, team_private_key)
      @base = base_url.sub(%r{/+\z}, "")
      @token = token
      @private_key = team_private_key
    end

    # Team identity (including the sealing public key), roster, mailboxes,
    # labels. Nothing in it needs the private key.
    def boot
      get("/api/boot")
    end

    # List a view ("inbox", "all", "archived", "spam", "trash", "snoozed",
    # "sent") with subject, preview and contact name decrypted.
    def conversations(view = "inbox")
      data = get("/api/conversations?view=#{URI.encode_www_form_component(view)}")
      (data["conversations"] || []).map { |c| Jelly.enrich_listing(@private_key, c) }
    end

    # One conversation with its timeline decrypted.
    def conversation(id)
      Jelly.enrich_detail(@private_key, get("/api/conversations/#{Integer(id)}"))
    end

    private

    def get(path)
      uri = URI("#{@base}#{path}")
      req = Net::HTTP::Get.new(uri)
      req["Authorization"] = "Bearer #{@token}"
      res = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https") { |http| http.request(req) }
      raise "GET #{path}: #{res.code} #{res.body}" unless res.is_a?(Net::HTTPSuccess)

      JSON.parse(res.body)
    end
  end
end

if __FILE__ == $PROGRAM_NAME
  # Tiny CLI so clients/test.sh can cross-check seals between languages:
  #   ruby jelly_client.rb seal <pub>              stdin plaintext → stdout sealed
  #   ruby jelly_client.rb open <privPkcs8> <sealed>   plaintext → stdout
  case ARGV[0]
  when "seal"
    $stdin.binmode
    puts Jelly.seal(ARGV.fetch(1), $stdin.read)
  when "open"
    $stdout.binmode
    $stdout.write(Jelly.open_sealed(ARGV.fetch(1), ARGV.fetch(2)))
  else
    abort "usage: jelly_client.rb seal <pub> | open <privPkcs8> <sealed>"
  end
end
