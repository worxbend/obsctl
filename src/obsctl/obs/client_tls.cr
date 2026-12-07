require "openssl"
require "../config/config"
require "../domain/errors"

# Crystal's OpenSSL bindings have no PKCS#12 reader and no certificate-verify
# callback. These are the calls the dial needs, and nothing else.
lib LibCrypto
  type PKCS12 = Void*
  type EVP_PKEY = Void*

  fun d2i_pkcs12 = d2i_PKCS12(a : PKCS12*, ppin : UInt8**, length : LibC::Long) : PKCS12
  fun pkcs12_parse = PKCS12_parse(p12 : PKCS12, pass : LibC::Char*, pkey : EVP_PKEY*, cert : X509*, ca : Void*) : Int
  fun pkcs12_free = PKCS12_free(a : PKCS12)
  fun evp_pkey_free = EVP_PKEY_free(pkey : EVP_PKEY)
  fun x509_store_ctx_get0_cert = X509_STORE_CTX_get0_cert(ctx : X509_STORE_CTX) : X509
end

lib LibSSL
  fun ssl_ctx_use_certificate = SSL_CTX_use_certificate(ctx : SSLContext, x : LibCrypto::X509) : Int
  fun ssl_ctx_use_private_key = SSL_CTX_use_PrivateKey(ctx : SSLContext, pkey : LibCrypto::EVP_PKEY) : Int
end

module Obsctl
  module OBS
    # TLS setup for one `wss://` dial.
    #
    # No fingerprint keeps Crystal's client context: the system trust store and
    # hostname check. A non-empty list replaces that check. The leaf must match
    # a pin, a self-signed relay certificate is accepted, and a public CA is
    # not also required. The handshake still proves the peer holds the leaf's
    # private key; the pin only decides which certificate that key belongs to.
    module ClientTls
      # A raise inside the OpenSSL callback aborts the process instead of
      # refusing the certificate, so any failure here is a refusal.
      private PIN_CALLBACK = ->(store : LibCrypto::X509_STORE_CTX, arg : Void*) : LibC::Int {
        begin
          pins = Box(Array(String)).unbox(arg)
          raw = LibCrypto.x509_store_ctx_get0_cert(store)
          if raw.null?
            0
          else
            leaf = OpenSSL::X509::Certificate.new(raw)
            fingerprint = "sha256:" + leaf.digest("SHA256").hexstring.downcase
            pins.includes?(fingerprint) ? 1 : 0
          end
        rescue
          0
        end
      }

      # `nil` means the dial should use `HTTP::WebSocket`'s own context.
      # `tls: false` is that path even when the certificate fields are set.
      def self.context(config : Config::ConnectionConfig) : OpenSSL::SSL::Context::Client?
        return unless config.tls

        fingerprints = config.relay_fingerprints
        certificate = config.client_certificate_file
        return if fingerprints.empty? && certificate.nil?

        context = fingerprints.empty? ? OpenSSL::SSL::Context::Client.new : PinnedContext.new(fingerprints)
        # A resumed handshake can omit the certificate, so the pin would not run.
        context.add_options(OpenSSL::SSL::Options::NO_TICKET)
        install_client_certificate(context, config, certificate) if certificate
        context
      end

      private def self.install_client_certificate(
        context : OpenSSL::SSL::Context::Client,
        config : Config::ConnectionConfig,
        path : String,
      ) : Nil
        raise missing_certificate(path) unless File.file?(path)

        password = pkcs12_password(config)
        bytes = File.read(path)
        pointer = bytes.to_unsafe
        pkcs12 = LibCrypto.d2i_pkcs12(nil, pointerof(pointer), bytes.bytesize.to_i64)
        raise unreadable_certificate(path) if pkcs12.null?

        pkey = Pointer(Void).null.as(LibCrypto::EVP_PKEY)
        certificate = Pointer(Void).null.as(LibCrypto::X509)
        begin
          parsed = LibCrypto.pkcs12_parse(pkcs12, password, pointerof(pkey), pointerof(certificate), nil)
          if parsed != 1 || pkey.null? || certificate.null?
            raise unreadable_certificate(path)
          end
          unless LibSSL.ssl_ctx_use_certificate(context.to_unsafe, certificate) == 1 &&
                 LibSSL.ssl_ctx_use_private_key(context.to_unsafe, pkey) == 1
            raise unreadable_certificate(path)
          end
        ensure
          LibCrypto.evp_pkey_free(pkey) unless pkey.null?
          LibCrypto.x509_free(certificate) unless certificate.null?
          LibCrypto.pkcs12_free(pkcs12)
        end
      end

      # An empty name means the PKCS#12 has no password. A name that is unset
      # is a refusal: guessing an empty password would try the wrong secret.
      private def self.pkcs12_password(config : Config::ConnectionConfig) : String
        name = config.client_certificate_password_env
        return "" if name.nil? || name.empty?

        value = ENV[name]?
        if value.nil?
          raise Domain::ConnectionFailed.new(
            "client certificate password environment variable #{name} is unset"
          )
        end
        value
      end

      private def self.missing_certificate(path : String) : Domain::ConnectionFailed
        Domain::ConnectionFailed.new("client certificate file not found: #{path}")
      end

      private def self.unreadable_certificate(path : String) : Domain::ConnectionFailed
        Domain::ConnectionFailed.new("failed to read the client certificate at #{path}")
      end

      # Holds the pin list for the life of the handshake. `Box.box` on an
      # array is the array pointer itself, so the ivar is what keeps it from
      # being collected while OpenSSL calls back into Crystal.
      private class PinnedContext < OpenSSL::SSL::Context::Client
        def initialize(fingerprints : Array(String))
          super()
          @fingerprints = fingerprints.dup
          LibSSL.ssl_ctx_set_cert_verify_callback(to_unsafe, PIN_CALLBACK, Box.box(@fingerprints))
        end
      end
    end
  end
end
