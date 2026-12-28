/*
 * Copyright (c) 2024-2026 Fabian Freund.
 *
 * This file is part of WebLibre
 * (see https://weblibre.eu).
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU Affero General Public License as
 * published by the Free Software Foundation, either version 3 of the
 * License, or (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU Affero General Public License for more details.
 *
 * You should have received a copy of the GNU Affero General Public License
 * along with this program.  If not, see <http://www.gnu.org/licenses/>.
 */
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Where a backup is sent when it does not go into a SAF folder.
///
/// One server per install, deliberately: the credentials are a property of the
/// device, not of the profile that happens to be backed up. They are kept
/// outside the profile-scoped namespace (`profileScopedSecureKey`), which also
/// keeps them out of every backup — an archive that carried the password to the
/// server it came from would hand over both halves of the same secret.
class WebDavConfig {
  const WebDavConfig({
    required this.baseUrl,
    required this.username,
    required this.password,
    this.enabled = true,
  });

  /// The collection backups are written into, e.g.
  /// `https://cloud.example.org/remote.php/dav/files/me/mweb`.
  final String baseUrl;
  final String username;
  final String password;

  /// Whether new backups go here instead of the SAF folder.
  final bool enabled;

  /// [baseUrl] as a URI, with the trailing slash every WebDAV collection wants.
  Uri get directoryUri {
    final trimmed = baseUrl.trim();
    return Uri.parse(trimmed.endsWith('/') ? trimmed : '$trimmed/');
  }

  /// `cloud.example.org`, for a row that has to say where the files go.
  String get hostLabel => directoryUri.host;

  WebDavConfig copyWith({
    String? baseUrl,
    String? username,
    String? password,
    bool? enabled,
  }) {
    return WebDavConfig(
      baseUrl: baseUrl ?? this.baseUrl,
      username: username ?? this.username,
      password: password ?? this.password,
      enabled: enabled ?? this.enabled,
    );
  }

  /// Null when [baseUrl] is not an absolute `https` URL.
  ///
  /// Plain `http` is refused rather than warned about: a Basic credential over
  /// it is readable by anything on the way, and a privacy browser sending one
  /// would be the wrong place to make that mistake.
  static String? validateBaseUrl(String value) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      return 'invalid';
    }
    if (uri.scheme != 'https') return 'notHttps';
    return null;
  }
}

/// Reads and writes [WebDavConfig] in the platform's encrypted store.
///
/// No Riverpod and no profile database, because the maintenance process that
/// runs a queued backup has neither: it reads the collection out of the task
/// record and the credential out of here.
class WebDavConfigStore {
  WebDavConfigStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  static const _baseUrlKey = 'mweb.webdav.baseUrl';
  static const _usernameKey = 'mweb.webdav.username';
  static const _passwordKey = 'mweb.webdav.password';
  static const _enabledKey = 'mweb.webdav.enabled';

  final FlutterSecureStorage _storage;

  Future<WebDavConfig?> load() async {
    final baseUrl = await _storage.read(key: _baseUrlKey);
    final username = await _storage.read(key: _usernameKey);
    final password = await _storage.read(key: _passwordKey);
    if (baseUrl == null || username == null || password == null) return null;
    if (WebDavConfig.validateBaseUrl(baseUrl) != null) return null;

    return WebDavConfig(
      baseUrl: baseUrl,
      username: username,
      password: password,
      enabled: await _storage.read(key: _enabledKey) != 'false',
    );
  }

  /// The configured server, but only when new backups are meant to go there.
  Future<WebDavConfig?> loadEnabled() async {
    final config = await load();
    if (config == null || !config.enabled) return null;
    return config;
  }

  Future<void> save(WebDavConfig config) async {
    await _storage.write(key: _baseUrlKey, value: config.baseUrl.trim());
    await _storage.write(key: _usernameKey, value: config.username);
    await _storage.write(key: _passwordKey, value: config.password);
    await _storage.write(key: _enabledKey, value: '${config.enabled}');
  }

  Future<void> setEnabled({required bool enabled}) async {
    await _storage.write(key: _enabledKey, value: '$enabled');
  }

  Future<void> clear() async {
    await _storage.delete(key: _baseUrlKey);
    await _storage.delete(key: _usernameKey);
    await _storage.delete(key: _passwordKey);
    await _storage.delete(key: _enabledKey);
  }
}
