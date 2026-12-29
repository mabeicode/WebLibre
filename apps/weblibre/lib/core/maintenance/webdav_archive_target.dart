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
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_mozilla_components/flutter_mozilla_components.dart';
import 'package:http/http.dart' as http;
import 'package:weblibre/core/logger.dart';
import 'package:weblibre/core/maintenance/saf_archive_target.dart';
import 'package:weblibre/core/webdav/webdav_config.dart';

/// A backup that lives on the WebDAV server, as the restore list shows it.
class WebDavArchive {
  const WebDavArchive({
    required this.uri,
    required this.name,
    this.sizeBytes,
    this.modifiedAt,
  });

  final Uri uri;
  final String name;
  final int? sizeBytes;
  final DateTime? modifiedAt;
}

/// How long a WebDAV check waits before it calls the server unresponsive.
const webDavProbeTimeout = Duration(seconds: 30);

/// A single transfer's ceiling. Generous on purpose: this is a whole 100 MB
/// archive on a slow link, not a page load.
const webDavTransferTimeout = Duration(minutes: 30);

const _propFindBody =
    '<?xml version="1.0" encoding="utf-8"?>'
    '<d:propfind xmlns:d="DAV:"><d:prop>'
    '<d:displayname/><d:getcontentlength/><d:getlastmodified/>'
    '</d:prop></d:propfind>';

const _propFindHeaders = {
  'Depth': '0',
  'Content-Type': 'application/xml; charset=utf-8',
};

/// One WebDAV reply, already read.
class _Reply {
  const _Reply(this.statusCode, this.body, [this.headers = const {}]);

  final int statusCode;
  final String body;

  /// Kept for `HEAD`, where the answer to "is it there, and how big" is in the
  /// headers alone: some collections serve `PROPFIND` on a collection but not
  /// on the file inside it.
  final Map<String, String> headers;

  bool get isSuccess => statusCode >= 200 && statusCode < 300;
}

/// Whether a URI targets the WebDAV server rather than a SAF folder.
///
/// The scheme is the whole test: a queued task keeps its destination in
/// `targetTreeUri`, so a backup that goes to the server queued exactly the way
/// one that goes into a folder did.
bool isWebDavTarget(Uri target) => target.scheme == 'https';

String? _authorizationHeader(WebDavConfig config) =>
    'Basic ${base64Encode(utf8.encode('${config.username}:${config.password}'))}';

/// [uri] with the trailing slash a WebDAV collection is addressed with.
Uri _asCollection(Uri uri) =>
    uri.path.endsWith('/') ? uri : uri.replace(path: '${uri.path}/');

/// The config for [target], or a failure that says the destination is gone.
///
/// A queued task survives a restart, and its credentials could have been
/// cleared or pointed at another server in between. Reading them back and
/// comparing the collection is what stops a backup from being uploaded to
/// whichever server happens to be configured now.
Future<WebDavConfig> _configFor(Uri target) async {
  final config = await WebDavConfigStore().load();
  if (config == null) {
    throw const BackupTargetUnavailable(
      BackupTreeProbeOutcome.refused,
      'No WebDAV server is configured',
    );
  }
  final directory = _asCollection(config.directoryUri);
  // The target is either the collection itself or a file inside it.
  final inside =
      target.path == directory.path || target.path.startsWith(directory.path);
  if (directory.host != target.host || !inside) {
    throw const BackupTargetUnavailable(
      BackupTreeProbeOutcome.missing,
      'The configured WebDAV collection is not the one this task targets',
    );
  }
  return config;
}

/// The verdict [status] stands for, when a collection would be to blame.
///
/// Anything else is a transfer that failed, and must not send the user off to
/// re-pick a collection that is fine.
SafFolderVerdict _verdictForStatus(int status) {
  if (status == 401 || status == 403) return SafFolderVerdict.lost;
  if (status == 404 || status == 409) return SafFolderVerdict.lost;
  if (status == 507) return SafFolderVerdict.full;
  return SafFolderVerdict.unknown;
}

