# MacCharge

Kleines, schwebendes Widget für macOS, das Systemwerte anzeigt und das Laden des MacBooks über eine **Refoss-Smart-Steckdose** steuert, standardmäßig zwischen **20 %** und **85 %**. Die App ist komplett kostenlos: keine Cloud, kein Abo, kein Apple-Entwicklerkonto.

<img src="docs/1-splash.png" width="300" alt="Startbildschirm"> <img src="docs/2-dashboard.png" width="300" alt="Dashboard"> <img src="docs/3-akku-kritisch.png" width="300" alt="Akku kritisch">

**Leisten-Darstellung** (flach & breit, z. B. oben am Zweitbildschirm):

<img src="docs/4-leiste.png" alt="Leiste">

**Power-Widget** (separat verschiebbar):

<img src="docs/5-power-widget.png" alt="Power-Widget">

## Funktionen

| Bereich | Was passiert |
|---|---|
| **Start** | Dunkelgrauer Startbildschirm mit Logo und Versionsnummer, danach wechselt die Ansicht zum Dashboard. |
| **Akku** | Farbstufen: ab 40 % grün, darunter orange, unter 20 % rot. Ab **15 %** ohne Laden blinkt im Akkufeld ein rotes **⚠️ LADEN**. Außerdem: Ladestand, Lade-/Entladeleistung (W), Restzeit, Temperatur, Zustand (%), Ladezyklen und ein Balken mit Markierungen für beide Ladegrenzen. |
| **CPU / GPU / RAM** | Aktuelle Auslastung mit Balkendiagramm der letzten ~50 Sekunden. Jeder Balken ist eingefärbt: grün = normal, orange = hoch (ab 70 %), rot = kritisch (ab 90 %). Die Grenzen sind einstellbar. |
| **Akkuverlauf 24 h** | Kurve des Ladestands mit Zielbereich und den Schaltpunkten der Steckdose (▲ Ein, ▼ Aus). Bleibt bei Neustarts erhalten. So siehst du, ob die Automatik sauber zwischen den Grenzen pendelt. |
| **Netzteil** | Nennleistung und tatsächliche Aufnahme, z. B. „Netzteil 96 W · liefert 45 W“. Arbeitet das Netzteil am Limit (≥ 95 %), wird die Anzeige orange. |
| **Darstellung** | **Hochformat** (Widget) oder **Leiste** (1010 × 64 pt), umschaltbar unter Einstellungen → Allgemein oder per Rechtsklick. Jede Darstellung merkt sich ihre eigene Position. |
| **Thermik** | Thermischer Zustand von macOS (Normal / Erhöht / Hoch / Kritisch). |
| **Ladesteuerung** | Bei ≥ Obergrenze wird die Steckdose **AUS** geschaltet, bei ≤ Untergrenze **EIN**. Dazwischen wird nicht geschaltet (Hysterese). Ob der Befehl gewirkt hat, prüft die App am Netzteilsignal des Macs. Schlägt das fehl, versucht sie es bis zu 3-mal erneut. |
| **Herunterfahren & Ruhezustand** | Läuft Netzbetrieb, schaltet MacCharge die Steckdose vor dem Herunterfahren, Neustart oder Abmelden ab. Im Ruhezustand ebenfalls, aber nur, wenn der Akku über der unteren Grenze liegt. Nach dem Aufwachen prüft die Automatik sofort neu. Beides lässt sich unter Einstellungen → Laden abschalten. |
| **Eigener Ausschalt-Kurzbefehl** | Optional (Einstellungen → Laden): ein eigener Umschalt-Kurzbefehl, z. B. „MacCharge ausschalten“. MacCharge führt ihn beim Ausschalten, Neustart und Abmelden statt des normalen Kurzbefehls aus, **nur wenn gerade Netzbetrieb läuft**. So lässt sich zusätzlich ein Signal für eine Home-Automation setzen (z. B. Studiolicht 1 Minute später aus). |
| **HomeKit-Sensor „Mac aktiv“** | MacCharge erscheint in HomeKit als Belegungssensor: **belegt**, solange MacCharge läuft, **nicht belegt** nur beim Ausschalten (vor dem Ausschalten gemeldet) sowie optional im Ruhezustand. Abmelden und Neustart ändern den Status nicht. Damit lassen sich Automationen bauen, z. B. in Controller für HomeKit: Studiolicht 1 Minute später aus. Ohne Zusatzhardware, eine Home-Steuerzentrale ist aber nötig. |
| **Power-Widget** | Ein zweites, separat verschiebbares Mini-Widget mit **Auswerfen** (alle externen Platten, USB-Sticks, SD-Karten und Disk-Images mit einem Klick – Netzlaufwerke/NAS werden nie ausgeworfen; die Zahl zeigt, wie viele angeschlossen sind) sowie **Aus, Neustart, Abmelden, Ruhe**. Zuerst wird die Steckdose abgeschaltet, erst danach führt MacCharge den macOS-Befehl aus. Zum Schutz vor Versehen muss man zweimal klicken („Sicher?“); das lässt sich abschalten. |
| **Manuell** | Die Buttons *Ein*, *Aus* und *100 %* (einmalig voll laden). Manuelles Schalten pausiert die Automatik für 30 Minuten. |
| **Warnungen ‼️** | Bei Überlastung färbt sich der betroffene Bereich rot und zeigt ‼️. Das gilt für CPU, GPU, RAM, Akkutemperatur, Thermik und Steckdose. Die Schwellwerte lassen sich einstellen. |
| **Fenster** | Liegt standardmäßig im **Hintergrund** auf dem Schreibtisch, hinter allen anderen Fenstern, wie ein Desktop-Widget. Alternativ „Normal“ oder „Immer im Vordergrund“ (Einstellungen → Allgemein → Ebene). Lässt sich frei auf alle angeschlossenen Bildschirme ziehen. Die Position wird gespeichert. Wird ein Monitor abgesteckt, holt die App das Widget automatisch auf den Hauptbildschirm. |
| **Autostart** | Die App startet beim Anmelden automatisch. Das lässt sich in den Einstellungen abschalten. |
| **Updates** | Die App prüft beim Start und danach alle 6 Stunden auf GitHub, ob es eine neue Version gibt. Unter Einstellungen → Updates installierst du sie mit **„Jetzt aktualisieren & neu starten“**. |

