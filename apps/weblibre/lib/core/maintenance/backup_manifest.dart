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
 */
import 'package:copy_with_extension/copy_with_extension.dart';
import 'package:fast_equatable/fast_equatable.dart';
import 'package:json_annotation/json_annotation.dart';
import 'package:path/path.dart' as p;
import 'package:weblibre/core/asset_database.dart';
import 'package:weblibre/core/maintenance/participant_category.dart';
import 'package:weblibre/core/maintenance/push_transport_scrub.dart';
import 'package:weblibre/core/startup/models/json_read.dart';

part 'backup_manifest.g.dart';

/// Name of the manifest inside the archive root.
const backupManifestFileName = 'weblibre_backup.json';

/// Marker written into a *settings* archive's root.
///
/// The settings scope is not a manifest field: the manifest is generated code
/// in this tree, and a field added there needs `build_runner`, which CI does not
/// run. A one-key file at the archive root says the same thing to whoever reads
/// the archive back, and a full archive simply does not have it.
const settingsScopeFileName = 'weblibre_scope.json';

const settingsScopeValue = 'settings';

const backupManifestVersion = 1;

/// Directory inside the archive holding staged participant state.
///
/// Inside the archive on purpose: it is the only way state that lives outside
/// the profile directory can travel with a backup and be found again by the
/// restore of that same archive.
const participantStagingDirName = 'weblibre_participants';

/// What a backup deliberately leaves out.
///
/// This is the backup contract, not a size optimization, which is why it is not
/// configurable. Restore has to *recreate* these rather than assume the archive
/// carried them, and the manifest names them so a restored profile's gaps are
/// explainable instead of mysterious.
/// Const-constructible on purpose: [BackupExclusions.entries] is a `const` list
/// and is a default constructor argument, so no equality mixin can be added here.
@JsonSerializable()
class BackupExclusion {
  const BackupExclusion({
    required this.path,
    required this.reason,
    required this.recreatedOnRestore,
  });

  factory BackupExclusion.fromJson(Map<String, dynamic> json) =>
      _$BackupExclusionFromJson(json);

  /// Profile-relative path, POSIX-style.
  @JsonKey(fromJson: stringOrEmpty)
  final String path;

  @JsonKey(fromJson: stringOrEmpty)
  final String reason;

  /// Whether restore reproduces it, or the profile simply lives without it.
  @JsonKey(fromJson: _recreatedFromJson)
  final bool recreatedOnRestore;

  Map<String, dynamic> toJson() => _$BackupExclusionToJson(this);
}