Never _failStatus(int status, Uri uri, [String? detail]) {
  final text = detail == null ? 'HTTP $status' : 'HTTP $status: $detail';
  logger.w('WebDAV $uri answered $text');
  switch (_verdictForStatus(status)) {
    case SafFolderVerdict.lost:
      throw BackupTargetUnavailable(BackupTreeProbeOutcome.refused, text);
    case SafFolderVerdict.full:
      throw BackupTargetFull(detail: text);
    case SafFolderVerdict.writable || SafFolderVerdict.unknown:
      throw BackupWriteFailed(detail: text);
    case SafFolderVerdict.unresponsive:
      throw const BackupWriteFailed(detail: 'The server stopped answering');
  }
}

Future<_Reply> _send(
  http.Client client,
  String method,
  Uri uri,
  String? authorization, {
  Map<String, String>? headers,
  List<int>? body,
  File? fileBody,
  Duration timeout = webDavTransferTimeout,
}) async {
  // One hop at most, and the method is kept: `package:http` follows redirects by
  // default, and for a `PUT`/`MOVE` that means dart:io turns it into a `GET` of
  // the new location — a 200 that looks like a successful write of a file the
  // server never stored. Which is exactly the shape of "the upload said it was
  // fine and the file is not there".
  var target = uri;
  for (var hop = 0; hop <= 1; hop++) {
    final reply = await _sendOnce(
      client,
      method,
      target,
      authorization,
      headers: headers,
      body: body,
      fileBody: fileBody,
      timeout: timeout,
    );
    if (reply.statusCode < 300 || reply.statusCode >= 400) return reply;

    final location = reply.headers['location'];
    if (location == null) return reply;
    final next = Uri.parse(location);
    target = next.isAbsolute ? next : target.resolve(location);
    logger.w('WebDAV redirected $method ${reply.statusCode} to $target');
  }
  // Two redirects on one request mean the server is not saying where to write.
  throw BackupWriteFailed(detail: 'The collection kept redirecting $method');
}

Future<_Reply> _sendOnce(
  http.Client client,
  String method,
  Uri uri,
  String? authorization, {
  Map<String, String>? headers,
  List<int>? body,
  File? fileBody,
  Duration timeout = webDavTransferTimeout,
}) async {
  final request = http.StreamedRequest(method, uri)
    ..followRedirects = false
    ..maxRedirects = 0;
  request.headers.addAll({
    if (authorization != null) 'Authorization': authorization,
    ...?headers,
  });

  if (fileBody != null) {
    request.contentLength = await fileBody.length();
  } else {
    // Explicit, even for no body: a chunked request is refused by servers that
    // only ever see this app's DAV traffic.
    request.contentLength = body?.length ?? 0;
  }

  final pending = client.send(request);
  if (fileBody != null) {
    await request.sink.addStream(fileBody.openRead());
  } else if (body != null && body.isNotEmpty) {
    request.sink.add(body);
  }
  await request.sink.close();

  final response = await pending.timeout(timeout);
  final text = await response.stream.bytesToString();
  return _Reply(response.statusCode, text, response.headers);
}

String? _xmlTag(String xml, String tag) {
  final match = RegExp(
    '<(?:[A-Za-z0-9]+:)?$tag\\b[^>]*>([\\s\\S]*?)</(?:[A-Za-z0-9]+:)?$tag>',
    caseSensitive: false,
  ).firstMatch(xml);
  final value = match?.group(1)?.trim();
  if (value == null || value.isEmpty) return null;
  return value
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&amp;', '&');
}

/// The `<d:response>` blocks of a multistatus body.
Iterable<String> _multiStatusBlocks(String xml) =>
    xml.split(RegExp(r'<[A-Za-z0-9]*:?response[\s>]', caseSensitive: false))
        .skip(1);

class _Entry {
  const _Entry(this.uri, this.name, this.sizeBytes, this.modifiedAt);

