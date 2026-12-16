/// Bumped by hand on every push so the running build can be eyeballed on
/// screen (Chrome tabs / dev servers can otherwise silently serve stale JS).
const String kAppBuildLabel = 'v1.4.180 beta';

/// Shown once, in a dialog, the first time this build label is seen.
const String kAppBuildNoteTr =
    'iPhone TestFlight yeniden açık: şifreleme beyanı eklendi, yeni derleme TestFlight’a gidebilir.';

const String kAppBuildNoteEn =
    'iPhone TestFlight is on again: encryption is declared so a new build can go to TestFlight.';

/// Turkish when [languageCode] is `tr`, otherwise English (including `de`).
String localizedBuildNote(String languageCode) =>
    languageCode == 'tr' ? kAppBuildNoteTr : kAppBuildNoteEn;
