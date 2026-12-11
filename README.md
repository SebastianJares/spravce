# Správce

Webový ovládací panel pro obsluhu únikové hry **Herní telefon**. Z panelu se ovládá tapeta, zvukové efekty, hovory a konverzace s hráči.

## Spuštění

Potřebuješ Dart SDK, které je součástí Flutteru. Ve Windows spusť soubor [Spustit ovladani tapety.bat](Spustit/Spustit%20ovladani%20tapety.bat). Z kořene repozitáře můžeš panel spustit také příkazem `dart tool/wallpaper_panel.dart`.

1. Na stejném počítači otevři [ovládací panel](http://127.0.0.1:8765).
2. Na ploše Herního telefonu podrž prst na hodinách. Do dialogu zadej adresu a párovací kód z panelu. Emulátor Androidu na stejném počítači používá předvyplněnou adresu `10.0.2.2:8765`. Fyzický telefon připoj ke stejné síti jako počítač.
3. V záložce **Zprávy** odesílej vzkazy Správce a sleduj odpovědi hráčů. Telefon ukládá celou konverzaci a po připojení ji zobrazí v panelu. V **Nastavení zpráv** můžeš zapnout odhalení Správce.

HTML, styly, JavaScript a místní server jsou v [tool/wallpaper_panel.dart](tool/wallpaper_panel.dart). Server na počítači zprostředkovává spojení s telefonem. Aplikace Herní telefon se instaluje samostatně.