  final Uri uri;
  final String name;
  final int? sizeBytes;
  final DateTime? modifiedAt;
}

List<_Entry> _parseMultiStatus(String xml, Uri directory) {
  final entries = <_Entry>[];
  for (final block in _multiStatusBlocks(xml)) {
    final href = _xmlTag(block, 'href');
    if (href == null) continue;

    Uri absolute;
    try {
      absolute = directory.resolve(href);
    } catch (_) {
      continue;
    }
    // A collection is the directory itself or a sibling; only files matter.
    if (absolute.path.endsWith('/')) continue;

    final displayName = _xmlTag(block, 'displayname');
    final pathName = absolute.pathSegments.isEmpty
        ? ''
        // Already decoded by pathSegments; decoding again would throw on a
        // name that legitimately contains a percent sign.
        : absolute.pathSegments.last;
    final name = displayName ?? pathName;
    if (name.isEmpty) continue;

    final size = int.tryParse(_xmlTag(block, 'getcontentlength') ?? '');
    final modifiedText = _xmlTag(block, 'getlastmodified');
    DateTime? modified;
    if (modifiedText != null) {
      try {
        modified = HttpDate.parse(modifiedText).toLocal();
      } catch (_) {
        modified = null;
      }
    }
    entries.add(_Entry(absolute, name, size, modified));
  }
  return entries;
}

/// Lists the backups in [directory], newest first.
///
/// Every `.weblibre` entry counts, including ones this app did not write: a
/// backup copied into the collection by hand is a backup, and the format is the
/// same whether it arrived by upload or by file manager.
Future<List<WebDavArchive>> listWebDavArchives(Uri directory) async {
  final collection = _asCollection(directory);
  final config = await _configFor(collection);
  final client = http.Client();
  try {
    final reply = await _send(
      client,
      'PROPFIND',
      collection,
      _authorizationHeader(config),
      headers: const {
        'Depth': '1',
        'Content-Type': 'application/xml; charset=utf-8',
      },
      body: utf8.encode(_propFindBody),
      timeout: webDavProbeTimeout,
    );
    if (!reply.isSuccess) {
      _failStatus(reply.statusCode, collection, 'listing the collection');
    }

    final archives = _parseMultiStatus(reply.body, collection)
        .where(
          (entry) =>
              entry.name.endsWith('.weblibre') &&
              // A settings archive is a file to apply onto a profile, not one to
              // restore into a new one: it has no profile tree inside, so the
              // restore flow would unpack it and refuse it. It stays in the
              // folder, out of the list it cannot serve.
              !entry.name.startsWith('settings_'),
        )
        .map(
          (entry) => WebDavArchive(
            uri: entry.uri,
            name: entry.name,
            sizeBytes: entry.sizeBytes,
            modifiedAt: entry.modifiedAt,
          ),
        )
        .toList();
    archives.sort((a, b) {
      final left = a.modifiedAt;
      final right = b.modifiedAt;
      if (left == null || right == null) return a.name.compareTo(b.name);
      return right.compareTo(left);
    });
    return archives;
  } finally {
    client.close();
  }
}