Bedienung: Rechtsklick aufs Widget oder Klick auf das Menüleisten-Symbol (⚡︎ + Akkustand) öffnet Einstellungen, Ausblenden, Position zurücksetzen und Beenden.

## Installation

1. Unter [Releases](../../releases) die Datei `MacCharge-x.y.z.zip` herunterladen und entpacken.
2. `MacCharge.app` in den Ordner **Programme** ziehen. Das ist nötig, damit Updates funktionieren.
3. **Beim ersten Start:** Rechtsklick auf die App → **Öffnen** → **Öffnen**. Die App ist nur ad-hoc signiert, weil eine Apple-Notarisierung 99 €/Jahr kostet. Unter macOS 15 und neuer geht es stattdessen über *Systemeinstellungen → Datenschutz & Sicherheit → „Dennoch öffnen“*.

Voraussetzung: macOS 13 (Ventura) oder neuer, Apple Silicon oder Intel.

## Steckdose einrichten

### Variante A: Apple Home über Kurzbefehle (Standard, empfohlen für HomeKit-Modelle)

Funktioniert mit jeder Steckdose, die in der Home-App eingebunden ist. Es gibt zwei Möglichkeiten, wählbar unter Einstellungen → Steckdose:

**Ein Kurzbefehl (Umschalten), Standard**
1. In der App **Kurzbefehle** einen Kurzbefehl **„MacCharge“** anlegen: Aktion *Zuhause steuern* → Steckdose → *Umschalten*.
2. MacCharge erkennt am Netzteil des Macs, ob gerade Strom fließt, und führt den Kurzbefehl nur aus, wenn wirklich umgeschaltet werden muss.
3. Schlägt ein Schaltvorgang fehl (z. B. Ladekabel abgezogen), schaltet MacCharge **nicht** wiederholt hin und her. Die Automatik pausiert, bis sich das Netzteilsignal ändert oder du auf *Fortsetzen* klickst.

