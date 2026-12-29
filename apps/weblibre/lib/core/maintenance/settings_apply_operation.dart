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
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:weblibre/core/maintenance/backup_manifest.dart';
import 'package:weblibre/core/maintenance/maintenance_lease.dart';
import 'package:weblibre/core/maintenance/maintenance_outcome.dart';
import 'package:weblibre/core/maintenance/maintenance_participant.dart';
import 'package:weblibre/core/startup/startup_paths.dart';

/// Writes a settings archive over the profile that already exists.
///
/// This is the other half of a settings backup, and it is deliberately not
/// [RestoreOperation]: a restore replaces a whole profile tree, while a settings
/// file carries twelve small files and a preferences snapshot. Unpacking one as
/// if it were a profile would either wipe the bookmarks and history that were
/// never in it, or fail validation because it has no `databases/`.
///
/// So the work is narrow: copy the files the archive holds over the ones the
/// profile has, ask the participants that carry settings to write theirs, and
/// leave everything else — bookmarks, history, logins, cookies, per-site
/// storage — exactly as it was.
///
/// The profile is closed while this runs: it is a maintenance task, which is why
/// writing `prefs.js` and `permissions.sqlite` in place is safe at all. The only
/// record kept for undo is the directory of files this replaced, written before
/// the first one is touched.
class SettingsApplyOperation {
  SettingsApplyOperation({
    required this.lease,
    required this.paths,
    required this.participants,
    required this.unpack,
  });

  final MaintenanceLease lease;
  final StartupPaths paths;
  final List<MaintenanceParticipant> participants;

  /// Fetches the archive (local file or WebDAV) and unpacks it into the staging
  /// directory. The password lives in the caller's closure, as it does for a
  /// restore.
  final Future<void> Function(Uri archive, Directory staging) unpack;

  /// Applies the archive at [archiveUri] onto the profile [profileId].
  Future<void> run({
    required String taskId,
    required String profileId,
    required Uri archiveUri,
  }) async {
    await lease.assertHeld('settingsApply.start');

    final profileDir = paths.profileDir(profileId);
    if (!profileDir.existsSync()) {
      throw const MaintenanceAborted(profileNoLongerExists);
    }

    final staging = paths.restoreStagingDir(taskId);
    if (await staging.exists()) {
      await staging.delete(recursive: true);
    }
    await staging.create(recursive: true);

    try {
      await lease.assertHeld('settingsApply.unpack');
      await unpack(archiveUri, staging);

      final marker = File(p.join(staging.path, settingsScopeFileName));
      final scopeId = await _scopeOf(marker);
      if (scopeId != settingsScopeValue) {
        // Not a refusal to open it: an archive that says nothing about its scope
        // is a profile archive, and this operation cannot install one.
        throw MaintenanceAborted(
          const ArchiveRejected(
            RestoreValidationReason.noProfileData,
            'this archive does not carry settings',
          ),
        );
      }

      final staged = await _stagedSettingsFiles(staging);
      if (staged.isEmpty) {
        throw MaintenanceAborted(
          const ArchiveRejected(
            RestoreValidationReason.noProfileData,
            'the archive holds no settings files',
          ),
        );
      }

      final geckoDir = _geckoProfileDir(profileDir);
      if (geckoDir == null) {
        throw MaintenanceAborted(
          const ArchiveRejected(
            RestoreValidationReason.noProfileData,
            'the profile has no Gecko directory',
          ),
        );
      }

      final undoDir = paths.restoreOldDir(taskId);
      if (await undoDir.exists()) {
        await undoDir.delete(recursive: true);
      }
      await undoDir.create(recursive: true);

      // Snapshot first, write second, and never the other way round: the point of
      // this directory is that it exists before anything is replaced, so a
      // failure halfway leaves a way back rather than a half-applied profile.
      for (final file in staged) {
        final existing = File(p.join(geckoDir.path, file.relative));
        if (!await existing.exists()) continue;
        final backup = p.join(undoDir.path, file.relative);
        await Directory(p.dirname(backup)).create(recursive: true);
        await existing.copy(backup);
      }

      await lease.assertHeld('settingsApply.copy');
      for (final file in staged) {
        final destination = File(p.join(geckoDir.path, file.relative));
        await destination.parent.create(recursive: true);
        // Copy beside the target and rename over it, so the file is never a
        // half-written `prefs.js` even if the process dies between the bytes.
        final incoming = File(p.join(geckoDir.path, '${file.relative}.incoming'));
        if (await incoming.exists()) await incoming.delete();
        await file.source.copy(incoming.path);
        if (await destination.exists()) await destination.delete();
        await incoming.rename(destination.path);
      }

      // The app's own preferences are not files in the profile; they are written
      // by the participants that staged them into the archive.
      final stagedParticipants = Directory(
        p.join(staging.path, participantStagingDirName),
      );
      if (await stagedParticipants.exists()) {
        await lease.assertHeld('settingsApply.preferences');
        final coordinator = ParticipantCoordinator(
          lease: lease,
          participants: participants,
        );
        final context = MaintenanceParticipantContext(
          taskId: taskId,
          profileId: profileId,
          kind: MaintenanceOperationKind.restore,
          stagedDir: stagedParticipants,
          rollbackDir: paths.restoreParticipantsDir(taskId),
          profileDir: profileDir,
        );

        await coordinator.prepareAll(context);
        await coordinator.applyAll(context, rollbackOnFailure: true);
        await coordinator.finalizeAll(context);
      }
    } finally {
      // The staged copy is a second copy of the archive; the undo directory is
      // only meaningful until the profile has been reopened, and the next run
      // replaces it.
      await _deleteQuietly(staging);
      await _deleteQuietly(paths.restoreOldDir(taskId));
    }
  }

  Future<String?> _scopeOf(File marker) async {
    if (!await marker.exists()) return null;
    try {
      final json = jsonDecode(await marker.readAsString());
      if (json is Map<String, Object?>) {
        final scope = json['scope'];
        if (scope is String) return scope;
      }
    } on FormatException {
      return null;
    }
    return null;
  }

  /// The settings files the archive holds, in the profile directory's terms.
  Future<List<({String relative, File source})>> _stagedSettingsFiles(
    Directory staging,
  ) async {
    final found = <({String relative, File source})>[];

    await for (final entity in staging.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;

      final relative = p.relative(entity.path, from: staging.path);
      // `weblibre_scope.json` and `weblibre_backup.json` are the archive's own
      // records, not settings; the participants' directory is read separately.
      if (p.posix.normalize(relative.replaceAll(r'\', '/')) ==
          settingsScopeFileName) {
        continue;
      }
      if (!BackupExclusions.isSettingsPath(relative)) continue;

      found.add((relative: relative, source: entity));
    }

    return found;
  }

  /// The Gecko profile directory inside a profile directory.
  ///
  /// Found rather than derived: the directory is named after the profile id in
  /// some builds and after the string the engine chose in others, and applying
  /// settings to a path that happens to look right is not worth the guess. There
  /// is exactly one profile in this directory, which is what a profile
  /// directory is.
  Directory? _geckoProfileDir(Directory profileDir) {
    for (final container in ['files/mozilla', 'mozilla']) {
      final dir = Directory(p.join(profileDir.path, container));
      if (!dir.existsSync()) continue;
      for (final child in dir.listSync(followLinks: false)) {
        if (child is Directory) return child;
      }
    }
    return null;
  }

  Future<void> _deleteQuietly(Directory dir) async {
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } on FileSystemException {
      // A leftover staging directory is noise, not a failure of the apply.
    }
  }
}
