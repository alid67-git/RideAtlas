/// Bumped by hand on every push so the running build can be eyeballed on
/// screen (Chrome tabs / dev servers can otherwise silently serve stale JS).
const String kAppBuildLabel = 'v1.4.173 beta';

/// Shown once, in a dialog, the first time this build label is seen.
const String kAppBuildNoteTr =
    'Seyrek GPX (myTracks ~5 dk) gün mesafesi artık ~11 km’ye düşmez; gerçek sürüş sayılır.';

const String kAppBuildNoteEn =
    'Sparse GPX (myTracks ~5 min) day distance no longer collapses to ~11 km; real riding counts.';

/// Turkish when [languageCode] is `tr`, otherwise English (including `de`).
String localizedBuildNote(String languageCode) =>
    languageCode == 'tr' ? kAppBuildNoteTr : kAppBuildNoteEn;
