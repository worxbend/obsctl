require "file_utils"
require "openssl"
require "../../spec_helper"
require "../../../src/obsctl/obs/connection"
require "../../../src/obsctl/obs/transport"
require "../../support/fake_obs_server"

private record RelayTlsFixture,
  directory : String,
  server_certificate : String,
  server_key : String,
  other_certificate : String,
  other_key : String,
  client_certificate : String,
  client_pkcs12 : String,
  client_pkcs12_unprotected : String,
  password_env : String,
  obs_password_env : String,
  fingerprint : String

private def openssl_run(args : Array(String)) : Nil
  status = Process.run("openssl", args, output: Process::Redirect::Close, error: Process::Redirect::Close)
  raise "openssl #{args[0]} failed" unless status.success?
end

private def certificate_fingerprint(path : String) : String
  output = IO::Memory.new
  status = Process.run(
    "openssl",
    ["x509", "-in", path, "-noout", "-fingerprint", "-sha256"],
    output: output,
    error: Process::Redirect::Close,
  )
  raise "openssl x509 failed" unless status.success?

  hex = output.to_s.split("=", 2).last.strip.gsub(":", "").downcase
  raise "openssl fingerprint was not sha256" unless hex.matches?(/\A[0-9a-f]{64}\z/)
  "sha256:#{hex}"
end

private def generate_relay_tls_fixture : RelayTlsFixture
  directory = File.join(Dir.tempdir, "obsctl-wss-#{Random::Secure.hex(8)}")
  password_env = "OBSCTL_SPEC_P12_#{Random::Secure.hex(4)}"
  obs_password_env = "OBSCTL_SPEC_OBS_#{Random::Secure.hex(4)}"
  Dir.mkdir_p(directory)
  begin
    # Generated for this example and removed in `ensure`. Not a real key.
    ENV[password_env] = Random::Secure.hex(16)
    ENV[obs_password_env] = Random::Secure.hex(16)
    server_key = File.join(directory, "server.key")
    server_certificate = File.join(directory, "server.crt")
    other_key = File.join(directory, "other.key")
    other_certificate = File.join(directory, "other.crt")
    client_key = File.join(directory, "client.key")
    client_certificate = File.join(directory, "client.crt")
    client_pkcs12 = File.join(directory, "client.p12")
    client_pkcs12_unprotected = File.join(directory, "client-unprotected.p12")
    openssl_run(["req", "-x509", "-newkey", "rsa:2048", "-keyout", server_key, "-out", server_certificate, "-days", "1", "-nodes", "-subj", "/CN=obsctl-relay"])
    openssl_run(["req", "-x509", "-newkey", "rsa:2048", "-keyout", other_key, "-out", other_certificate, "-days", "1", "-nodes", "-subj", "/CN=obsctl-other"])
    openssl_run(["req", "-x509", "-newkey", "rsa:2048", "-keyout", client_key, "-out", client_certificate, "-days", "1", "-nodes", "-subj", "/CN=obsctl-client"])
    openssl_run(["pkcs12", "-export", "-inkey", client_key, "-in", client_certificate, "-out", client_pkcs12, "-passout", "env:#{password_env}"])
    openssl_run(["pkcs12", "-export", "-inkey", client_key, "-in", client_certificate, "-out", client_pkcs12_unprotected, "-passout", "pass:"])
    RelayTlsFixture.new(
      directory: directory,
      server_certificate: server_certificate,
      server_key: server_key,
      other_certificate: other_certificate,
      other_key: other_key,
      client_certificate: client_certificate,
      client_pkcs12: client_pkcs12,
      client_pkcs12_unprotected: client_pkcs12_unprotected,
      password_env: password_env,
      obs_password_env: obs_password_env,
      fingerprint: certificate_fingerprint(server_certificate),
    )
  rescue ex
    ENV.delete(password_env)
    ENV.delete(obs_password_env)
    FileUtils.rm_rf(directory)
    raise ex
  end
end

private def remove_relay_tls_fixture(fixture : RelayTlsFixture) : Nil
  ENV.delete(fixture.password_env)
  ENV.delete(fixture.obs_password_env)
  FileUtils.rm_rf(fixture.directory)
end

private def server_context(certificate : String, key : String, client_ca : String? = nil) : OpenSSL::SSL::Context::Server
  context = OpenSSL::SSL::Context::Server.new
  context.certificate_chain = certificate
  context.private_key = key
  if client_ca
    context.ca_certificates = client_ca
    context.verify_mode = OpenSSL::SSL::VerifyMode::PEER | OpenSSL::SSL::VerifyMode::FAIL_IF_NO_PEER_CERT
  end
  context
end

private def relay_config(
  server : Obsctl::SpecSupport::FakeObsServer,
  fixture : RelayTlsFixture,
  *,
  tls : Bool,
  fingerprints : Array(String)? = nil,
  client_certificate : String? = nil,
  pkcs12_password_env : String? = nil,
  password_env : String? = nil,
) : Obsctl::Config::Config
  Obsctl::Config::Config.new(
    connection: Obsctl::Config::ConnectionConfig.new(
      host: server.host,
      port: server.port,
      tls: tls,
      client_certificate_file: client_certificate,
      client_certificate_password_env: client_certificate ? pkcs12_password_env : nil,
      relay_fingerprints: fingerprints || [] of String,
      password_env: password_env || fixture.obs_password_env,
      connect_timeout_ms: 3_000,
      request_timeout_ms: 2_000,
    )
  )