/// Whether [target] would take a backup right now.
///
/// The same strength as [probeBackupTarget]: the collection is asked to hold a
/// 4 KiB file and then let it go. The answer is a [BackupFolderCheck], so every
/// sentence and every decision downstream stays the one the SAF path uses.
Future<BackupFolderCheck> probeWebDavTarget(
  Uri target, {
  Duration timeout = webDavProbeTimeout,
}) async {
  final collection = _asCollection(target);

  Future<BackupFolderCheck> check() async {
    final config = await _configFor(collection);
    final auth = _authorizationHeader(config);
    final client = http.Client();
    final probeFile = collection.resolve(
      '.mweb-probe-${DateTime.now().millisecondsSinceEpoch}',
    );
    try {
      var reply = await _send(
        client,
        'PROPFIND',
        collection,
        auth,
        headers: _propFindHeaders,
        body: utf8.encode(_propFindBody),
        timeout: timeout,
      );

      // A collection that is not there yet is made once, rather than reported:
      // the first backup to a fresh folder should not need a second step.
      if (reply.statusCode == 404) {
        final created = await _send(
          client,
          'MKCOL',
          collection,
          auth,
          timeout: timeout,
        );
        // 405: a server that will not make it, but may already have it.
        if (!created.isSuccess && created.statusCode != 405) {
          logger.w('WebDAV could not create the collection: ${created.statusCode}');
          return const BackupFolderCheck(SafFolderVerdict.lost);
        }
        reply = await _send(
          client,
          'PROPFIND',
          collection,
          auth,
          headers: _propFindHeaders,
          body: utf8.encode(_propFindBody),
          timeout: timeout,
        );
      }

      if (!reply.isSuccess) {
        logger.w('WebDAV collection check answered ${reply.statusCode}');
        return BackupFolderCheck(_verdictForStatus(reply.statusCode));
      }

      final write = await _send(
        client,
        'PUT',
        probeFile,
        auth,
        headers: const {'Content-Type': 'application/octet-stream'},
        body: List<int>.filled(4096, 0),
        timeout: timeout,
      );
      if (!write.isSuccess) {
        logger.w('WebDAV write check answered ${write.statusCode}');
        return BackupFolderCheck(_verdictForStatus(write.statusCode));
      }

      await _send(client, 'DELETE', probeFile, auth, timeout: timeout);

      return BackupFolderCheck(
        SafFolderVerdict.writable,
        folderName: collection.pathSegments.isEmpty
            ? collection.host
            : collection.pathSegments.last,
      );
    } finally {
      client.close();
    }
  }

  try {
    return await check().timeout(timeout * 3);
  } on BackupTargetUnavailable {
    rethrow;
  } on TimeoutException {
    // A check that got no answer is a verdict, not a shrug: the upload would
    // hang on the same server.
    logger.w('The WebDAV collection check got no answer in time');
    return const BackupFolderCheck(SafFolderVerdict.unresponsive);
  } catch (error) {
    logger.w('The WebDAV collection check failed', error: error);
    return const BackupFolderCheck(SafFolderVerdict.unknown);
  }
}

