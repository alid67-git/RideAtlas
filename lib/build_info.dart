/// Bumped by hand on every push so the running build can be eyeballed on
/// screen (Chrome tabs / dev servers can otherwise silently serve stale JS).
const String kAppBuildLabel = 'v1.4.179 beta';

/// Shown once, in a dialog, the first time this build label is seen.
const String kAppBuildNoteTr =
    'Atlas Hub iPhone: RideAtlas artık rideatlas:// ile native uygulamayı açar.';

const String kAppBuildNoteEn =
    'Atlas Hub on iPhone: RideAtlas now opens via the rideatlas:// URL scheme.';

/// Turkish when [languageCode] is `tr`, otherwise English (including `de`).
String localizedBuildNote(String languageCode) =>
    languageCode == 'tr' ? kAppBuildNoteTr : kAppBuildNoteEn;
