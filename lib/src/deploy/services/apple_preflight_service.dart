import 'dart:convert';
import 'dart:io';

import '../logger.dart';

typedef AppleCheckRunner = Future<ProcessResult> Function(Map<String, dynamic> config);

class ApplePreflightService {
  static Future<void> verifyAccess({
    required Map<String, dynamic> iosConfig,
    AppleCheckRunner? commandRunner,
    String buildFlavor = '',
  }) async {
    final credentials = iosConfig['app_store_connect'];
    if (credentials is! Map ||
        ['key_id', 'issuer_id', 'key_filepath'].any(
          (key) => credentials[key]?.toString().trim().isEmpty ?? true,
        )) {
      throw Exception(
        'Apple preflight stopped before cleaning/building: configure '
        'ios.app_store_connect (key_id, issuer_id, key_filepath).',
      );
    }
    final config = <String, dynamic>{
      ...Map<String, dynamic>.from(credentials),
      'app_identifier': iosConfig['app_identifier'],
      'team_id': iosConfig['team_id'],
      'signing_style': _signingStyle(iosConfig, buildFlavor),
    };
    final result = await (commandRunner ?? _runCheck)(config);
    if (result.exitCode != 0) {
      throw Exception('Apple preflight stopped before cleaning/building: ${result.stderr}');
    }
    if (result.stdout.toString().contains(noLocalIdentityMarker)) {
      logger.warn(automaticSigningNote);
    }
    logger.success('Apple API access verified');
  }

  /// `signingStyle` of the export options plist the build uses: the explicit
  /// `export_options_plist` ios key, else `ios/ExportOptions-<flavor>.plist`.
  /// Null when no plist or no style is found, which keeps the local
  /// distribution identity check fatal.
  static String? _signingStyle(Map<String, dynamic> iosConfig, String buildFlavor) {
    final explicit = iosConfig['export_options_plist']?.toString().trim() ?? '';
    final path =
        explicit.isNotEmpty
            ? explicit
            : (buildFlavor.isEmpty ? null : 'ios/ExportOptions-$buildFlavor.plist');
    if (path == null) return null;
    final file = File(path);
    if (!file.existsSync()) return null;
    final match = RegExp(
      r'<key>signingStyle</key>\s*<string>\s*(\w+)\s*</string>',
    ).firstMatch(file.readAsStringSync());
    return match?.group(1)?.toLowerCase();
  }

  static Future<ProcessResult> _runCheck(Map<String, dynamic> config) async {
    if (!Platform.isMacOS) {
      throw Exception('Apple preflight requires macOS.');
    }
    final process = await Process.start('/usr/bin/ruby', ['-e', rubyCheck]);
    final output = process.stdout.transform(utf8.decoder).join();
    final errors = process.stderr.transform(utf8.decoder).join();
    process.stdin.writeln(jsonEncode(config));
    await process.stdin.close();
    final code = await process.exitCode.timeout(
      const Duration(seconds: 55),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        throw Exception('Apple preflight timed out before cleaning/building.');
      },
    );
    return ProcessResult(process.pid, code, await output, await errors);
  }

  static const noLocalIdentityMarker = 'NO_LOCAL_IDENTITY_AUTOMATIC_SIGNING';
  static const automaticSigningNote =
      'No local distribution identity for this team; relying on Xcode automatic (cloud-managed) signing';

  // Ruby's standard library signs the token; no Fastlane gems or new packages.
  // Only GET requests are made. Credentials and tokens are never logged.
  static const rubyCheck = r'''
require "json"
require "openssl"
require "base64"
require "net/http"
require "digest"
require "time"

begin
  config = JSON.parse(STDIN.read)
  encode = ->(value) { Base64.urlsafe_encode64(value, padding: false) }
  now = Time.now.to_i
  header = encode.call(JSON.generate({alg: "ES256", kid: config.fetch("key_id"), typ: "JWT"}))
  payload = encode.call(JSON.generate({iss: config.fetch("issuer_id"), iat: now - 30, exp: now + 300, aud: "appstoreconnect-v1"}))
  message = "#{header}.#{payload}"
  key = OpenSSL::PKey.read(File.read(config.fetch("key_filepath")))
  signature = OpenSSL::ASN1.decode(key.sign("SHA256", message)).value.map { |v| v.value.to_s(16).rjust(64, "0") }.join
  token = "#{message}.#{encode.call([signature].pack("H*"))}"

  get = lambda do |path, params|
    uri = URI("https://api.appstoreconnect.apple.com/v1/#{path}")
    uri.query = URI.encode_www_form(params)
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = true
    http.open_timeout = 10
    http.read_timeout = 15
    request = Net::HTTP::Get.new(uri)
    request["Authorization"] = "Bearer #{token}"
    response = http.request(request)
    body = JSON.parse(response.body)
    unless response.is_a?(Net::HTTPSuccess)
      codes = (body["errors"] || []).map { |e| e["code"].to_s }
      details = (body["errors"] || []).map { |e| e["detail"].to_s }.join(" ")
      if (codes.join(" ") + details).match?(/agreement|PLA Update/i)
        raise "Apple agreement update required (PLA): the Account Holder must review it at https://developer.apple.com/account/."
      end
      raise "Apple API HTTP #{response.code} (#{codes.join(', ')}). Check API key permissions, membership and agreement status."
    end
    body.fetch("data")
  end

  identifier = config["app_identifier"].to_s
  unless identifier.empty?
    bundles = get.call("bundleIds", {"filter[identifier]" => identifier, "limit" => "1"})
    raise "Bundle identifier #{identifier} is not accessible to this API key." if bundles.empty?
  end
  certificates = get.call("certificates", {"filter[certificateType]" => "IOS_DISTRIBUTION,DISTRIBUTION", "limit" => "200"})
  identities = IO.popen(["/usr/bin/security", "find-identity", "-v", "-p", "codesigning"], &:read)
  raise "Cannot read code signing identities from Keychain." unless $?.success?
  team = config["team_id"].to_s
  valid_local = identities.lines.map do |line|
    next unless line.match?(/"(?:Apple Distribution|iPhone Distribution|iOS Distribution):/)
    next unless team.empty? || line.include?("(#{team})")
    line[/\b[0-9A-Fa-f]{40}\b/]&.upcase
  end.compact
  match = certificates.any? do |certificate|
    attributes = certificate.fetch("attributes")
    next false if Time.parse(attributes.fetch("expirationDate")) <= Time.now
    fingerprint = Digest::SHA1.hexdigest(Base64.decode64(attributes.fetch("certificateContent"))).upcase
    valid_local.include?(fingerprint)
  end
  if !match && config["signing_style"] == "automatic"
    puts "NO_LOCAL_IDENTITY_AUTOMATIC_SIGNING"
  elsif !match
    raise "No valid iOS Distribution certificate with its private key in Keychain matches this Apple team. Check Xcode > Settings > Accounts > Manage Certificates."
  end
  puts "Apple preflight passed"
rescue StandardError => error
  warn error.message
  exit 1
end
''';
}
