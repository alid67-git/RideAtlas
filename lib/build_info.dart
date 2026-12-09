/// Bumped by hand on every push so the running build can be eyeballed on
/// screen (Chrome tabs / dev servers can otherwise silently serve stale JS).
const String kAppBuildLabel = 'v1.4.176 beta';

/// Shown once, in a dialog, the first time this build label is seen.
const String kAppBuildNoteTr =
    'TestFlight yüklemesi için benzersiz iOS build numarası; tekrar Codemagic → TestFlight.';

const String kAppBuildNoteEn =
    'Unique iOS build number for TestFlight upload; re-run Codemagic → TestFlight.';

/// Turkish when [languageCode] is `tr`, otherwise English (including `de`).
String localizedBuildNote(String languageCode) =>
    languageCode == 'tr' ? kAppBuildNoteTr : kAppBuildNoteEn;
