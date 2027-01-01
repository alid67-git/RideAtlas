/// Bumped by hand on every push so the running build can be eyeballed on
/// screen (Chrome tabs / dev servers can otherwise silently serve stale JS).
const String kAppBuildLabel = 'v1.4.182 beta';

/// Shown once, in a dialog, the first time this build label is seen.
const String kAppBuildNoteTr =
    'Günlük yedek iCloud Drive, Google Drive veya ikisine birden yazılabilir. iPhone’da klasör Dosyalar’dan seçilir.';

const String kAppBuildNoteEn =
    'Daily backup can write to iCloud Drive, Google Drive, or both. On iPhone the folder is chosen in Files.';

/// Turkish when [languageCode] is `tr`, otherwise English (including `de`).
String localizedBuildNote(String languageCode) =>
    languageCode == 'tr' ? kAppBuildNoteTr : kAppBuildNoteEn;
