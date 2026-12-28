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
 * along with this program. If not, see <http://www.gnu.org/licenses/>.
 */
import 'package:flutter_material_design_icons/flutter_material_design_icons.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:weblibre/core/maintenance/backup_archive_name.dart';
import 'package:weblibre/core/maintenance/webdav_archive_target.dart';
import 'package:weblibre/core/providers/format.dart';
import 'package:weblibre/core/routing/routes.dart';
import 'package:weblibre/core/webdav/webdav_config.dart';
import 'package:weblibre/features/user/domain/presentation/utils/backup_folder_picker.dart';
import 'package:weblibre/features/user/domain/providers.dart';
import 'package:weblibre/features/user/domain/providers/backup_directory.dart';
import 'package:weblibre/l10n/generated/app_localizations.dart';
import 'package:weblibre/presentation/widgets/failure_widget.dart';

class ProfileBackupListScreen extends HookConsumerWidget {
  final void Function(BuildContext context, Uri backupFileUri)?
  onBackupSelected;

  const ProfileBackupListScreen({super.key, this.onBackupSelected});

  Future<void> _handleSelection(BuildContext context, Uri backupFileUri) async {
    if (onBackupSelected != null) {
      onBackupSelected!(context, backupFileUri);
    } else {
      await RestoreProfileRoute(
        backupFileUri: backupFileUri.toString(),
      ).push(context);
    }
  }

  /// Lists what the WebDAV collection holds, and restores whatever is picked.
  ///
  /// Reached from the app bar rather than from the body: the body is about the
  /// folder. This screen is also the only place that turns a picked file into a
  /// restore, and it has to work with no folder set at all — the case the
  /// server exists for.
  Future<void> _browseWebDav(BuildContext context, WidgetRef ref) async {
    final config = await WebDavConfigStore().load();
    if (!context.mounted) return;
    if (config == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            _speaksChineseHere(context)
                ? '还没有配置 WebDAV 服务器'
                : 'No WebDAV server is set up yet',
          ),
        ),
      );
      return;
    }

    final chosen = await showDialog<Uri>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(
          _speaksChineseHere(dialogContext)
              ? '从 WebDAV 还原'
              : 'Restore from WebDAV',
        ),
        content: SizedBox(
          width: double.maxFinite,
          child: FutureBuilder<List<WebDavArchive>>(
            future: listWebDavArchives(config.directoryUri),
            builder: (context, snapshot) {
              if (snapshot.connectionState != ConnectionState.done) {
                return const Padding(
                  padding: EdgeInsets.symmetric(vertical: 24),
                  child: LinearProgressIndicator(),
                );
              }
              if (snapshot.hasError) {
                return Text(snapshot.error.toString());
              }
              final archives = snapshot.data ?? <WebDavArchive>[];
              if (archives.isEmpty) {
                return Text(
                  _speaksChineseHere(context)
                      ? '服务器上还没有备份'
                      : 'No backups on the server yet',
                );
              }
              return ListView.builder(
                shrinkWrap: true,
                itemCount: archives.length,
                itemBuilder: (context, index) {
                  final archive = archives[index];
                  final parsed = BackupArchiveName.tryParse(archive.name);
                  final format = ref.read(formatProvider.notifier);
                  final when = archive.modifiedAt;
                  return ListTile(
                    title: Text(parsed?.profileName ?? archive.name),
                    subtitle: Text(
                      [
                        if (when != null) format.fullDateTime(when),
                        if (archive.sizeBytes != null)
                          '${(archive.sizeBytes! / (1024 * 1024)).toStringAsFixed(1)} MB',
                      ].join(' · '),
                    ),
                    onTap: () => Navigator.of(dialogContext).pop(archive.uri),
                  );
                },
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(_speaksChineseHere(dialogContext) ? '取消' : 'Cancel'),
          ),
        ],
      ),
    );

    if (chosen != null && context.mounted) {
      await _handleSelection(context, chosen);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final dirUri = ref.watch(backupDirectoryUriProvider);
    final backupListAsync = ref.watch(backupListProvider);
    final l10n = AppLocalizations.of(context);

    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.user_backupsTitle),
        actions: [
          IconButton(
            icon: const Icon(MdiIcons.cloudOutline),
            tooltip: _speaksChineseHere(context)
                ? '从 WebDAV 还原'
                : 'Restore from WebDAV',
            onPressed: () => _browseWebDav(context, ref),
          ),
          IconButton(
            icon: const Icon(MdiIcons.folderCog),
            tooltip: l10n.user_changeBackupFolderTooltip,
            onPressed: () =>
                chooseBackupFolder(ref, migrateLegacyBackups: true),
          ),
        ],
      ),
      body: SafeArea(
        child: dirUri == null
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(32.0),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(MdiIcons.folderOpen, size: 64),
                      const SizedBox(height: 16),
                      Text(
                        l10n.user_chooseBackupFolderPrompt,
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        l10n.user_chooseBackupFolderHint,
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 24),
                      FilledButton.icon(
                        icon: const Icon(MdiIcons.folderPlus),
                        label: Text(l10n.user_chooseFolderButtonLabel),
                        onPressed: () =>
                            chooseBackupFolder(ref, migrateLegacyBackups: true),
                      ),
                    ],
                  ),
                ),
              )
            : backupListAsync.when(
                data: (backupList) {
                  if (backupList.isEmpty) {
                    return Center(child: Text(l10n.user_noBackupsFound));
                  }

                  return ListView.builder(
                    itemCount: backupList.length,
                    itemBuilder: (context, index) {
                      final file = backupList[index];
                      final parsed = BackupArchiveName.tryParse(file.name);

                      if (parsed != null) {
                        final profileName = parsed.profileName;
                        final dateTime = parsed.createdAt;

                        return ListTile(
                          key: ValueKey(file.uri),
                          title: Text(profileName),
                          subtitle: Text(
                            ref
                                .read(formatProvider.notifier)
                                .fullDateTime(dateTime),
                          ),
                          onTap: () =>
                              _handleSelection(context, Uri.parse(file.uri)),
                        );
                      } else {
                        return ListTile(
                          key: ValueKey(file.uri),
                          title: Text(file.name),
                          onTap: () =>
                              _handleSelection(context, Uri.parse(file.uri)),
                        );
                      }
                    },
                  );
                },
                error: (error, stackTrace) => FailureWidget(
                  title: l10n.user_loadBackupsFailedTitle,
                  exception: error,
                  onRetry: () {
                    ref.invalidate(backupListProvider);
                  },
                ),
                loading: () => const Center(child: CircularProgressIndicator()),
              ),
      ),
    );
  }
}

/// The two sentences this screen adds, in the two languages the app ships.
///
/// Not in the ARB set on purpose: those generate the checked-in
/// `l10n/generated` files, and nothing in the build regenerates them.
bool _speaksChineseHere(BuildContext context) =>
    Localizations.localeOf(context).languageCode == 'zh';