/// The exclusion list.
///
/// A namespace rather than a value: the list is fixed by the backup contract, so
/// there is nothing to instantiate and nothing to configure.
// ignore: avoid_classes_with_only_static_members
abstract final class BackupExclusions {
  static const entries = [
    BackupExclusion(
      path: 'cache',
      reason: 'Gecko cache, regenerated on first run',
      recreatedOnRestore: true,
    ),
    // Siteless bulk, added after a profile holding a handful of bookmarks and
    // visits still archived 21 MB. None of it is what a backup is for: every
    // entry is either rebuilt by the browser on the next run or refetched by the
    // sites that want it, and together they were the whole of the archive's
    // size. What a restore must keep — bookmarks, history, passwords, cookies,
    // settings, add-ons — lives in `places.sqlite`, `logins.json`, `cookies`,
    // `prefs.js` and `extensions/`, none of which is listed here.
    BackupExclusion(
      path: 'favicons.sqlite',
      reason: 'Site icons, refetched as pages are opened',
      recreatedOnRestore: true,
    ),
    BackupExclusion(
      path: 'favicons.sqlite-wal',
      reason: 'Write-ahead log of the excluded icon store',
      recreatedOnRestore: true,
    ),
    BackupExclusion(
      path: 'favicons.sqlite-shm',
      reason: 'Shared-memory file of the excluded icon store',
      recreatedOnRestore: true,
    ),
    BackupExclusion(
      path: 'storage',
      reason: 'Per-origin localStorage and IndexedDB, refilled by the sites '
          'that need them (a site that keeps its login here asks for it again)',
      recreatedOnRestore: true,
    ),
    BackupExclusion(
      path: 'safebrowsing',
      reason: 'Downloaded safe-browsing and tracking-protection lists, '
          'fetched again on the next run',
      recreatedOnRestore: true,
    ),
    // Measured on a real archive instead of guessed (r12): of 35 MB staged, this
    // one directory was 12 MB — Mozilla's revocation filter (`crlite.filter`,
    // `data.safe.bin`) plus one `*.filter.delta` per day of updates. The browser
    // downloads it again as soon as it runs, and nothing in it was ever the
    // user's.
    BackupExclusion(
      path: 'security_state',
      reason: 'Certificate revocation filters, downloaded again on the next run',
      recreatedOnRestore: true,
    ),
    // Thumbnails of visited pages. The directory names itself: it exists so that
    // a backup can leave it out.
    BackupExclusion(
      path: 'no_backup',
      reason: 'Page thumbnails, recaptured when the pages are opened',
      recreatedOnRestore: true,
    ),
    // The small-web catalogue: 5 537 sites and their category memberships, the
    // rest fetched. Left out on the owner's call (r12) — the visits the same
    // database holds were accepted as lost. `bang.db` next to it is *not* here:
    // the same file carries the user's own bang rules and their history.
    BackupExclusion(
      path: 'databases/small_web.db',
      reason: 'Downloaded small-web catalogue, fetched again on demand',
      recreatedOnRestore: true,
    ),
    BackupExclusion(
      path: 'databases/small_web.db-wal',
      reason: 'Write-ahead log of the excluded small-web catalogue',
      recreatedOnRestore: true,
    ),
    BackupExclusion(
      path: 'databases/small_web.db-shm',
      reason: 'Shared-memory file of the excluded small-web catalogue',
      recreatedOnRestore: true,
    ),
    // Add-ons. The files are megabytes and reinstallable from the add-on store;
    // the database that lists them has to go with them, or a restored profile
    // would claim add-ons whose files are not there and show them as broken.
    BackupExclusion(
      path: 'extensions',
      reason: 'Add-on files, reinstalled from the add-on store',
      recreatedOnRestore: false,
    ),
    BackupExclusion(
      path: 'extensions.json',
      reason: 'Add-on database; without the files it names, it lies',
      recreatedOnRestore: false,
    ),
    BackupExclusion(
      path: 'sessionstore-backups',
      reason: 'Session restore snapshots, rewritten by the next run',
      recreatedOnRestore: true,
    ),
    BackupExclusion(
      path: 'startupCache',
      reason: 'Compiled startup scripts, regenerated on first run',
      recreatedOnRestore: true,
    ),
    BackupExclusion(
      path: 'shader-cache',
      reason: 'Compiled shaders, rebuilt by the graphics driver',
      recreatedOnRestore: true,
    ),
    BackupExclusion(
      path: 'datareporting',
      reason: 'Local telemetry state, belongs to the profile that produced it',
      recreatedOnRestore: true,
    ),
    BackupExclusion(
      path: 'crashes',
      reason: 'Crash reports of the source profile, worthless to a restored one',
      recreatedOnRestore: true,
    ),
    BackupExclusion(
      path: 'databases/quotes.db',
      reason: 'Read-only asset database, reseeded from the bundled asset',
      recreatedOnRestore: true,
    ),
    BackupExclusion(
      path: 'databases/sites.db',
      reason: 'Read-only asset database, reseeded from the bundled asset',
      recreatedOnRestore: true,
    ),
    // The stamps have to be named separately: `isExcluded` matches a path or a
    // directory prefix, and `databases/sites.db.asset` is neither of those
    // relative to `databases/sites.db`. Without these the archive would carry a
    // stamp for a database the same manifest declares excluded.
    BackupExclusion(
      path: 'databases/quotes.db$assetStampSuffix',
      reason: 'Install stamp for an excluded asset database',
      recreatedOnRestore: true,
    ),
    BackupExclusion(
      path: 'databases/sites.db$assetStampSuffix',
      reason: 'Install stamp for an excluded asset database',
      recreatedOnRestore: true,
    ),
    // The push transport identifies the profile it was made for, so it never
    // moves into another tree; restore strips it from older archives too. One
    // entry per file of `PushTransportPaths.connectorFiles`, for the same
    // reason as the stamps above (and a const list cannot loop over it).
    BackupExclusion(
      path: PushTransportPaths.connectorDatabase,
      reason: 'Push registrations and keys, made anew by the restored profile',
      recreatedOnRestore: true,
    ),
    BackupExclusion(
      path: '${PushTransportPaths.connectorDatabase}-journal',
      reason: 'Part of the excluded push registration database',
      recreatedOnRestore: true,
    ),
    BackupExclusion(
      path: '${PushTransportPaths.connectorDatabase}-wal',
      reason: 'Part of the excluded push registration database',
      recreatedOnRestore: true,
    ),
    BackupExclusion(
      path: '${PushTransportPaths.connectorDatabase}-shm',
      reason: 'Part of the excluded push registration database',
      recreatedOnRestore: true,
    ),
    BackupExclusion(
      path: PushTransportPaths.queuedMessages,
      reason:
          'Decrypted push messages not yet delivered by the profile that received them',
      recreatedOnRestore: false,
    ),
    BackupExclusion(
      path: PushTransportPaths.endpointResetMarker,
      reason: 'Local push state; restore writes its own',
      recreatedOnRestore: true,
    ),
    BackupExclusion(
      path: PushTransportPaths.transportUnknownMarker,
      reason: 'Local push state of an interrupted restore',
      recreatedOnRestore: false,
    ),
  ];

