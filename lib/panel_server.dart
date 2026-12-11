import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'game_call_track.dart';

const _desktopPort = 8765;
const _desktopPageUrl = 'http://127.0.0.1:$_desktopPort';
const phonePanelPort = 8766;
const _scenes = {'closed', 'lit', 'dark', 'hand', 'eyes'};
const _messageStyleActions = {'messages_normal', 'messages_cursed'};
const _startCallActions = {'call_offer', 'call_accept_only'};
const _activeCallStates = {'ringing_offer', 'ringing_accept_only', 'accepted'};
const _callStates = {'idle', ..._activeCallStates, 'declined', 'ended'};
const _actions = {
  ..._scenes,
  ..._messageStyleActions,
  'messages_clear',
  ..._startCallActions,
  'call_end',
  'auto',
  'knock',
  'light_on',
  'light_off',
  'message',
};
const _messageLimit = 500;
const _commandTimeout = Duration(seconds: 5);

Future<void> runDesktopPanel(List<String> arguments) async {
  try {
    final addresses = await _networkAddresses(_desktopPort);
    final panel = _WallpaperPanel(
      port: _desktopPort,
      pairingCode: _pin(),
      addresses: addresses,
    );
    final server = await HttpServer.bind(InternetAddress.anyIPv4, _desktopPort);
    server.listen(panel.handle);
    stdout.writeln('Ovládání herního telefonu: $_desktopPageUrl');
    stdout.writeln('Párovací kód: ${panel.pairingCode}');
    stdout.writeln('Nech toto okno otevřené. Ctrl+C ovládání ukončí.');

    if (arguments.contains('--open') && Platform.isWindows) {
      try {
        await Process.start('explorer.exe', [
          _desktopPageUrl,
        ], mode: ProcessStartMode.detached);
      } on ProcessException {
        stderr.writeln('Otevři $_desktopPageUrl ručně v prohlížeči.');
      }
    }
  } on SocketException catch (error) {
    stderr.writeln(
      'Panel se nepodařilo spustit na portu $_desktopPort. ${error.message}',
    );
    exitCode = 1;
  }
}

class HostedPhonePanel {
  HostedPhonePanel._(this._server, this._panel, this.browserCode);

  final HttpServer _server;
  final _WallpaperPanel _panel;
  final String browserCode;

  String get pairingCode => _panel.pairingCode;
  List<String> get addresses => _panel.addresses;

  static Future<HostedPhonePanel> start() async {
    final addresses = await _networkAddresses(phonePanelPort, localOnly: true);
    final code = _pin();
    var browserCode = _pin();
    while (browserCode == code) {
      browserCode = _pin();
    }
    final panel = _WallpaperPanel(
      port: phonePanelPort,
      pairingCode: code,
      addresses: addresses,
      browserAccess: _BrowserAccess(browserCode),
    );
    final server = await HttpServer.bind(
      InternetAddress.anyIPv4,
      phonePanelPort,
    );
    server.listen(panel.handle);
    return HostedPhonePanel._(server, panel, browserCode);
  }

  Future<void> close() async {
    await _panel.close();
    await _server.close(force: true);
  }
}

String _pin() => (100000 + Random.secure().nextInt(900000)).toString();

Future<List<String>> _networkAddresses(
  int port, {
  bool localOnly = false,
}) async {
  final interfaces = await NetworkInterface.list(
    type: InternetAddressType.IPv4,
  );
  return List.unmodifiable(
    {
      for (final interface in interfaces)
        for (final address in interface.addresses)
          if (!address.isLoopback && (!localOnly || _isLocal(address)))
            '${address.address}:$port',
    }.toList()..sort(),
  );
}

bool _isLocal(InternetAddress address) {
  if (address.isLoopback || address.isLinkLocal) return true;
  final bytes = address.rawAddress;
  if (address.type != InternetAddressType.IPv4) return false;
  return bytes[0] == 10 ||
      (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) ||
      (bytes[0] == 192 && bytes[1] == 168);
}

class _WallpaperPanel {
  _WallpaperPanel({
    required this.port,
    required this.pairingCode,
    required this.addresses,
    this.browserAccess,
  });

  final int port;
  final String pairingCode;
  final List<String> addresses;
  final _BrowserAccess? browserAccess;
  final String _messagePrefix = base64UrlEncode(
    List.generate(12, (_) => Random.secure().nextInt(256)),
  );

  WebSocket? _phone;
  bool _closed = false;
  bool _pairing = false;
  String? _scene;
  bool _automatic = false;
  bool? _lightOn;
  bool? _messagesCursed;
  bool _canClearMessages = false;
  String _callState = 'idle';
  int _nextId = 0;
  int? _pendingId;
  Timer? _pendingTimeout;
  int? _confirmedId;
  String? _confirmationError;
  final _receipts = <String, String?>{};
  final _conversation = <String, Map<String, Object>>{};
  int _conversationRevision = 0;

