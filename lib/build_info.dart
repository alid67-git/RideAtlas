/// Bumped by hand on every push so the running build can be eyeballed on
/// screen (Chrome tabs / dev servers can otherwise silently serve stale JS).
const String kAppBuildLabel = 'v1.4.175 beta';

/// Shown once, in a dialog, the first time this build label is seen.
const String kAppBuildNoteTr =
    'iPhone artık MediaAtlas gibi native TestFlight uygulaması: ekran kilitliyken kayıt için Konum → Her zaman.';

const String kAppBuildNoteEn =
    'iPhone is now a native TestFlight app like MediaAtlas: use Location → Always so recording continues with the screen locked.';

/// Turkish when [languageCode] is `tr`, otherwise English (including `de`).
String localizedBuildNote(String languageCode) =>
    languageCode == 'tr' ? kAppBuildNoteTr : kAppBuildNoteEn;
