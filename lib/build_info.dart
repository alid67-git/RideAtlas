/// Bumped by hand on every push so the running build can be eyeballed on
/// screen (Chrome tabs / dev servers can otherwise silently serve stale JS).
const String kAppBuildLabel = 'v1.4.177 beta';

/// Shown once, in a dialog, the first time this build label is seen.
const String kAppBuildNoteTr =
    'iPhone Ad Hoc kurulum (DayAtlas yolu): Codemagic ios-adhoc → Safari ile yükle.';

const String kAppBuildNoteEn =
    'iPhone Ad Hoc install (DayAtlas path): Codemagic ios-adhoc → install via Safari.';

/// Turkish when [languageCode] is `tr`, otherwise English (including `de`).
String localizedBuildNote(String languageCode) =>
    languageCode == 'tr' ? kAppBuildNoteTr : kAppBuildNoteEn;