/// Uploads [archive] into [target] as [fileName].
///
/// The same promise as [publishArchiveToSaf]: `<fileName>.partial` first, a
/// check that the collection holds every byte, and only then the rename that
/// makes it a backup.
///
/// Both halves of that are courtesies rather than conditions. A collection that
/// refuses the staged name, or answers `MOVE` with anything but a success, gets
/// the archive written straight under its final name.
///
/// The read-back is what decides, and it is deliberately not a single request:
/// a server that answers `PUT` with 201 and then hides the file — an indexer
/// behind a queue, a read path that is not the write path — would otherwise be
/// reported as a failed backup that in fact landed. Three looks with a pause,
/// then `HEAD`, then a `Depth: 1` listing of the collection by name. What the
/// failure carries is the trail: every request, its status, and what the
/// collection actually holds.
Future<Uri> publishArchiveToWebDav({
  required File archive,
  required Uri target,
  required String fileName,
}) async {
  final collection = _asCollection(target);

  final WebDavConfig config;
  try {
    config = await _configFor(collection);
  } on BackupTargetUnavailable catch (error) {
    // Nothing has been written yet, but "choose another folder" is advice a
    // WebDAV user cannot act on: say what is actually wrong with this task.
    throw BackupWriteFailed(
      detail:
          error.detail ??
          'No WebDAV collection matches the one this task targets',
    );
  }

  final auth = _authorizationHeader(config);
  final client = http.Client();

  final finalUri = collection.resolve(Uri.encodeComponent(fileName));
  final stagedUri = collection.resolve(
    Uri.encodeComponent('$fileName$partialArchiveSuffix'),
  );

  const binary = {'Content-Type': 'application/octet-stream'};

  // Every request made on the way, in order, with the status that came back.
  // A banner that says only "could not write" is what made the first round of
  // this take two days; this is the part that replaces the log.
  final trail = <String>[];

  // A status on its own is not enough. A server that answers `PUT` with 200 and
  // stores nothing puts its reason in the body, not in the code — Cloudreve
  // does exactly that, so the body has to be part of the trail.
  String stamp(String step, _Reply reply) {
    final body = reply.body.trim().replaceAll(RegExp(r'\s+'), ' ');
    final excerpt = body.isEmpty
        ? ''
        : ' "${body.length > 80 ? '${body.substring(0, 80)}…' : body}"';
    return '$step ${reply.statusCode}$excerpt';
  }

  String answer(_Reply reply) {
    final body = reply.body.trim();
    final excerpt = body.isEmpty
        ? ''
        : ' — ${body.length > 160 ? '${body.substring(0, 160)}…' : body}';
    return 'HTTP ${reply.statusCode}$excerpt';
  }

  // A local function, not a getter: getters cannot be declared in a body.
  String history() => trail.isEmpty ? '' : ' [${trail.join(', ')}]';

  Never refused(String stage, Uri uri, _Reply reply) {
    final text = '$stage ($uri): ${answer(reply)}${history()}';
    logger.w('WebDAV refused the backup: $text');
    throw BackupWriteFailed(detail: text);
  }

  Future<_Reply> send(
    String method,
    Uri uri, {
    Map<String, String>? headers,
    List<int>? body,
    File? fileBody,
    required String stage,
    Duration timeout = webDavProbeTimeout,
  }) async {
    try {
      return await _send(
        client,
        method,
        uri,
        auth,
        headers: headers,
        body: body,
        fileBody: fileBody,
        timeout: timeout,
      );
    } on BackupWriteFailed {
      rethrow;
    } on TimeoutException {
      throw BackupWriteFailed(
        detail: '$stage ($uri): the server stopped answering${history()}',
      );
    } catch (error) {
      // `package:http` reports a connection the server closed mid-body as its
      // own `ClientException`, not an `IOException`, and a body that never went
      // out is still a publish that failed at a named stage.
      throw BackupWriteFailed(detail: '$stage ($uri): $error${history()}');
    }
  }

  Future<void> discardStaged() async {
    try {
      final dropped = await _send(
        client,
        'DELETE',
        stagedUri,
        auth,
        timeout: webDavProbeTimeout,
      );
      trail.add(stamp('DELETE ${stagedUri.pathSegments.last}', dropped));
    } catch (error) {
      logger.w('Could not remove the half-written backup: $error');
    }
  }

  /// What the collection says it holds at [uri], or null when it says nothing
  /// is there. `-1` is "there, but the size was not reported".
  ///
  /// The pause is not politeness: a collection that indexes writes behind a
  /// queue (NAS gateways do) answers 404 to its own successful `PUT` for a
  /// moment, and reporting that as a lost backup would be wrong twice over.
  Future<int?> storedBytesAt(
    Uri uri, {
    int attempts = 3,
    bool trace = true,
    String stage = 'reading the backup back',
  }) async {
    final name = uri.pathSegments.isEmpty
        ? 'the collection'
        : uri.pathSegments.last;
    for (var attempt = 1; attempt <= attempts; attempt++) {
      if (attempt > 1) {
        await Future<void>.delayed(Duration(milliseconds: 500 * attempt));
      }
      final check = await send(
        'PROPFIND',
        uri,
        headers: _propFindHeaders,
        body: utf8.encode(_propFindBody),
        stage: stage,
      );
      if (trace) trail.add(stamp('PROPFIND #$attempt $name', check));
      if (check.isSuccess) {
        return int.tryParse(_xmlTag(check.body, 'getcontentlength') ?? '') ?? -1;
      }
      if (check.statusCode != 404) return null;
    }

    final head = await send('HEAD', uri, stage: stage);
    if (trace) trail.add(stamp('HEAD $name', head));
    if (head.isSuccess) {
      return int.tryParse(head.headers['content-length'] ?? '') ?? -1;
    }
    return null;
  }

  /// The read-back that decides the publish.
  Future<int?> readBackStoredBytes() => storedBytesAt(finalUri);

  /// Three uploads cheap enough to always be affordable, sized and named to
  /// separate the three things a server can be refusing: writes in general, the
  /// size, and the file name. Only runs once a real upload has failed to land,
  /// so a healthy collection never pays for it.
  Future<void> sizeLadder() async {
    final mark = DateTime.now().millisecondsSinceEpoch;
    final probes = <MapEntry<String, Uint8List>>[
      MapEntry('mweb-probe-64k-$mark', Uint8List(64 * 1024)),
      MapEntry('mweb-probe-64k-$mark.weblibre', Uint8List(64 * 1024)),
      MapEntry('mweb-probe-8m-$mark', Uint8List(8 * 1024 * 1024)),
    ];

    for (final probe in probes) {
      final uri = collection.resolve(Uri.encodeComponent(probe.key));
      final size = '${(probe.value.length / 1024).round()} KiB';
      try {
        final put = await send(
          'PUT',
          uri,
          headers: binary,
          body: probe.value,
          stage: 'uploading the $size probe',
          timeout: webDavTransferTimeout,
        );
        final stored = await storedBytesAt(
          uri,
          attempts: 2,
          trace: false,
          stage: 'reading the $size probe back',
        );
        final kept = stored == null
            ? 'accepted by PUT ${put.statusCode}, not stored'
            : 'stored, ${stored < 0 ? 'size unreported' : '$stored bytes'}';
        trail.add('probe ${probe.key} ($size): $kept');
        if (stored != null) {
          await send('DELETE', uri, stage: 'clearing a probe away');
        }
      } catch (error) {
        trail.add('probe ${probe.key} ($size): $error');
      }
    }
  }

  /// The names the collection shows, for a failure that has to explain itself.
  Future<String> collectionContents() async {
    final list = await send(
      'PROPFIND',
      collection,
      headers: const {
        'Depth': '1',
        'Content-Type': 'application/xml; charset=utf-8',
      },
      body: utf8.encode(_propFindBody),
      stage: 'listing the collection',
    );
    trail.add(stamp('PROPFIND collection', list));
    if (!list.isSuccess) return '(not listed)';

    final names = <String>[];
    for (final block in _multiStatusBlocks(list.body)) {
      final href = _xmlTag(block, 'href');
      if (href == null) continue;
      String name;
      try {
        name = collection.resolve(href).pathSegments.last;
      } catch (_) {
        continue;
      }
      if (name.isEmpty) continue;
      names.add(name);
      if (names.length == 6) break;
    }
    return names.isEmpty ? '(empty)' : names.join(', ');
  }

  try {
    var placed = false;

    final staged = await send(
      'PUT',
      stagedUri,
      headers: binary,
      fileBody: archive,
      stage: 'writing the backup',
      timeout: webDavTransferTimeout,
    );
    trail.add(stamp('PUT ${stagedUri.pathSegments.last}', staged));

    // A rename is only worth asking for when the name it would rename is
    // actually there. Cloudreve answers the staged `PUT` with 200 and keeps
    // nothing, and the `MOVE 404` that follows says less than this check does.
    final stagedThere = staged.isSuccess
        ? await storedBytesAt(stagedUri, attempts: 1, trace: false)
        : null;

    if (staged.isSuccess && stagedThere != null) {
      final moved = await send(
        'MOVE',
        stagedUri,
        headers: {'Destination': finalUri.toString(), 'Overwrite': 'T'},
        stage: 'renaming the backup',
      );
      trail.add(stamp('MOVE', moved));
      if (moved.isSuccess) {
        placed = true;
      } else {
        logger.w('WebDAV refused the rename: ${moved.statusCode}');
        await discardStaged();
      }
    } else if (staged.isSuccess) {
      trail.add('the staged name: PUT ${staged.statusCode}, and it is not there');
      await discardStaged();
    } else {
      logger.w('WebDAV refused the staged name: ${staged.statusCode}');
      await discardStaged();
    }

    if (!placed) {
      final direct = await send(
        'PUT',
        finalUri,
        headers: binary,
        fileBody: archive,
        stage: 'writing the backup under its final name',
        timeout: webDavTransferTimeout,
      );
      trail.add(stamp('PUT ${finalUri.pathSegments.last}', direct));
      if (!direct.isSuccess) refused('writing the backup', finalUri, direct);
      await discardStaged();
    }

    final expected = await archive.length();
    final stored = await readBackStoredBytes();
    if (stored == null) {
      await sizeLadder();
      final names = await collectionContents();
      throw BackupWriteFailed(
        detail:
            'reading the backup back ($finalUri): the collection does not '
            'show it; it holds $names${history()} — the server answered the '
            "upload with a success and kept nothing: check the WebDAV account's "
            'write permission and the storage policy\'s size and type limits',
      );
    }
    if (stored >= 0 && stored != expected) {
      logger.w('The collection holds $stored of $expected bytes');
      // A file that would fail its own unpack is worse than no file: it looks
      // like a backup and is not one.
      try {
        await _send(
          client,
          'DELETE',
          finalUri,
          auth,
          timeout: webDavProbeTimeout,
        );
      } catch (error) {
        logger.w('Could not remove the incomplete backup: $error');
      }
      throw BackupWriteFailed(
        fault: TreePublicationFault.truncated,
        detail:
            'The collection holds $stored of $expected bytes${history()}',
      );
    }

    return finalUri;
  } finally {
    client.close();
  }
}