  Future<void> handle(HttpRequest request) async {
    final response = request.response;
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    response.headers.set('X-Content-Type-Options', 'nosniff');

    if (_closed) {
      await _json(response, HttpStatus.serviceUnavailable, {
        'error': 'Ovládání v telefonu se vypíná.',
      });
      return;
    }

    if (request.uri.path == '/telefon') {
      await _pair(request);
      return;
    }

    final host = request.headers.value(HttpHeaders.hostHeader)?.toLowerCase();
    final peer = request.connectionInfo?.remoteAddress;
    final localHost = host == '127.0.0.1:$port' || host == 'localhost:$port';
    final access = browserAccess;
    if (peer == null ||
        (access == null
            ? !peer.isLoopback || !localHost
            : !_isLocal(peer) || (!localHost && !addresses.contains(host)))) {
      await _json(response, HttpStatus.forbidden, {
        'error': access == null
            ? 'Panel otevři na počítači, kde běží.'
            : 'Panel otevři na adrese z Herního telefonu ve stejné síti.',
      });
      return;
    }
    final origin = 'http://$host';
    if (access != null) {
      if (request.method == 'POST' && request.uri.path == '/prihlaseni') {
        await access.login(request, origin);
        return;
      }
      if (!access.isAuthenticated(request)) {
        if (request.method == 'GET' && request.uri.path == '/') {
          await _html(response, _loginPage());
        } else {
          await _json(response, HttpStatus.unauthorized, {
            'error': 'Zadej kód z Herního telefonu.',
          });
        }
        return;
      }
    }

    switch ((request.method, request.uri.path)) {
      case ('GET', '/'):
        await _html(response, _page(onPhone: access != null));
      case ('GET', '/api/status'):
        await _json(response, HttpStatus.ok, {
          'connected': _phone != null,
          'scene': _scene,
          'automatic': _automatic,
          'lightOn': _lightOn,
          'messagesCursed': _messagesCursed,
          'canClearMessages': _canClearMessages,
          'callState': _callState,
          'pendingId': _pendingId,
          'confirmedId': _confirmedId,
          'confirmationError': _confirmationError,
          'receipts': _receipts,
          'session': _messagePrefix,
          'conversationRevision': _conversationRevision,
          if (access == null) ...{
            'pairingCode': pairingCode,
            'addresses': addresses,
          },
        });
      case ('GET', '/api/conversation'):
        await _json(response, HttpStatus.ok, {
          'session': _messagePrefix,
          'revision': _conversationRevision,
          'entries': _conversation.values.toList(),
        });
      case ('POST', '/api/action'):
        await _action(request, origin);
      default:
        await _json(response, HttpStatus.notFound, {
          'error': 'Stránka nebyla nalezena.',
        });
    }
  }

  Future<void> _pair(HttpRequest request) async {
    final response = request.response;
    if (_closed ||
        (browserAccess != null &&
            request.connectionInfo?.remoteAddress.isLoopback != true) ||
        !WebSocketTransformer.isUpgradeRequest(request) ||
        request.headers.value('Origin') != null ||
        request.uri.queryParameters['kod'] != pairingCode) {
      await _json(response, HttpStatus.forbidden, {
        'error': 'Neplatný párovací kód.',
      });
      return;
    }
    if (_phone != null || _pairing) {
      await _json(response, HttpStatus.conflict, {
        'error': 'Telefon už je připojený.',
      });
      return;
    }

    _pairing = true;
    try {
      final socket = await WebSocketTransformer.upgrade(request);
      if (_closed) {
        await socket.close(WebSocketStatus.goingAway);
        return;
      }
      _phone = socket;
      socket.pingInterval = const Duration(seconds: 12);
      socket.listen(
        (data) => _receive(socket, data),
        onError: (Object _) => _forget(socket),
        onDone: () => _forget(socket),
        cancelOnError: true,
      );
    } on WebSocketException {
      await response.close();
    } finally {
      _pairing = false;
    }
  }

  void _forget(WebSocket socket) {
    if (!identical(_phone, socket)) return;
    _phone = null;
    _scene = null;
    _automatic = false;
    _lightOn = null;
    _messagesCursed = null;
    _canClearMessages = false;
    _callState = 'idle';
    _finishPending('disconnected');
    _confirmedId = null;
    _confirmationError = null;
    _conversation.clear();
    _conversationRevision++;
  }

  void _receive(WebSocket socket, Object? data) {
    if (!identical(_phone, socket) || data is! String || data.length > 4096) {
      return;
    }
    final Object? message;
    try {
      message = jsonDecode(data);
    } on FormatException {
      return;
    }
    if (message is! Map) return;
    if (message['type'] == 'conversation_entry') {
      _receiveConversationEntry(message);
      return;
    }
    if (message['type'] == 'conversation_reset') {
      _conversation.clear();
      _conversationRevision++;
      return;
    }
    if (data.length > 512 ||
        message['type'] != 'status' ||
        !_scenes.contains(message['scene']) ||
        message['automatic'] is! bool) {
      return;
    }
    _scene = message['scene'] as String;
    _automatic = message['automatic'] as bool;
    final lightOn = message['lightOn'];
    _lightOn = lightOn is bool ? lightOn : null;
    final messagesCursed = message['messagesCursed'];
    _messagesCursed = messagesCursed is bool ? messagesCursed : null;
    _canClearMessages = message['canClearMessages'] == true;
    final callState = message['callState'];
    _callState = callState is String && _callStates.contains(callState)
        ? callState
        : 'idle';
    if (_pendingId != null && message['id'] == _pendingId) {
      _confirmedId = _pendingId;
      _confirmationError = switch (message['error']) {
        'knock_playback' => 'knock_playback',
        'message_save' => 'message_save',
        'messages_style_save' => 'messages_style_save',
        'messages_clear_save' => 'messages_clear_save',
        'call_busy' => 'call_busy',
        'call_track' => 'call_track',
        _ => null,
      };
      _finishPending(_confirmationError);
    }
  }

