/// Bumped by hand on every push so the running build can be eyeballed on
/// screen (Chrome tabs / dev servers can otherwise silently serve stale JS).
const String kAppBuildLabel = 'v1.4.178 beta';

/// Shown once, in a dialog, the first time this build label is seen.
const String kAppBuildNoteTr =
    'iPhone kayıt: ekran kilitliyken iz artık native GPS tamponunda tutulur (Android gibi).';

const String kAppBuildNoteEn =
    'iPhone recording: the track is now buffered in a native GPS store while the screen is locked (like Android).';

/// Turkish when [languageCode] is `tr`, otherwise English (including `de`).
String localizedBuildNote(String languageCode) =>
    languageCode == 'tr' ? kAppBuildNoteTr : kAppBuildNoteEn;
