/// How importing a category applies data from the backup file to local data.
enum UserDataImportMode {
  overwrite('直接覆盖'),
  merge('合并'),
  replace('整个替换');

  const UserDataImportMode(this.labelKey);

  final String labelKey;
}

/// Categories of user data that can be exported and imported independently.
enum UserDataCategory {
  settings(
    labelKey: '设置',
    importMode: UserDataImportMode.overwrite,
    defaultExport: true,
    defaultImport: true,
    containsCredentials: false,
  ),
  syncConfig(
    labelKey: 'WebDAV 同步设置',
    importMode: UserDataImportMode.overwrite,
    defaultExport: false,
    defaultImport: true,
    containsCredentials: true,
  ),
  localFavorites(
    labelKey: '本地收藏和全部标记',
    importMode: UserDataImportMode.merge,
    defaultExport: true,
    defaultImport: true,
    containsCredentials: false,
  ),
  history(
    labelKey: '历史记录和图片收藏',
    importMode: UserDataImportMode.merge,
    defaultExport: true,
    defaultImport: true,
    containsCredentials: false,
  ),
  accounts(
    labelKey: '账号登录',
    importMode: UserDataImportMode.overwrite,
    defaultExport: false,
    defaultImport: true,
    containsCredentials: true,
  ),
  comicSources(
    labelKey: '漫画源',
    importMode: UserDataImportMode.replace,
    defaultExport: true,
    defaultImport: true,
    containsCredentials: false,
  ),
  translationSettings(
    labelKey: '图片翻译设置',
    importMode: UserDataImportMode.overwrite,
    defaultExport: true,
    defaultImport: true,
    containsCredentials: false,
  ),
  translationKeys(
    labelKey: '图片翻译 API Key',
    importMode: UserDataImportMode.overwrite,
    defaultExport: false,
    defaultImport: true,
    containsCredentials: true,
  ),
  translatedPages(
    labelKey: '已翻译的页面',
    importMode: UserDataImportMode.merge,
    defaultExport: true,
    defaultImport: true,
    containsCredentials: false,
  ),
  downloads(
    labelKey: '下载内容',
    importMode: UserDataImportMode.replace,
    defaultExport: false,
    defaultImport: false,
    containsCredentials: false,
  );

  const UserDataCategory({
    required this.labelKey,
    required this.importMode,
    required this.defaultExport,
    required this.defaultImport,
    required this.containsCredentials,
  });

  final String labelKey;
  final UserDataImportMode importMode;
  final bool defaultExport;
  final bool defaultImport;
  final bool containsCredentials;

  /// Categories synced via WebDAV: keeps WebDAV credentials, translation API
  /// keys, translated pages, and downloads off the server.
  static const Set<UserDataCategory> webdavSyncCategories = {
    settings,
    localFavorites,
    history,
    accounts,
    comicSources,
    translationSettings,
  };

  /// Categories ticked by default in the manual export dialog.
  static Set<UserDataCategory> get defaultExportCategories => {
        for (final category in values)
          if (category.defaultExport) category,
      };

  /// Subset of [available] ticked by default in the manual import dialog.
  static Set<UserDataCategory> defaultImportCategories(
          Iterable<UserDataCategory> available) =>
      {
        for (final category in available)
          if (category.defaultImport) category,
      };

  /// Looks up a category by its manifest name, or null if unknown.
  static UserDataCategory? fromName(String name) {
    for (final category in values) {
      if (category.name == name) return category;
    }
    return null;
  }
}

const userDataManifestFile = 'manifest.json';
const userDataManifestVersion = 1;

Map<String, dynamic> encodeUserDataManifest(Set<UserDataCategory> categories) =>
    {
      'version': userDataManifestVersion,
      'categories': [
        for (final category in UserDataCategory.values)
          if (categories.contains(category)) category.name,
      ],
    };

/// Parses [json] written by [encodeUserDataManifest], returning null when
/// [json] is not a valid manifest.
Set<UserDataCategory>? parseUserDataManifest(Object? json) {
  if (json is! Map) return null;
  final raw = json['categories'];
  if (raw is! List) return null;
  final result = <UserDataCategory>{};
  for (final item in raw) {
    if (item is String) {
      final category = UserDataCategory.fromName(item);
      if (category != null) {
        result.add(category);
      }
    }
  }
  return result;
}