  void _receiveConversationEntry(Map<Object?, Object?> message) {
    if (message
        case {
          'id': final String id,
          'text': final String text,
          'sentAt': final int sentAt,
          'isReply': final bool isReply,
        }
        when id.isNotEmpty &&
            id.length <= 160 &&
            text.length <= _messageLimit &&
            text.trim().isNotEmpty &&
            sentAt >= 0 &&
            sentAt <= 8640000000000000 &&
            !_conversation.containsKey(id)) {
      _conversation[id] = {
        'id': id,
        'text': text,
        'sentAt': sentAt,
        'isReply': isReply,
      };
      _conversationRevision++;
    }
  }

  void _finishPending(String? error) {
    final id = _pendingId;
    if (id == null) return;
    _pendingTimeout?.cancel();
    _pendingTimeout = null;
    _pendingId = null;
    _receipts[id.toString()] = error;
    if (_receipts.length > 32) _receipts.remove(_receipts.keys.first);
  }

  Future<void> _action(HttpRequest request, String allowedOrigin) async {
    final response = request.response;
    final origin = request.headers.value('Origin');
    if (origin != allowedOrigin && (origin != null || browserAccess != null)) {
      await _json(response, HttpStatus.forbidden, {
        'error': 'Nepovolený zdroj požadavku.',
      });
      return;
    }
    if (request.headers.contentType?.mimeType != 'application/json') {
      await _json(response, HttpStatus.unsupportedMediaType, {
        'error': 'Očekáván JSON.',
      });
      return;
    }

    final bytes = <int>[];
    await for (final chunk in request) {
      if (bytes.length + chunk.length > 4096) {
        await _json(response, HttpStatus.requestEntityTooLarge, {
          'error': 'Požadavek je příliš dlouhý.',
        });
        return;
      }
      bytes.addAll(chunk);
    }
    final Object? payload;
    try {
      payload = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      await _json(response, HttpStatus.badRequest, {
        'error': 'Neplatný požadavek.',
      });
      return;
    }
    if (payload is! Map || !_actions.contains(payload['action'])) {
      await _json(response, HttpStatus.badRequest, {'error': 'Neznámý povel.'});
      return;
    }
    final action = payload['action'] as String;
    final String? text;
    if (action == 'message') {
      final rawText = payload['text'];
      text = rawText is String ? rawText.trim() : null;
      if (text == null || text.isEmpty || text.length > _messageLimit) {
        await _json(response, HttpStatus.badRequest, {
          'error': 'Zpráva musí mít 1 až $_messageLimit znaků.',
        });
        return;
      }
    } else {
      text = null;
    }
    final startsCall = _startCallActions.contains(action);
    final track = startsCall ? GameCallTrack.fromId(payload['track']) : null;
    if (startsCall && track == null) {
      await _json(response, HttpStatus.badRequest, {
        'error': 'Vyber zvukovou stopu hovoru.',
      });
      return;
    }
    final phone = _phone;
    if (phone == null || phone.readyState != WebSocket.open) {
      await _json(response, HttpStatus.conflict, {
        'error': 'Telefon není připojený.',
      });
      return;
    }
    if (_messageStyleActions.contains(action) && _messagesCursed == null) {
      await _json(response, HttpStatus.conflict, {
        'error': 'Telefon zatím nehlásí vzhled zpráv.',
      });
      return;
    }
    if (action == 'messages_clear' && !_canClearMessages) {
      await _json(response, HttpStatus.conflict, {
        'error': 'Připojený telefon zatím nepodporuje smazání konverzace.',
      });
      return;
    }
    if (_pendingId != null) {
      await _json(response, HttpStatus.conflict, {
        'error': 'Počkej na potvrzení předchozího povelu.',
      });
      return;
    }
    final callActive = _activeCallStates.contains(_callState);
    if (startsCall && callActive) {
      await _json(response, HttpStatus.conflict, {
        'error': 'Na telefonu už probíhá hovor.',
      });
      return;
    }
    if (action == 'call_end' && !callActive) {
      await _json(response, HttpStatus.conflict, {
        'error': 'Na telefonu teď žádný hovor neprobíhá.',
      });
      return;
    }
    final id = ++_nextId;
    final command = {
      'id': id,
      'action': action,
      if (track != null) 'track': track.id,
      if (text != null) ...{
        'text': text,
        'messageId': '$_messagePrefix-$id',
        'sentAt': DateTime.now().millisecondsSinceEpoch,
      },
    };
    try {
      phone.add(jsonEncode(command));
    } on StateError {
      _forget(phone);
      await _json(response, HttpStatus.conflict, {
        'error': 'Telefon se odpojil.',
      });
      return;
    }
    _pendingId = id;
    _pendingTimeout = Timer(
      _commandTimeout,
      () => _finishPending('unconfirmed'),
    );
    await _json(response, HttpStatus.accepted, {
      'id': id,
      'session': _messagePrefix,
    });
  }

