# Sapere è Potere — controller iPhone nativo (prototipo SideStore)

Prototipo gratuito e non ufficiale per usare un iPhone/iPad come controller di
*Sapere è Potere* / *Knowledge is Power* e *Decades* su PS4/PS5, **senza un
computer acceso durante la partita** e senza account Apple Developer a pagamento.

> Stato: progetto Xcode preparato su Linux e non ancora compilato su Mac né
> provato con console/iPhone reali. Non è ancora un IPA funzionante garantito:
> il primo passaggio sul Mac serve proprio a compilarlo, correggere eventuali
> errori Xcode/Swift e testarlo nella rete di Andrea.

## Come funziona

```text
Schermate web esistenti in WKWebView
        │  eventi JSON (stesso vocabolario del relay)
        ▼
NativeBridge.swift
        │
        ├── ConsoleDiscovery.swift ── broadcast UDP 987/9302 ──► PlayStation
        └── ConsoleSession.swift ──── UDP 9060 ◄──► 9066 ─────► gioco
```

- L'interfaccia è quella GPL-3.0 di `reverse-of-power-web-version`, inlinata in
  `SaperePotere/Web/index.html`.
- `SaperePotere/Web/native-net.js` sostituisce il WebSocket verso il relay con
  il bridge `window.webkit.messageHandlers.kipNative`.
- Swift implementa discovery PlayStation, connessione, codec binario,
  frammentazione, ACK, ritrasmissioni, heartbeat, foto/avatar, risorse degli
  altri giocatori, storico e replay se la WebView si ricarica.
- Ogni iPhone ha il proprio indirizzo IP sulla Wi-Fi, quindi più amici possono
  entrare senza il trucco degli IP temporanei necessario al relay su computer.
- Il selfie usa il selettore fotocamera/foto di WKWebView. Servono i permessi
  rete locale, fotocamera e foto dichiarati in `Info.plist`.

## Requisiti

- Mac con **Xcode 15 o successivo** (consigliato Xcode 16+), aperto almeno una volta per accettare la licenza e installare la piattaforma iOS.
- iPhone/iPad con iOS/iPadOS 15 o successivo.
- SideStore già configurato sul telefono con un account Apple gratuito; su iOS 16+ servono anche **Modalità sviluppatore** attiva e profilo sviluppatore attendibile in Impostazioni, altrimenti l’app installata potrebbe non aprirsi.
- PS4/PS5 e telefoni sulla stessa rete Wi-Fi domestica.
- Copia legittima del gioco aperta sulla TV.

Con un account Apple gratuito:

- l'app scade dopo **7 giorni** se non viene rinnovata in SideStore;
- al massimo **3 app sideloadate attive** contemporaneamente, SideStore inclusa;
- il rinnovo va fatto prima della scadenza; se scade, di solito basta
  rinnovarla senza reinstallarla e senza perdere i dati locali.

## Primo passo sul Mac

1. Copia sul Mac tutta la cartella `ios-app`.
2. Apri Terminale nella cartella `ios-app`.
3. Esegui:

   ```zsh
   zsh scripts/build-ipa-unsigned.sh
   ```

4. Se la compilazione riesce, trovi:

   ```text
   dist/SaperePotere-unsigned.ipa
   ```

5. Invia l'IPA all'iPhone (AirDrop, File/iCloud Drive o altro metodo scelto da
   Andrea) e installala da SideStore.
6. Alla prima apertura concedi il permesso **Rete locale**. Se lo neghi,
   riattivalo in **Impostazioni → Privacy e sicurezza → Rete locale →
   Sapere è Potere**.
7. Apri il gioco sulla TV fino alla schermata di ingresso, poi apri l'app sul
   telefono e tocca la PlayStation trovata. Se non compare, usa l'inserimento
   manuale dell'IP della console nella schermata iniziale.

Se Xcode segnala errori, non cambiare impostazioni a caso: copia il primo
errore completo e correggi quello. In particolare, il progetto è stato scritto
senza poter eseguire `xcodebuild` su Linux.

## Alternativa: aprire il progetto in Xcode

Apri `SaperePotere.xcodeproj`. Per generare l'IPA da dare agli amici resta
consigliato lo script, perché compila con firma disattivata e impacchetta
`Payload/SaperePotere.app` nel formato atteso da SideStore.

Non serve selezionare un Team a pagamento per lo script. Se invece si prova a
eseguire direttamente da Xcode sul proprio iPhone con account gratuito,
seleziona **Automatically manage signing** e il Personal Team gratuito; Xcode
potrebbe modificare bundle ID/firma: quella build personale non è
necessariamente l’IPA da distribuire agli amici.

## Rigenerare l'interfaccia web

La cartella sorella deve restare presente:

```text
sapere-e-potere-iphone/
├── reverse-of-power-web-version/
└── ios-app/
```

Con Node.js installato:

```zsh
node scripts/prepare-web.mjs
```

Lo script reinlina le schermate upstream, sostituisce trasporto WebSocket e
prompt di installazione browser, e controlla la sintassi JavaScript risultante.

## Limiti e rischi noti

- **Non testato su hardware reale.** Discovery broadcast, permesso rete locale,
  bind UDP 9060, selfie e comportamento della console vanno verificati.
- iOS può sospendere l'app in background: **tienila in primo piano durante la
  partita**. Al ritorno, il codice riattiva heartbeat/ritrasmissioni e
  riproduce lo storico nella WebView, ma una lunga assenza può comunque far
  scadere il giocatore lato console; a differenza del relay, nessun computer
  resta sveglio a rispondere al posto del telefono.
- Se un altro processo/app usa già UDP 9060 sul telefono, la connessione fallisce.
- Reti ospiti, isolamento client/AP, VPN o console su una subnet diversa
  possono impedire discovery o traffico UDP.
- La UI di gioco resta in inglese come nel port web; istruzioni e messaggi
  nativi principali sono in italiano.
- A ogni IPA ridistribuita va incrementato almeno `CURRENT_PROJECT_VERSION` nel progetto, così SideStore e gli amici distinguono l’aggiornamento.
- È un progetto indipendente, non affiliato a Sony Interactive Entertainment o
  Wish Studios. Non contiene il gioco né asset proprietari dell'app ufficiale.

## Struttura

- `SaperePotere.xcodeproj` — progetto Xcode.
- `SaperePotere/*.swift` — app, bridge, discovery, sessione e codec.
- `SaperePotere/Web/index.html` — interfaccia completa in un file.
- `SaperePotere/Web/native-net.js` — sorgente del trasporto nativo iniettato.
- `scripts/prepare-web.mjs` — rigenerazione dell'interfaccia.
- `scripts/build-ipa-unsigned.sh` — build Release e IPA non firmata su Mac.
- `tests/` — controlli eseguibili su Linux.
- `NOTICE.md` — provenienza, licenza e attribuzioni.