  /// The files a *settings* archive carries, Gecko-relative.
  ///
  /// This is an allow-list, not a trim of [entries]: what a settings restore
  /// writes over a live profile has to be small, restart-only, and free of
  /// per-device state. Bookmarks, history, logins, cookies, open tabs and
  /// per-site storage are deliberately absent — a settings archive moves the
  /// settings of a browser, not the browsing.
  ///
  /// `prefs.js` is the one that matters most: it holds every `about:config`
  /// value the user changed. `permissions.sqlite` carries per-site permission
  /// decisions (the exceptions a person made by hand cannot be re-derived).
  /// `search.json.mozlz4` and `handlers.json` are the engine and protocol
  /// choices, which also cannot be re-derived.
  static const settingsPaths = <String>{
    'prefs.js',
    'user.js',
    'permissions.sqlite',
    'permissions.sqlite-wal',
    'permissions.sqlite-shm',
    'handlers.json',
    'search.json.mozlz4',
    'search-metadata.json',
    'xulstore.json',
    'containers.json',
    'extension-preferences.json',
    'protections.sqlite',
  };

  /// Whether [relativePath] belongs in a settings archive.
  ///
  /// Files only, at the Gecko profile root: a directory of the same name is not
  /// a settings file, and `prefs.js` under `storage/` is someone else's.
  static bool isSettingsPath(String relativePath) {
    final rel = geckoRelative(relativePath);
    if (rel.contains('/')) return false;
    if (settingsPaths.contains(rel)) return true;
    // Search engine settings are one file per locale in some versions.
    return rel.startsWith('search') && rel.endsWith('.json.mozlz4');
  }

  /// Where the Gecko profile sits inside a profile directory.
  ///
  /// The backup source is the *profile directory* — the tree that also carries
  /// `metadata.json` and the participants' staging area — while every path in
  /// [entries] is relative to the Gecko profile itself (`places.sqlite`,
  /// `cache`, `storage`, …), which lives at `files/mozilla/<profileId>/`
  /// (pre-multi-profile builds: `mozilla/<profileId>/`).
  ///
  /// R7 matched the exclusions against the profile-directory path, so none of
  /// them ever matched: `files/mozilla/<id>/cache/…` is not `cache`. The archive
  /// kept every byte the exclusions were meant to drop, which is why 553 still
  /// wrote 21 MB for a handful of bookmarks.
  static final _geckoProfilePrefix = RegExp(
    r'^(?:files/mozilla|mozilla)/[^/]+/(.+)$',
  );