  Future<void> close() async {
    _closed = true;
    final phone = _phone;
    if (phone == null) return;
    _forget(phone);
    await phone
        .close(WebSocketStatus.goingAway)
        .timeout(const Duration(seconds: 1), onTimeout: () {});
  }
}

class _BrowserAccess {
  _BrowserAccess(this.code);

  static const _cookieName = 'spravce_session';
  static const _attemptWindow = Duration(minutes: 1);
  static const _maxAttempts = 8;

  final String code;
  final String _loginToken = base64UrlEncode(
    List.generate(24, (_) => Random.secure().nextInt(256)),
  );
  final Stopwatch _clock = Stopwatch()..start();
  Duration _windowStart = Duration.zero;
  int _attempts = 0;

  bool isAuthenticated(HttpRequest request) => request.cookies.any(
    (cookie) => cookie.name == _cookieName && cookie.value == _loginToken,
  );

  Future<void> login(HttpRequest request, String origin) async {
    final response = request.response;
    if (request.headers.value('Origin') != origin ||
        request.headers.contentType?.mimeType !=
            'application/x-www-form-urlencoded') {
      await _json(response, HttpStatus.forbidden, {
        'error': 'Přihlaš se z panelu otevřeného v prohlížeči.',
      });
      return;
    }
    final bytes = <int>[];
    String? submittedCode;
    try {
      await for (final chunk in request.timeout(const Duration(seconds: 5))) {
        if (bytes.length + chunk.length > 64) {
          await _json(response, HttpStatus.requestEntityTooLarge, {
            'error': 'Zadej šestimístný kód.',
          });
          return;
        }
        bytes.addAll(chunk);
      }
      submittedCode = Uri.splitQueryString(utf8.decode(bytes))['kod'];
    } on FormatException {
      // Incorrectly formatted form data is an unsuccessful attempt.
    } on TimeoutException {
      await _json(response, HttpStatus.requestTimeout, {
        'error': 'Vypršel čas pro načtení kódu.',
      });
      return;
    }
    final now = _clock.elapsed;
    if (now - _windowStart >= _attemptWindow) {
      _windowStart = now;
      _attempts = 0;
    }
    if (_attempts >= _maxAttempts) {
      await _html(
        response,
        _loginPage('Příliš mnoho pokusů. Počkej chvíli a zkus to znovu.'),
        status: HttpStatus.tooManyRequests,
      );
      return;
    }
    if (submittedCode != code) {
      _attempts++;
      await _html(
        response,
        _loginPage('Kód nesouhlasí. Zkontroluj ho v Herním telefonu.'),
        status: HttpStatus.unauthorized,
      );
      return;
    }
    _attempts = 0;
    response.headers.add(
      HttpHeaders.setCookieHeader,
      '$_cookieName=$_loginToken; Path=/; HttpOnly; SameSite=Strict',
    );
    await response.redirect(Uri(path: '/'), status: HttpStatus.seeOther);
  }
}

Future<void> _html(
  HttpResponse response,
  String page, {
  int status = HttpStatus.ok,
}) {
  response.statusCode = status;
  response.headers.contentType = ContentType.html;
  response.headers.set(
    'Content-Security-Policy',
    "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'",
  );
  response.write(page);
  return response.close();
}

String _loginPage([String? error]) =>
    '''
<!doctype html>
<html lang="cs">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Ovládání herního telefonu</title>
<style>
  * { box-sizing: border-box; }
  body { margin: 0; background: #171611; color: #ede3d2; font: 16px/1.5 system-ui, sans-serif; }
  main { width: min(460px, calc(100% - 32px)); margin: 12vh auto 0; }
  h1 { margin: 0 0 16px; font-size: clamp(1.6rem, 5vw, 2rem); }
  form { display: grid; gap: 12px; padding: 18px; border: 1px solid #554b39; border-radius: 6px; background: #211d16; }
  input, button { min-height: 48px; border: 1px solid #665841; padding: 8px 12px; border-radius: 4px; color: inherit; font: inherit; }
  input { width: 100%; background: #171611; letter-spacing: .16em; }
  button { background: #342b1e; cursor: pointer; }
  button:hover { background: #493927; border-color: #b19a70; }
  input:focus-visible, button:focus-visible { outline: 2px solid #e7ca91; outline-offset: 3px; }
  [role="alert"] { color: #f0bfac; margin: 0; }
</style>
<main>
  <h1>Ovládání herního telefonu</h1>
  <form method="post" action="/prihlaseni">
    ${error == null ? '' : '<p role="alert">$error</p>'}
    <label for="kod">Kód pro prohlížeč z Herního telefonu</label>
    <input id="kod" name="kod" type="password" inputmode="numeric" pattern="[0-9]{6}" maxlength="6" autocomplete="off" required autofocus>
    <button type="submit">Otevřít ovládání</button>
  </form>
</main>
</html>
''';

Future<void> _json(
  HttpResponse response,
  int statusCode,
  Map<String, Object?> data,
) {
  response.statusCode = statusCode;
  response.headers.contentType = ContentType.json;
  response.write(jsonEncode(data));
  return response.close();
}

