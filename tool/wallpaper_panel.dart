// The panel can also run with Dart alone, without Flutter package resolution.
// ignore: avoid_relative_lib_imports
import '../lib/panel_server.dart';

Future<void> main(List<String> arguments) => runDesktopPanel(arguments);