end

describe Obsctl::OBS::Connection do
  it "opens wss:// with the client certificate and the matching pin, and still sends the OBS password" do
    fixture = generate_relay_tls_fixture
    server = Obsctl::SpecSupport::FakeObsServer.new(
      authentication: true,
      tls: server_context(fixture.server_certificate, fixture.server_key, fixture.client_certificate),
    ).start
    transport = Obsctl::OBS::Transport.new(relay_config(
      server,
      fixture,
      tls: true,
      fingerprints: [fixture.fingerprint],
      client_certificate: fixture.client_pkcs12,
      pkcs12_password_env: fixture.password_env,
    ))
    begin
      transport.connect
      server.identify_count.should eq(1)
      server.identify_data.not_nil!["authentication"]?.should_not be_nil
    ensure
      transport.close
      server.stop
      remove_relay_tls_fixture(fixture)
    end
  end

  it "presents a PKCS#12 with no password when the env name is empty" do
    fixture = generate_relay_tls_fixture
    server = Obsctl::SpecSupport::FakeObsServer.new(
      tls: server_context(fixture.server_certificate, fixture.server_key, fixture.client_certificate),
    ).start
    transport = Obsctl::OBS::Transport.new(relay_config(
      server,
      fixture,
      tls: true,
      fingerprints: [fixture.fingerprint],
      client_certificate: fixture.client_pkcs12_unprotected,
      pkcs12_password_env: "",
    ))
    begin
      transport.connect
      server.identify_count.should eq(1)
    ensure
      transport.close
      server.stop
      remove_relay_tls_fixture(fixture)
    end
  end

  it "refuses a different server leaf and does not send the OBS password" do
    fixture = generate_relay_tls_fixture
    server = Obsctl::SpecSupport::FakeObsServer.new(
      authentication: true,
      tls: server_context(fixture.other_certificate, fixture.other_key, fixture.client_certificate),
    ).start
    transport = Obsctl::OBS::Transport.new(relay_config(
      server,
      fixture,
      tls: true,
      fingerprints: [fixture.fingerprint],
      client_certificate: fixture.client_pkcs12,
      pkcs12_password_env: fixture.password_env,
    ))
    begin
      expect_raises(Obsctl::Domain::ConnectionFailed) do
        transport.connect
      end
      Fiber.yield
      server.identify_count.should eq(0)
    ensure
      transport.close
      server.stop
      remove_relay_tls_fixture(fixture)
    end
  end

  it "opens ws:// when tls is false and ignores the certificate settings" do
    server = Obsctl::SpecSupport::FakeObsServer.new.start
    config = Obsctl::Config::ConnectionConfig.new(
      host: server.host,
      port: server.port,
      tls: false,
      client_certificate_file: "/no/such/obsctl-client.p12",
      client_certificate_password_env: "OBSCTL_SPEC_UNUSED_P12",
      relay_fingerprints: ["sha256:#{"ab" * 32}"],
      password_env: "",
      connect_timeout_ms: 1_000,
    )
    begin
      config.validate!
      socket = Obsctl::OBS::Connection.new(config).connect
      socket.close
      server.connection_attempt_count.should eq(1)
    ensure
      server.stop
    end
  end

  it "keeps the plain ws dial when a config omits the relay TLS keys" do
    loaded = Obsctl::Config::Config.from_yaml(<<-YAML)
      version: 1
      connection:
        host: 127.0.0.1
        port: 4455
        password_env: ""
      YAML
    loaded.connection.tls.should be_false
    loaded.connection.client_certificate_file.should be_nil
    loaded.connection.client_certificate_password_env.should be_nil
    loaded.connection.relay_fingerprints.should be_empty

    server = Obsctl::SpecSupport::FakeObsServer.new.start
    connection = loaded.connection.copy_with(
      host: server.host,
      port: server.port,
      connect_timeout_ms: 1_000,
    )
    begin
      socket = Obsctl::OBS::Connection.new(connection).connect
      socket.close
      server.connection_attempt_count.should eq(1)
    ensure
      server.stop
    end
  end

  it "keeps the system trust store when tls is on and no fingerprints are set" do
    fixture = generate_relay_tls_fixture
    server = Obsctl::SpecSupport::FakeObsServer.new(
      tls: server_context(fixture.server_certificate, fixture.server_key),
    ).start
    config = Obsctl::Config::ConnectionConfig.new(
      host: server.host,
      port: server.port,
      tls: true,
      password_env: "",
      connect_timeout_ms: 3_000,
    )
    begin
      expect_raises(Obsctl::Domain::ConnectionFailed) do
        Obsctl::OBS::Connection.new(config).connect
      end
      server.connection_attempt_count.should eq(0)
    ensure
      server.stop
      remove_relay_tls_fixture(fixture)
    end
  end
end