final _trackOptions = GameCallTrack.values.map((track) {
  const escape = HtmlEscape();
  return '<option value="${escape.convert(track.id)}">'
      '${escape.convert(track.label)}</option>';
}).join();

String _page({required bool onPhone}) =>
    '''
<!doctype html>
<html lang="cs">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Ovládání · Herní telefon</title>
<style>
  * { box-sizing: border-box; }
  body { margin: 0; background: #171611; color: #ede3d2; font: 16px/1.5 system-ui, sans-serif; }
  main { width: min(660px, calc(100% - 32px)); margin: clamp(24px, 9vh, 80px) auto; }
  h1 { margin: 0 0 12px; font-size: clamp(1.7rem, 5vw, 2.4rem); line-height: 1.15; }
  h2 { margin: 0 0 8px; font-size: 1.08rem; }
  p { margin: 8px 0; }
  section { border: 1px solid #554b39; padding: 18px; margin: 18px 0; border-radius: 6px; background: #211d16; }
  .actions, .templates { display: grid; gap: 8px; grid-template-columns: repeat(auto-fit, minmax(min(100%, 170px), 1fr)); }
  button { min-height: 48px; border: 1px solid #665841; background: #342b1e; color: inherit; border-radius: 4px; font: inherit; text-align: left; padding: 8px 12px; cursor: pointer; }
  button:hover:not(:disabled), button[aria-pressed="true"], button[aria-selected="true"] { background: #493927; border-color: #b19a70; }
  button:focus-visible, textarea:focus-visible, select:focus-visible, summary:focus-visible { outline: 2px solid #e7ca91; outline-offset: 3px; }
  button:disabled, select:disabled { opacity: .48; cursor: default; }
  .tabs { display: flex; flex-wrap: wrap; gap: 8px; margin-top: 18px; }
  .tabs button { min-width: 100px; text-align: center; }
  #message-settings { margin: 0 0 14px; padding: 0 0 8px; border-bottom: 1px solid #554b39; }
  #message-settings summary { padding: 8px 0; min-height: 44px; cursor: pointer; }
  #message-style-status { margin-inline-start: .5rem; color: #d7c6a9; }
  button[data-action="messages_clear"] { margin-top: 12px; border-color: #9c6257; color: #ffc0ae; background: #482b25; }
  button[data-action="messages_clear"]:hover:not(:disabled) { background: #60372e; }
  #conversation-log { display: flex; flex-direction: column; min-height: 96px; max-height: min(41vh, 360px); overflow-y: auto; margin: 0 0 16px; padding: 10px; border: 1px solid #554b39; border-radius: 4px; background: #171611; }
  #conversation-log:focus-visible { outline: 2px solid #e7ca91; outline-offset: 3px; }
  #conversation-empty { margin: auto; color: #bfb19a; }
  #conversation-entries { display: grid; gap: 8px; list-style: none; margin: 0; padding: 0; }
  .conversation-entry { max-width: 90%; width: fit-content; justify-self: end; padding: 8px 12px; background: #31281c; border: 1px solid #554b39; border-radius: 5px 5px 1px 5px; }
  .conversation-entry--reply { justify-self: start; border-color: #9c7744; border-radius: 5px 5px 5px 1px; background: #3a2a19; }
  .conversation-entry header { display: flex; flex-wrap: wrap; align-items: baseline; gap: 4px 10px; color: #e7ca91; font-size: .8rem; }
  .conversation-entry time { color: #bfb19a; white-space: nowrap; }
  .conversation-entry p { margin: 3px 0 0; white-space: pre-wrap; overflow-wrap: anywhere; }
  #message-form { margin-top: 16px; }
  #message-form label, label[for="call-track"] { display: block; margin-bottom: 5px; }
  textarea, select { display: block; width: 100%; padding: 10px 12px; margin: 0 0 12px; border: 1px solid #665841; border-radius: 4px; background: #171611; color: inherit; font: inherit; }
  textarea { resize: vertical; }
  select { min-height: 48px; color-scheme: dark; }
  code { color: #ead2a2; overflow-wrap: anywhere; }
  #status { color: #d7c6a9; }
  #result { color: #e7ca91; min-height: 1.5em; }
</style>
<main>
  <h1>Ovládání herního telefonu</h1>
  <p id="status" role="status">Připojuji se k panelu…</p>
  <div class="tabs" role="tablist" aria-label="Ovládání telefonu">
    <button type="button" role="tab" id="wallpaper-tab" aria-selected="true" aria-controls="wallpaper-panel">Tapeta</button>
    <button type="button" role="tab" id="messages-tab" aria-selected="false" aria-controls="messages-panel" tabindex="-1">Zprávy</button>
    <button type="button" role="tab" id="calls-tab" aria-selected="false" aria-controls="calls-panel" tabindex="-1">Hovory</button>
  </div>
  <section id="wallpaper-panel" role="tabpanel" aria-labelledby="wallpaper-tab">
    <div class="actions">
      <button data-action="lit" disabled>Otevřené dveře</button>
      <button data-action="closed" disabled>Zavřené dveře</button>
      <button data-action="light_on" disabled>Rozsvítit světlo</button>
      <button data-action="light_off" disabled>Zhasnout světlo</button>
      <button data-action="hand" disabled>Ruka</button>
      <button data-action="eyes" disabled>Obličej a oči</button>
      <button data-action="auto" disabled>Spustit automatickou sekvenci</button>
      <button data-action="knock" disabled>Zaklepat</button>
    </div>
  </section>
  <section id="messages-panel" role="tabpanel" aria-labelledby="messages-tab" hidden>
    <h2>Správce</h2>
    <details id="message-settings">
      <summary>Nastavení zpráv <span id="message-style-status" role="status">…</span></summary>
      <div class="actions" role="group" aria-label="Vzhled zpráv v telefonu">
        <button type="button" data-action="messages_normal" aria-pressed="false" disabled>Běžné zprávy</button>
        <button type="button" data-action="messages_cursed" aria-pressed="false" disabled>Odhalení Správce</button>
      </div>
      <button type="button" data-action="messages_clear" disabled>Smazat konverzaci</button>
    </details>
    <div id="conversation-log" role="log" aria-label="Konverzace s telefonem" tabindex="0">
      <p id="conversation-empty">Připoj telefon pro načtení konverzace.</p>
      <ol id="conversation-entries"></ol>
    </div>
    <div class="templates" role="group" aria-label="Šablony zpráv">
      <button type="button" data-template>Počkejte na další pokyny.</button>
      <button type="button" data-template>Podívejte se pozorně na dveře.</button>
      <button type="button" data-template>Vraťte se na místo, kde jste našli telefon.</button>
    </div>
    <form id="message-form">
      <label for="message">Text zprávy</label>
      <textarea id="message" rows="3" maxlength="500" required></textarea>
      <button id="send-message" type="submit" disabled>Odeslat</button>
    </form>
  </section>
  <section id="calls-panel" role="tabpanel" aria-labelledby="calls-tab" hidden>
    <h2>Správce</h2>
    <p id="call-status" role="status">Čekám na stav telefonu…</p>
    <label for="call-track">Zvuk po přijetí hovoru</label>
    <select id="call-track" required>
      <option value="" disabled selected>Vyber stopu…</option>
      $_trackOptions
    </select>
    <div class="actions">
      <button data-action="call_offer" disabled>Volat · přijmout nebo odmítnout</button>
      <button data-action="call_accept_only" disabled>Volat · pouze přijmout</button>
      <button data-action="call_end" disabled>Ukončit hovor</button>
    </div>
  </section>
  <p id="result" role="status"></p>
  ${onPhone ? '' : '''
  <section>
    <h2>Připojení telefonu</h2>
    <p>Na herní ploše podrž hodiny a zadej adresu počítače a párovací kód.</p>
    <p>Kód <code id="code">…</code></p>
    <p>Skutečný telefon na stejné Wi-Fi <code id="addresses">…</code></p>
    <p>Android emulátor <code>10.0.2.2:8765</code></p>
  </section>
  '''}
</main>
<script>
  const tabs = [...document.querySelectorAll('[role="tab"]')];
  const buttons = [...document.querySelectorAll('button[data-action]')];
  const sceneLabels = {closed: 'zavřené dveře', lit: 'otevřené dveře', dark: 'otevřené dveře', hand: 'ruka', eyes: 'obličej a oči'};
  const callLabels = {
    idle: 'Připraveno k volání.',
    ringing_offer: 'Vyzvání. Hráč může přijmout nebo odmítnout.',
    ringing_accept_only: 'Vyzvání. Hráč může hovor přijmout.',
    accepted: 'Hovor přijat.',
    declined: 'Hovor odmítnut.',
    ended: 'Hovor ukončen.'
  };
  const status = document.querySelector('#status');
  const callStatus = document.querySelector('#call-status');
  const callTrack = document.querySelector('#call-track');
  const startCallActions = new Set(['call_offer', 'call_accept_only']);
  const result = document.querySelector('#result');
  const message = document.querySelector('#message');
  const messageStyleStatus = document.querySelector('#message-style-status');
  const messageStyleActions = new Set(['messages_normal', 'messages_cursed']);
  const sendMessage = document.querySelector('#send-message');
  const messagesTab = document.querySelector('#messages-tab');
  const conversationLog = document.querySelector('#conversation-log');
  const conversationList = document.querySelector('#conversation-entries');
  const conversationEmpty = document.querySelector('#conversation-empty');
  const conversationTime = new Intl.DateTimeFormat('cs-CZ', {
    day: 'numeric', month: 'numeric', hour: '2-digit', minute: '2-digit'
  });
  let conversationKey;
  let displayedMessageIds = [];
  let sent;
  let busy = false;
  let online = false;
  let commandPending = false;
  let callActive = false;
  let messagesCursed = null;
  let canClearMessages = false;
  let refreshing = false;

  function activateTab(target, focus = false) {
    for (const tab of tabs) {
      const active = tab === target;
      tab.tabIndex = active ? 0 : -1;
      tab.setAttribute('aria-selected', String(active));
      document.getElementById(tab.getAttribute('aria-controls')).hidden = !active;
    }
    if (target === messagesTab) conversationLog.scrollTop = conversationLog.scrollHeight;
    if (focus) target.focus();
  }

  for (const [index, tab] of tabs.entries()) {
    tab.addEventListener('click', () => activateTab(tab));
    tab.addEventListener('keydown', (event) => {
      const last = tabs.length - 1;
      const targets = {ArrowLeft: (index + last) % tabs.length, ArrowRight: (index + 1) % tabs.length, Home: 0, End: last};
      if (!Object.hasOwn(targets, event.key)) return;
      event.preventDefault();
      activateTab(tabs[targets[event.key]], true);
    });
  }

  function enableButtons() {
    const unavailable = !online || busy || commandPending || sent !== undefined;
    for (const button of buttons) {
      const action = button.dataset.action;
      if (messageStyleActions.has(action)) {
        button.disabled = unavailable || messagesCursed == null;
        const pressed = online && messagesCursed != null && messagesCursed === (action === 'messages_cursed');
        button.setAttribute('aria-pressed', String(pressed));
        continue;
      }
      const callUnavailable = startCallActions.has(action) && (callActive || !callTrack.value);
      button.disabled = unavailable || callUnavailable || (action === 'call_end' && !callActive)
        || (action === 'messages_clear' && !canClearMessages);
    }
    callTrack.disabled = callActive || busy || commandPending || sent !== undefined;
    sendMessage.disabled = unavailable || !message.value.trim();
    const styleLabel = !online ? 'Telefon nepřipojen'
      : messagesCursed == null ? 'Čekám na stav'
      : messagesCursed ? 'Odhalení Správce' : 'Běžné';
    if (messageStyleStatus.textContent !== styleLabel) messageStyleStatus.textContent = styleLabel;
  }

  function finishCommand(error) {
    const isMessage = sent.action === 'message';
    const isClear = sent.action === 'messages_clear';
    if (error === 'message_save') {
      result.textContent = 'Zprávu se v telefonu nepodařilo uložit. Můžeš ji odeslat znovu.';
    } else if (error === 'messages_style_save') {
      result.textContent = 'Vzhled zpráv se v telefonu nepodařilo změnit.';
    } else if (error === 'messages_clear_save') {
      result.textContent = 'Konverzaci se v telefonu nepodařilo smazat.';
    } else if (error === 'knock_playback') {
      result.textContent = 'Na telefonu se nepodařilo spustit zvuk.';
    } else if (error === 'call_busy') {
      result.textContent = 'Na telefonu už probíhá hovor.';
    } else if (error === 'call_track') {
      result.textContent = 'Telefon tuto zvukovou stopu nemá.';
    } else if (error && isClear) {
      result.textContent = 'Smazání se nepodařilo ověřit. Zkontroluj konverzaci v telefonu.';
    } else if (error) {
      result.textContent = isMessage
        ? 'Doručení se nepodařilo ověřit. Před opakováním zkontroluj Zprávy v telefonu.'
        : 'Telefon nepotvrdil povel.';
    } else if (isMessage) {
      result.textContent = 'Zpráva doručena do telefonu.';
      if (message.value === sent.draft) message.value = '';
    } else if (isClear) {
      result.textContent = 'Konverzace byla smazána. Zprávy jsou v běžném režimu.';
    } else if (messageStyleActions.has(sent.action)) {
      result.textContent = 'Telefon potvrdil změnu vzhledu zpráv.';
    } else if (sent.action === 'knock') {
      result.textContent = 'Telefon spustil klepání.';
    } else if (sent.action === 'call_end') {
      result.textContent = 'Telefon potvrdil ukončení hovoru.';
    } else if (startCallActions.has(sent.action)) {
      result.textContent = 'Telefon potvrdil příchozí hovor.';
      callTrack.value = '';
    } else {
      result.textContent = 'Telefon převzal změnu.';
    }
    sent = undefined;
  }

  function renderConversation(entries, connected) {
    const shouldFollow = conversationLog.scrollHeight - conversationLog.scrollTop - conversationLog.clientHeight < 32;
    if (displayedMessageIds.some((id, index) => entries[index]?.id !== id)) {
      conversationList.replaceChildren();
      displayedMessageIds = [];
    }
    const additions = document.createDocumentFragment();
    for (const entry of entries.slice(displayedMessageIds.length)) {
      const item = document.createElement('li');
      item.className = entry.isReply ? 'conversation-entry conversation-entry--reply' : 'conversation-entry';
      const heading = document.createElement('header');
      const sender = document.createElement('strong');
      sender.textContent = entry.isReply ? 'Hráči' : 'Správce';
      const time = document.createElement('time');
      const date = new Date(entry.sentAt);
      time.dateTime = date.toISOString();
      time.textContent = conversationTime.format(date);
      const body = document.createElement('p');
      body.textContent = entry.text;
      heading.append(sender, time);
      item.append(heading, body);
      additions.append(item);
      displayedMessageIds.push(entry.id);
    }
    conversationList.append(additions);
    conversationEmpty.hidden = entries.length !== 0;
    if (!conversationEmpty.hidden) {
      conversationEmpty.textContent = connected ? 'Zatím žádné zprávy.' : 'Připoj telefon pro načtení konverzace.';
    }
    if (shouldFollow) conversationLog.scrollTop = conversationLog.scrollHeight;
  }

  async function refreshConversation(status) {
    const key = status.session + ':' + status.conversationRevision + ':' + status.connected;
    if (key === conversationKey) return;
    if (!status.connected) {
      renderConversation([], false);
      conversationKey = key;
      return;
    }
    try {
      const response = await fetch('/api/conversation');
      if (!response.ok) return;
      const data = await response.json();
      if (data.session !== status.session) return;
      renderConversation(data.entries, true);
      conversationKey = data.session + ':' + data.revision + ':true';
    } catch (error) {
      // Retry the conversation on the next status refresh.
    }
  }

  async function refresh() {
    if (refreshing) return;
    refreshing = true;
    try {
      const response = await fetch('/api/status');
      if (!response.ok) throw Error();
      const data = await response.json();
      online = data.connected && data.scene != null;
      commandPending = data.pendingId != null;
      messagesCursed = online && typeof data.messagesCursed === 'boolean' ? data.messagesCursed : null;
      canClearMessages = online && data.canClearMessages === true;
      const callState = data.callState ?? 'idle';
      callActive = callState === 'ringing_offer' || callState === 'ringing_accept_only' || callState === 'accepted';
      const light = data.lightOn == null ? '' : data.lightOn ? ' · světlo svítí' : ' · světlo zhasnuto';
      status.textContent = online
        ? 'Telefon připojen · ' + sceneLabels[data.scene] + light + (data.automatic ? ' · automaticky' : '')
        : data.connected ? 'Čekám na stav telefonu…' : 'Telefon nepřipojen';
      const callLabel = online ? (callLabels[callState] ?? callLabels.idle) : 'Telefon není připojený.';
      if (callStatus.textContent !== callLabel) callStatus.textContent = callLabel;
      const code = document.querySelector('#code');
      if (code) {
        code.textContent = data.pairingCode;
        document.querySelector('#addresses').textContent = data.addresses.join(', ') || 'Adresa Wi-Fi se nezjistila.';
      }
      for (const button of buttons) {
        const action = button.dataset.action;
        if (action === 'knock' || action === 'messages_clear' || action.startsWith('call_') || messageStyleActions.has(action)) continue;
        const pressed = action === 'light_on' ? data.lightOn === true
          : action === 'light_off' ? data.lightOn === false
          : action === 'auto' ? data.automatic
          : !data.automatic && data.scene === action;
        button.setAttribute('aria-pressed', String(online && pressed));
      }
      if (sent !== undefined) {
        if (data.session === sent.session && Object.hasOwn(data.receipts, sent.id)) {
          finishCommand(data.receipts[sent.id]);
        } else if (data.session !== sent.session || !data.connected || Date.now() >= sent.deadline) {
          finishCommand('unconfirmed');
        }
      }
      await refreshConversation(data);
    } catch (error) {
      online = false;
      status.textContent = 'Ovládací panel není dostupný.';
      callStatus.textContent = status.textContent;
      if (sent !== undefined && Date.now() >= sent.deadline) finishCommand('unconfirmed');
    } finally {
      refreshing = false;
      enableButtons();
    }
  }

  async function sendCommand(action, draft) {
    if (!online || busy || commandPending || sent !== undefined) return;
    if (messageStyleActions.has(action) && messagesCursed == null) return;
    const track = startCallActions.has(action) ? callTrack.value : undefined;
    if (track !== undefined && (!track || callActive)) return;
    if (action === 'messages_clear') {
      if (!canClearMessages || !window.confirm(
        'Smazat všechny zprávy a odpovědi v telefonu i v panelu? Vzhled zpráv se vrátí do běžného režimu. Smazání nelze vrátit.'
      )) return;
    }
    busy = true;
    enableButtons();
    try {
      const response = await fetch('/api/action', {
        method: 'POST', headers: {'Content-Type': 'application/json'},
        body: JSON.stringify({action, text: draft?.trim(), track})
      });
      const data = await response.json();
      sent = response.ok ? {id: data.id, session: data.session, action, draft, deadline: Date.now() + 7000} : undefined;
      result.textContent = response.ok ? 'Čekám na potvrzení telefonu…' : data.error;
    } catch (error) {
      if (action === 'messages_clear') {
        result.textContent = 'Smazání se nepodařilo ověřit. Zkontroluj konverzaci v telefonu.';
      } else {
        result.textContent = action === 'message'
          ? 'Doručení se nepodařilo ověřit. Před opakováním zkontroluj Zprávy v telefonu.'
          : 'Povel se nepodařilo odeslat.';
      }
    } finally {
      busy = false;
      enableButtons();
      await refresh();
    }
  }

  for (const button of buttons) button.addEventListener('click', () => sendCommand(button.dataset.action));
  for (const button of document.querySelectorAll('[data-template]')) button.addEventListener('click', () => {
    message.value = button.textContent.trim();
    enableButtons();
    message.focus();
  });
  message.addEventListener('input', enableButtons);
  callTrack.addEventListener('change', enableButtons);
  document.querySelector('#message-form').addEventListener('submit', (event) => {
    event.preventDefault();
    if (!sendMessage.disabled) sendCommand('message', message.value);
  });
  refresh();
  setInterval(refresh, 800);
</script>
</html>
''';