**Zwei Kurzbefehle (Ein / Aus)**
- **„MacCharge Ein“** (*Zuhause steuern* → *Einschalten*) und **„MacCharge Aus“** (*Ausschalten*). Diese Variante ist etwas robuster, weil der Zielzustand eindeutig ist.

In beiden Fällen anschließend in MacCharge **Verbindung testen** klicken. Wichtig: Das Ladekabel bleibt dauerhaft im Mac stecken.

### Variante B: Refoss lokal (Open API)

Nur für Refoss-Geräte mit „Open API“ (z. B. **P11S**). Diese Variante liefert zusätzlich die Leistungsaufnahme in Watt.

1. In der Refoss-App die IP-Adresse der Steckdose ablesen. Am besten im Router eine feste IP vergeben.
2. In MacCharge unter Einstellungen → Steckdose die Variante „Refoss lokal“ wählen, die IP eintragen und **Verbindung testen** klicken.

Verwendete Befehle, entnommen der offiziellen [Refoss-Home-Assistant-Integration](https://github.com/refoss/refoss_rpc):
`Switch.Action.Set {id, action: on|off}`, `Refoss.Status.Get` (Werte `output`, `apower`) und `Refoss.DeviceInfo.Get`.

> ⚠️ Nicht jede Refoss-Steckdose hat die Open API. Ältere oder reine HomeKit-Modelle verwenden ein anderes, cloudgebundenes Protokoll. In diesem Fall bitte Variante A nutzen.

## HomeKit-Sensor hinzufügen

1. MacCharge → Einstellungen → **HomeKit**: Dort stehen QR-Code und Setup-Code.
2. iPhone → **Home-App** → **+** → **Gerät hinzufügen** → QR-Code scannen.
   Alternativ: „Weitere Optionen …“ → **MacCharge XXXX** wählen und den Setup-Code eintippen.
3. Den Hinweis „Nicht zertifiziertes Gerät“ mit **Trotzdem hinzufügen** bestätigen, Raum wählen und den Namen „Mac“ übernehmen.
4. In **Controller für HomeKit** erscheint der Sensor automatisch. Auslöser: „Mac aktiv“ → *nicht belegt*.

Voraussetzungen: iPhone und Mac im selben WLAN. Fragt macOS nach „Lokales Netzwerk“ oder „Eingehende Verbindungen“, bitte erlauben. Für Automationen, die laufen, während der Mac aus ist, braucht es eine Home-Steuerzentrale (HomePod, Apple TV oder iPad).

Grenze: Bei einem Absturz oder leerem Akku kann MacCharge nicht mehr „inaktiv“ melden. HomeKit zeigt dann „Keine Antwort“, und das löst keine Automation aus.

## Selbst bauen

```bash
./scripts/build-app.sh          # erzeugt dist/MacCharge.app und dist/MacCharge-<version>.zip
open dist/MacCharge.app
```

Dafür werden Xcode oder die Command Line Tools benötigt (`xcode-select --install`, kostenlos).

## Neue Version veröffentlichen (Updates verteilen)

1. Versionsnummer in `VERSION` erhöhen, z. B. `1.1.0`.
2. Die Änderung nach `main` bringen (Commit bzw. Pull Request).
3. GitHub Actions baut die App auf einem kostenlosen macOS-Runner. Ist die Version neu, veröffentlicht der Workflow automatisch das Release `v1.1.0` mit der ZIP-Datei. Alternativ startet ein Tag `v1.1.0` dasselbe.
4. Alle installierten MacCharge-Apps zeigen das Update unter Einstellungen → Updates an. Ein grüner Punkt am Zahnrad im Widget weist darauf hin.

## Projektstruktur

```
Sources/MacCharge/
  App/          Einstieg, AppDelegate, Widget-Fenster (Position), Einstellungen, Autostart
  Monitoring/   CPU, GPU, RAM, Akku (IOKit), Überlastungsbewertung
  Charging/     Ladeautomatik, Kurzbefehle-/Refoss-Ansteuerung
  Update/       GitHub-Release-Updater mit Neustart
  Views/        SwiftUI: Splash, Dashboard, Einstellungen
Resources/      Info.plist, Logo, App-Icon
scripts/        build-app.sh
```