/// Fetches the backup at [sourceUri] to [local], hands it to [use], and removes
/// the copy afterwards.
///
/// The inbound counterpart to [publishArchiveToWebDav], on the same bargain as
/// [withArchiveFromSaf]: what it writes is a decryptable copy of somebody's
/// whole profile, so it deletes it on the way out.
Future<T> withArchiveFromWebDav<T>({
  required Uri sourceUri,
  required File local,
  required Future<T> Function(File archive) use,
}) async {
  final config = await _configFor(sourceUri);
  final client = http.Client();
  try {
    final request = http.StreamedRequest('GET', sourceUri);
    request.headers['Authorization'] = _authorizationHeader(config)!;
    request.contentLength = 0;

    final pending = client.send(request);
    await request.sink.close();
    final response = await pending.timeout(webDavTransferTimeout);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      final text = await response.stream.bytesToString();
      _failStatus(response.statusCode, sourceUri, text);
    }

    final sink = local.openWrite();
    try {
      await response.stream.forEach(sink.add);
      await sink.flush();
    } finally {
      await sink.close();
    }

    return await use(local);
  } finally {
    client.close();
    try {
      if (await local.exists()) await local.delete();
    } catch (error) {
      logger.w('Could not remove the downloaded backup: $error');
    }
  }
}

/// Asks whichever destination [target] names whether it takes a backup.
Future<BackupFolderCheck> probeArchiveTarget(Uri target) => isWebDavTarget(target)
    ? probeWebDavTarget(target)
    : probeBackupTarget(target);

/// Publishes [archive] to whichever destination [target] names.
Future<Uri> publishArchive({
  required File archive,
  required Uri target,
  required String fileName,
}) => isWebDavTarget(target)
    ? publishArchiveToWebDav(
        archive: archive,
        target: target,
        fileName: fileName,
      )
    : publishArchiveToSaf(
        archive: archive,
        targetTree: target,
        fileName: fileName,
      );

/// Fetches the archive at [sourceUri] from whichever place it names.
Future<T> withArchiveFrom<T>({
  required Uri sourceUri,
  required File local,
  required Future<T> Function(File archive) use,
}) => isWebDavTarget(sourceUri)
    ? withArchiveFromWebDav(sourceUri: sourceUri, local: local, use: use)
    : withArchiveFromSaf(sourceUri: sourceUri, local: local, use: use);
