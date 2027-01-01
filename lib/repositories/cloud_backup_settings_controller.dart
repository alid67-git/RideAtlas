import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';

const _metaBoxName = 'rideatlas_meta';
const _enabledKey = 'icloud_backup_enabled';

/// Whether iCloud backup of routes (GPX + stats, no photos/videos) is turned
/// on - iOS only, see CloudBackupService. Off by default: this is new
/// behavior that starts moving the rider's data to a new place, so it's
/// something to opt into rather than something that silently starts
/// happening on update.
class CloudBackupSettingsController extends ChangeNotifier {
  bool _enabled = false;

  bool get enabled => _enabled;

  Future<void> load() async {
    final box = await Hive.openBox<String>(_metaBoxName);
    _enabled = box.get(_enabledKey) == 'true';
    notifyListeners();
  }

  Future<void> setEnabled(bool value) async {
    _enabled = value;
    notifyListeners();
    final box = await Hive.openBox<String>(_metaBoxName);
    await box.put(_enabledKey, value.toString());
  }
}
