/// Bumped by hand on every push so the running build can be eyeballed on
/// screen (Chrome tabs / dev servers can otherwise silently serve stale JS).
const String kAppBuildLabel = 'v1.4.181 beta';

/// Shown once, in a dialog, the first time this build label is seen.
const String kAppBuildNoteTr =
    'TestFlight: her yükleme yeni bir build numarası kullanır; aynı numara artık reddedilmez.';

const String kAppBuildNoteEn =
    'TestFlight: each upload uses a new build number, so App Store Connect no longer rejects it as already used.';

/// Turkish when [languageCode] is `tr`, otherwise English (including `de`).
String localizedBuildNote(String languageCode) =>
    languageCode == 'tr' ? kAppBuildNoteTr : kAppBuildNoteEn;