  /// [relativePath] as the Gecko profile sees it, or unchanged when it is not
  /// inside the Gecko profile.
  ///
  /// Both forms are what [isExcluded] tests, and the first path segment of the
  /// result is what a size report groups by.
  static String geckoRelative(String relativePath) {
    final normalized = p.posix.normalize(relativePath.replaceAll(r'\', '/'));
    return _geckoProfilePrefix.firstMatch(normalized)?.group(1) ?? normalized;
  }

  /// Whether [relativePath] (profile-directory-relative) is excluded.
  ///
  /// Matches a directory and everything under it, so `cache/x/y` goes with
  /// `cache`. Tested both as the profile directory sees it and as the Gecko
  /// profile sees it, because the archive holds one tree that contains the
  /// other. Comparison is on normalized POSIX paths because the manifest and
  /// the archive both speak that.
  static bool isExcluded(String relativePath) {
    for (final candidate in {
      p.posix.normalize(relativePath.replaceAll(r'\', '/')),
      geckoRelative(relativePath),
    }) {
      for (final exclusion in entries) {
        if (candidate == exclusion.path ||
            p.posix.isWithin(exclusion.path, candidate)) {
          return true;
        }
      }
    }

    return false;
  }
}

/// Describes an archive: what is in it, what is not, and what it came from.
///
/// Every field is tolerant on the way in. A manifest is read from a file the
/// user supplies, and a malformed one must degrade to a restore that explains
/// less — never to an exception on the startup path.
@CopyWith()
@JsonSerializable()
class BackupManifest with FastEquatable {
  BackupManifest({
    required this.profileId,
    required this.profileName,
    required this.createdAt,
    required this.sourceBytes,
    required this.entryCount,
    this.version = backupManifestVersion,
    this.exclusions = BackupExclusions.entries,
    List<String>? undeclaredCategories,
    List<String>? includedParticipantCategories,
    this.archiveSha256,
  }) : undeclaredCategories =
           undeclaredCategories ?? ParticipantCategory.archiveOmissions,
       includedParticipantCategories =
           includedParticipantCategories ?? ParticipantCategory.archiveContents;

  factory BackupManifest.fromJson(Map<String, dynamic> json) =>
      _$BackupManifestFromJson(json);

  @JsonKey(fromJson: _versionFromJson)
  final int version;

  @JsonKey(fromJson: stringOrEmpty)
  final String profileId;

  @JsonKey(fromJson: stringOrEmpty)
  final String profileName;

  /// Epoch when unreadable: a manifest with no usable date is still a manifest,
  /// and the date is the least load-bearing thing in it.
  @JsonKey(fromJson: _createdAtFromJson, toJson: _createdAtToJson)
  final DateTime createdAt;

  /// Bytes actually copied into the archive source, after exclusions.
  @JsonKey(fromJson: _countFromJson)
  final int sourceBytes;

  @JsonKey(fromJson: _countFromJson)
  final int entryCount;

  @JsonKey(fromJson: _exclusionsFromJson)
  final List<BackupExclusion> exclusions;

  /// Categories of profile-owned state that are *not* in the archive.
  ///
  /// Read back from the archive rather than re-derived, so a manifest written by
  /// another build describes the archive that build actually made. New archives
  /// default to [ParticipantCategory.archiveOmissions].
  @JsonKey(fromJson: stringList)
  final List<String> undeclaredCategories;

  /// State from outside the profile directory that participants put *into* the
  /// archive.
  ///
  /// Empty in archives written before participants shipped, and correctly so:
  /// those really did carry none of this.
  @JsonKey(fromJson: stringList)
  final List<String> includedParticipantCategories;

  /// Digest of the finished archive. Absent inside the archive itself — it
  /// cannot contain its own hash — and filled in by the operation's result.
  @JsonKey(includeIfNull: false, fromJson: stringOrNull)
  final String? archiveSha256;

  BackupManifest withDigest(String digest) => copyWith(archiveSha256: digest);

  Map<String, dynamic> toJson() => _$BackupManifestToJson(this);

  @override
  List<Object?> get hashParameters => [
    version,
    profileId,
    profileName,
    createdAt,
    sourceBytes,
    entryCount,
    exclusions,
    undeclaredCategories,
    includedParticipantCategories,
    archiveSha256,
  ];
}

int _versionFromJson(Object? value) => intOr(value, backupManifestVersion);

int _countFromJson(Object? value) => intOr(value, 0);

bool _recreatedFromJson(Object? value) => boolOr(value, false);

DateTime _createdAtFromJson(Object? value) =>
    dateTimeOrNull(value) ??
    DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

String _createdAtToJson(DateTime value) => value.toUtc().toIso8601String();

List<BackupExclusion> _exclusionsFromJson(Object? value) {
  if (value is! List) return const [];
  return value
      .whereType<Map<String, dynamic>>()
      .map(BackupExclusion.fromJson)
      .toList();
}
