# Správce

Ovládací panel únikové hry **Herní telefon**. Ovládá tapetu, zvukové efekty, hovory a konverzaci s hráči.

## Připojení k telefonu

1. Na ploše aktualizovaného Herního telefonu podrž prst na hodinách a vyber **Zapnout panel v telefonu**. Zobrazí se adresa a přístupový kód.
2. Na počítači otevři [Správce](https://sebastianjares.github.io/spravce/). Pro emulátor použij **Otevřít panel emulátoru**. Emulátor spusť přes **Spustit vyvoj.bat** z projektu Herní telefon, který připraví místní připojení. Pro fyzický telefon zadej zobrazenou adresu a připoj počítač i telefon ke stejné místní síti.
3. V okně otevřeném z telefonu zadej přístupový kód. Zobrazí se panel se záložkami **Tapeta**, **Zprávy** a **Hovory**.

## Panel spuštěný na počítači

Pro původní připojení potřebuješ Dart SDK, které je součástí Flutteru. Ve Windows spusť [Spustit ovladani tapety.bat](Spustit/Spustit%20ovladani%20tapety.bat). Z kořene repozitáře můžeš spustit i `dart tool/wallpaper_panel.dart` a otevřít [místní panel](http://127.0.0.1:8765). V nastavení telefonu pak vyplň adresu a párovací kód z panelu.

Vstupní stránka je v [index.html](index.html). Známý ovládací panel a jeho server jsou společné pro oba způsoby připojení. [Zdroj panelu](lib/panel_server.dart)
