# RideAtlas

GPX/KML rotalarını haritada gösteren ve detaylı analiz eden bir Flutter uygulaması. Tek kod tabanından mobil (Android/iOS), web ve masaüstü (Windows/macOS/Linux) hedeflenir.

## Canlı web sürümü

**https://alid67-git.github.io/RideAtlas/**

Tarayıcıdan açılır; kurulum gerekmez. İçe aktardığın GPX/KML dosyaları **o cihazın tarayıcısında** saklanır (GitHub’da değil). Telefon ve bilgisayar birbirini otomatik senkron etmez.

## iPhone (native)

İki Codemagic yolu (DayAtlas / MediaAtlas deseni), kök [`codemagic.yaml`](codemagic.yaml):

| Workflow | Ne yapar | Ne zaman |
| --- | --- | --- |
| `ios-testflight` | App Store imzası → TestFlight iç test | Kendi iPhone’una TestFlight ile kurmak |
| `ios-adhoc` | Ad Hoc IPA → GitHub Release + Safari OTA | TestFlight daveti gelmiyorsa (DayAtlas’ta kullandığımız yol) |

- Bundle ID: `com.rideatlas.rideatlas`
- İmza: ASC entegrasyonu adı `Codemagic` + env group `code-signing` (`CERTIFICATE_PRIVATE_KEY`, Ad Hoc için ayrıca `GH_PAT`)

### Ad Hoc kurulum (TestFlight’ta uygulama görünmezse)

1. Codemagic → RideAtlas → **Start new build** → workflow **`ios-adhoc`** → branch `main`
2. Bitince iPhone **Safari**: https://alid67-git.github.io/RideAtlas/install-adhoc.html → **RideAtlas’ı Yükle**
3. Gerekirse: Ayarlar → Genel → VPN ve Cihaz Yönetimi → profiline güven
4. Kayıt için: Ayarlar → RideAtlas → Konum → **Her zaman**

Telefon UDID’i DayAtlas’takiyle aynı varsayılan (`REGISTER_DEVICE_UDID`); başka cihaz için Codemagic env ile değiştir.

### TestFlight (iç test, davet maili yok)

1. Codemagic → RideAtlas → **Start new build** → workflow **`ios-testflight`** → branch `main`
2. iPhone’da **TestFlight**, geliştirici hesabındaki Apple kimliğiyle aç
3. RideAtlas listede görünür → **Yükle**. Harici beta incelemesi ve davet maili yok.

İşlenmiş bir derleme TestFlight’ta yoksa: App Store Connect → TestFlight → Dahili test → kendinizi ekleyin ve “yeni derlemeleri otomatik dağıt” açık olsun.

Mac / Xcode şart değil.

### Apple CarPlay

CarPlay ekranı (`ios/Runner/CarPlaySceneDelegate.swift`) Apple’ın **Driving Task** kategorisini kullanır: kaydı başlat, duraklat/devam et, bitir ve kaydet; mesafe, süre ve rakım. Bu kategoride harita yoktur ve değerler en sık 10 saniyede bir yenilenir.

Apple izni olmadan imzalama bozulmasın diye CarPlay varsayılan olarak kapalıdır. Açmak için:

1. Hesap sahibi olarak https://developer.apple.com/carplay/ adresinden **CarPlay Driving Task** iznini iste.
2. Onay gelince Certificates, IDs & Profiles → Identifiers → `com.rideatlas.rideatlas` → CarPlay Driving Task’ı etkinleştir.
3. Eski `com.rideatlas.rideatlas` App Store profilini sil (Codemagic eski profili yeniden kullanır). Ad Hoc profili zaten her derlemede yenilenir.
4. Codemagic’te `ios-testflight` veya `ios-adhoc` çalıştır. `ios/enable_carplay.py` izni profilde görünce CarPlay’i açar; logda `CarPlay enabled for this build.` yazar.

Sideloadly ile kurarken `ios-adhoc` IPA’sını **Normal Install** moduyla yükle; bu mod imzayı değiştirmez. Varsayılan Apple ID ile yeniden imzalama CarPlay iznini düşürebilir. Telefonun UDID’si Ad Hoc profilinde kayıtlı olmalı.

## Özellikler

- `.gpx`, `.kml` ve `.kmz` dosyası içe aktarma ve cihazda saklama
- Rotayı haritada kırmızı çizgi olarak gösterme, başlangıç/bitiş işaretçileri ve waypoint'ler
- Birden fazla rota için liste ekranı (yeniden adlandırma, silme)
- Sekmeli analiz: mesafe, süre, yükseklik profili, geçilen ülkeler, molalar, günlük hava
- Rotayı GPX, KML veya KMZ olarak paylaşma

## Yan uygulama: GoPro Remote

`gopro_remote/` — Android-only Open GoPro BLE kumandası (HERO10–13 Black). RideAtlas’tan bağımsız; ileride modül olarak bağlanacak. Ayrıntı: [`gopro_remote/README.md`](gopro_remote/README.md).

## Geliştirme

```bash
flutter pub get
flutter run -d chrome --web-port=8080
flutter analyze
flutter test
```

Windows’ta hızlı başlatma: `run_dev_web.bat` (Chrome, port 8080, hot reload).

Release web derlemesi: `build_web.bat` → `run_web.bat`

Release Android APK (yerel, push’suz test için): `build_apk.bat`  
Çıktı: `build/app/outputs/flutter-apk/app-release.apk` — telefona kopyala veya `adb install -r` ile kur.

Flutter SDK beklenen konum: `C:\src\flutter` (yoksa [Flutter kurulum](https://docs.flutter.dev/get-started/install/windows) + Android Studio/SDK gerekir).

**Not (Windows):** Proje Google Drive / OneDrive senkron klasöründeyse Flutter sıkça `arb-dir` / `.plugin_symlinks` yazma hatası verir. Yerel derleme için repo’yu `C:\src\RideAtlas` gibi senkron dışı bir yola klonlayın.

## Sürüm / iş akışı (kısa)

- Her kullanıcıya görünen push’ta `build_info.dart` + `changelog.dart` güncelle.
- CI/toolchain yükseltmelerini **tek commit**te topla; ürün sürümünü sadece altyapı için şişirme.
- `main`’e mümkünse squash merge.
- GPS/UI’da önce hipotez, tek değişiklik, sonra doğrula.

## GitHub Pages (ilk kurulum)

Repo ayarlarında bir kez (Flutter web `gh-pages` dalına yayınlanır):

1. **Settings → Pages**
2. **Build and deployment → Source:** Deploy from a branch
3. **Branch:** `gh-pages` / folder `/` (root) → Save
4. `main`’e her push’ta workflow siteyi yeniden derleyip `gh-pages`’e yazar

> Source olarak “GitHub Actions” değil **`gh-pages` dalı** seçilmeli. `main` kökü
> yalnızca README’yi Jekyll ile gösterir; asıl uygulama `gh-pages` üzerindedir.

## Klasör yapısı

```
lib/
  models/         # TrackPoint, Waypoint, GpxRoute veri modelleri
  services/       # GPX/KML ayrıştırma, coğrafya, hava, istatistik
  repositories/   # Rotaların kalıcı depolanması (Hive)
  screens/        # Rota listesi, harita ve analiz ekranları
  widgets/        # Paylaşılan küçük bileşenler
```
